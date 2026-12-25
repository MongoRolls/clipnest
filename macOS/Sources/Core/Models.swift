import CoreGraphics
import Darwin
import Foundation

package struct AppPaths {
    package static let bundleIdentifier = "com.clipnest.mac"
    package static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ClipNest", isDirectory: true)
    }
    package let directory: URL
    package init(directory: URL) { self.directory = directory }
    private func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
    package var historyDatabase: URL { file("history.db") }
    package func historyDatabaseSize() throws -> Int64 {
        try ([""] + HistoryDatabase.sidecarSuffixes).reduce(into: Int64(0)) { bytes, suffix in
            var info = stat()
            if lstat(historyDatabase.path + suffix, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG else { throw AppError(L("数据库文件类型无效。"), code: .database) }
                bytes += info.st_size
            } else if suffix.isEmpty || errno != ENOENT {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }
    package static func writePrivateFile(_ data: Data, to url: URL) throws {
        let staged = url.deletingLastPathComponent().appendingPathComponent(".clipnest-\(UUID().uuidString)")
        let fd = open(staged.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { _ = unlink(staged.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(staged.path, url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    package var errorLog: URL { file("errors.log") }
    package var previousErrorLog: URL { file("errors.previous.log") }
    package var panelBackground: URL { file("panel-background.plist") }
    package var instanceLock: URL { file("instance.lock") }
    package func preparePrivateDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        func restrict(_ url: URL, directory: Bool) throws {
            let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | (directory ? O_DIRECTORY : 0))
            if fd < 0, errno == ENOENT, !directory { return }
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { _ = close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
            }
            guard fchmod(fd, directory ? 0o700 : 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        try restrict(directory, directory: true)
        for file in [panelBackground, instanceLock, errorLog, previousErrorLog] { try restrict(file, directory: false) }
    }
}

package enum Tuning {
    package static let pollInterval: TimeInterval = 0.4, shutdownTimeout: TimeInterval = 5, pollAttempts = 3
    package static let thumbnailMaxPixelSize = 400, previewMaxPixelSize = 720
    package static let backgroundOCRMaxPixelSize = 2400, manualOCRMaxPixelSize = 4096
    package static let regexQueryTimeout: TimeInterval = 4, regexEntryTimeout: TimeInterval = 1
}

package enum Limits {
    package static let defaultHistory = 50, recordSizeMiB = 64, pixels = 32_000_000
    package static let historyChoices = [defaultHistory, 100, 200, 500], bytes = recordSizeMiB * 1024 * 1024
    static let ocrBytes = 1024 * 1024
}

package struct AppError: LocalizedError, CustomNSError {
    package enum Code: Int {
        case general = 1, validation = 100, database = 200, damagedDatabase = 201
        case crypto = 300, keychain = 310, clipboard = 400, shortcut = 500, directPaste = 600
        case ocr = 900, ocrIndexCapacity = 901
    }
    package static var errorDomain: String { "com.clipnest.error" }
    package let code: Code
    let message: String
    package var errorCode: Int { code.rawValue }
    package var errorDescription: String? { message }
    package init(_ message: String, code: Code = .general) { (self.code, self.message) = (code, message) }
}

package enum Payload: Equatable {
    case text(String, html: Data? = nil, rtf: Data? = nil), image(png: Data, width: Int, height: Int), files([String])

    package var content: Content {
        switch self {
        case let .text(t, _, _): return .text(t)
        case let .image(_, w, h): return .image(width: w, height: h)
        case let .files(paths): return .files(paths)
        }
    }

    package func validate() throws {
        let bytes: Int
        switch self {
        case let .text(t, html, rtf):
            guard !t.isEmpty else { throw AppError(L("剪贴板文本为空。"), code: .validation) }
            bytes = t.utf8.count + (html?.count ?? 0) + (rtf?.count ?? 0)
        case let .image(png, w, h):
            guard !png.isEmpty, w > 0, h > 0, w <= Limits.pixels / h else {
                throw AppError(L("图片数据为空、尺寸无效或超过 3200 万像素。"), code: .validation)
            }
            bytes = png.count
        case let .files(paths):
            guard !paths.isEmpty, paths.allSatisfy({ $0.hasPrefix("/") && !$0.utf8.contains(0) }) else {
                throw AppError(L("剪贴板文件列表为空或含无效的路径。"), code: .validation)
            }
            bytes = paths.reduce(paths.count - 1) { $0 + $1.utf8.count }
        }
        guard bytes <= Limits.bytes else { throw AppError(L("该记录超过 %ld MiB。", Limits.recordSizeMiB), code: .validation) }
    }
}

package enum Content: Equatable {
    case text(String), image(width: Int, height: Int), files([String])

    var searchText: String {
        switch self {
        case let .text(t): return t
        case let .image(w, h): return "图片 image png \(w)×\(h)"
        case let .files(paths): return paths.joined(separator: "\n")
        }
    }

    func searchFields(ocrText: String?) -> [String] {
        if case let .files(paths) = self { return paths }
        if case .image = self, let ocrText, !ocrText.isEmpty { return [searchText, ocrText] }
        return [searchText]
    }

    package var label: String { EntryPresentation.label(for: self) }
    package var detail: String { EntryPresentation.detail(for: self) }
    package var preview: String { EntryPresentation.render(self).text }
}

package struct Entry {
    package let id: String
    package var date: Date
    package let content: Content
    package let thumbnail: CGImage?
    package var sourceAppBundleID: String?
    package internal(set) var tags: [String] = []
    private(set) var nameIndex: EntryPresentation.FavoriteNameIndex?
    package internal(set) var favoriteName: String? {
        get { nameIndex?.text }
        set { nameIndex = newValue.map(EntryPresentation.FavoriteNameIndex.init) }
    }
    package private(set) var ocrText: String?
    private var presentation: EntryPresentation

    static func normalizedFavoriteName(_ input: String) throws -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 4096, value.count <= 64, value.rangeOfCharacter(from: .newlines) == nil else {
            throw AppError(L("名称限单行，最多 64 个字符和 4096 字节。"), code: .validation)
        }
        return value.isEmpty ? nil : value
    }

    package var preview: String { presentation.preview.text }
    package var colorPreview: ClipboardColor? { presentation.color }
    var needsRelocalize: Bool { if case .text = content { return presentation.preview.isWhitespaceText }; return true }
    var previewSpanInfo: (spans: [Int: [EntryPresentation.PreviewSpan]], lastField: Int) { presentation.previewSpans(content: content) }
    var fuzzyIndex: FuzzyMatcher.TokenIndex { presentation.fuzzyIndex(content: content, ocrText: ocrText) }
    var searchSnapshot: EntryPresentation.SearchSnapshot { presentation.searchSnapshot(content: content, ocrText: ocrText) }
    var previewSearchField: EntryPresentation.SearchField { presentation.previewField }

    init(id: String, date: Date, content: Content, thumbnail: CGImage? = nil, sourceAppBundleID: String? = nil, ocrText: String? = nil) {
        (self.id, self.date, self.content, self.thumbnail, self.sourceAppBundleID, self.ocrText) = (id, date, content, thumbnail, sourceAppBundleID, ocrText)
        presentation = EntryPresentation(content: content)
    }

    func withOCR(_ text: String) -> Entry {
        var copy = self
        copy.ocrText = text
        copy.presentation.resetSearchIndex()
        return copy
    }

    package func relocalized() -> Entry {
        guard needsRelocalize else { return self }
        var copy = self
        copy.presentation = EntryPresentation(content: content)
        return copy
    }
}
