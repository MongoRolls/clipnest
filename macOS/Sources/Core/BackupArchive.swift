import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Security

/// v1 的长度、帧顺序和认证数据属于已发布格式，变更须另起版本。
enum BackupArchive {
    static let magic = Data("CLIPNESTBACKUP1\n".utf8)
    // 正文（含 OCR）、来源列、标签列各有独立的上限，额外空间用于固定数量的 plist 字段和 GCM 开销。
    static let maxFrame = 3 * Limits.bytes + 1024 * 1024
    static var invalid: AppError { AppError(L("备份格式无效、版本不支持或内容不完整。"), code: .validation) }

    struct Frame: Codable {
        enum Kind: String, Codable { case preferences, favorite, history, end }
        let kind: Kind
        var settings: Data?
        var id: String?
        var date: Date?
        var record: Record?
        var favoriteName: String?
    }

    struct Record: Codable {
        var kind: Int, text: Data?, html: Data?, rtf: Data?, paths: Data?, png: Data?, width: Int?, height: Int?
        var source: Data?, ocr: Data?, tags: Data

        init(_ payload: Payload, source: Data?, ocr: Data?, tags: [String]) throws {
            // 将按 UTF-8 计量的字段保存为数据，避免 plist 的 UTF-16 和多路径对象表扩大单帧体积。
            self.source = source
            self.ocr = ocr
            if let source, source.isEmpty || String(data: source, encoding: .utf8) == nil { throw BackupArchive.invalid }
            if let ocr {
                guard case .image(let png, _, _) = payload, ocr.count <= min(Limits.ocrBytes, Limits.bytes - png.count),
                      String(data: ocr, encoding: .utf8) != nil else { throw BackupArchive.invalid }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            self.tags = try encoder.encode(tags)
            guard self.tags.count <= Limits.bytes, (source?.count ?? 0) <= Limits.bytes else { throw BackupArchive.invalid }
            switch payload {
            case let .text(value, h, r): kind = 0; text = Data(value.utf8); html = h; rtf = r
            case let .image(bytes, w, h): kind = 1; png = bytes; width = w; height = h
            case let .files(files): kind = 2; paths = Data(files.joined(separator: "\0").utf8)
            }
        }

        func payload() throws -> Payload {
            let payload: Payload
            switch kind {
            case 0:
                guard let bytes = text, let text = String(data: bytes, encoding: .utf8), ocr == nil else { throw BackupArchive.invalid }
                payload = .text(text, html: html, rtf: rtf)
            case 1:
                guard let png, let width, let height, (ocr?.count ?? 0) <= min(Limits.ocrBytes, Limits.bytes - png.count),
                      try ClipImage.size(png) == (width, height) else { throw BackupArchive.invalid }
                payload = .image(png: png, width: width, height: height)
            case 2:
                guard let paths, paths.count <= Limits.bytes, let flat = String(data: paths, encoding: .utf8), ocr == nil else { throw BackupArchive.invalid }
                payload = .files(flat.split(separator: "\0", omittingEmptySubsequences: false).map(String.init))
            default: throw BackupArchive.invalid
            }
            try payload.validate()
            return payload
        }

        func metadata() throws -> (source: String?, ocr: String?, tags: [String]) {
            func utf8(_ data: Data?) throws -> String? {
                try data.map {
                    guard $0.count <= Limits.bytes, let string = String(data: $0, encoding: .utf8) else { throw BackupArchive.invalid }
                    return string
                }
            }
            guard tags.count <= Limits.bytes else { throw BackupArchive.invalid }
            return try (utf8(source), utf8(ocr), JSONDecoder().decode([String].self, from: tags))
        }
    }

    final class Stream {
        let file: FileHandle
        private let header: Data, key: SymmetricKey
        private var index: UInt64 = 0

        init(file: FileHandle, password: String, writing: Bool) throws {
            self.file = file
            let secret = Array(password.utf8)
            guard !secret.isEmpty, secret.count <= 1024 else { throw AppError(L("请输入有效的备份口令。"), code: .validation) }
            var salt = [UInt8](repeating: 0, count: 16)
            if writing {
                let status = SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt)
                guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
                header = magic + salt
                try file.write(contentsOf: header)
            } else {
                header = try Self.read(file, count: magic.count + salt.count)
                guard header.starts(with: magic) else { throw BackupArchive.invalid }
                salt = Array(header.suffix(16))
            }
            var derived = [UInt8](repeating: 0, count: 32)
            let status = secret.withUnsafeBytes { bytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes.bindMemory(to: Int8.self).baseAddress, bytes.count,
                                     salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &derived, 32)
            }
            guard status == kCCSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            key = SymmetricKey(data: derived)
        }

        private static func read(_ file: FileHandle, count: Int) throws -> Data {
            var result = Data()
            while result.count < count {
                guard let part = try file.read(upToCount: min(count - result.count, 1024 * 1024)), !part.isEmpty else { throw BackupArchive.invalid }
                result.append(part)
            }
            return result
        }

        private func nextAAD() -> Data {
            defer { index += 1 }
            return header + withUnsafeBytes(of: index.bigEndian) { Data($0) }
        }

        func write(_ frame: Frame) throws {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let bytes = try encoder.encode(frame)
            guard bytes.count <= maxFrame - 28 else { throw BackupArchive.invalid }
            let box = try AES.GCM.seal(bytes, using: key, authenticating: nextAAD())
            guard let sealed = box.combined else { throw BackupArchive.invalid }
            try file.write(contentsOf: withUnsafeBytes(of: UInt32(sealed.count).bigEndian) { Data($0) })
            try file.write(contentsOf: sealed)
        }

        func next() throws -> Frame {
            let length = try Self.read(file, count: 4).reduce(0) { ($0 << 8) | Int($1) }
            guard (28...maxFrame).contains(length) else { throw BackupArchive.invalid }
            let box = try AES.GCM.SealedBox(combined: Self.read(file, count: length))
            let data: Data
            do { data = try AES.GCM.open(box, using: key, authenticating: nextAAD()) }
            catch { throw AppError(L("备份口令错误或内容校验失败。"), code: .crypto) }
            return try PropertyListDecoder().decode(Frame.self, from: data)
        }
    }

    static func write(to url: URL, password: String, checkCancellation: () throws -> Void = {}, _ body: (Stream) throws -> Void) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".clipnest-\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try body(Stream(file: handle, password: password, writing: true))
        try handle.synchronize()
        try handle.close()
        try checkCancellation()
        guard rename(temporary.path, url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}
