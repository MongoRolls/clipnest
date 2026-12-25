import AppKit
import ImageIO
import UniformTypeIdentifiers

private struct SavedBackground: Codable { let name: String; let png: Data }

@MainActor
final class PanelBackgroundStore {
    nonisolated private static var decodeError: AppError { AppError(L("无法完整解码背景图片。")) }
    private let file: URL
    private(set) var name: String?, image: NSImage?, loadError: Error?, importing = false
    var onChange: (() -> Void)?

    init(directory: URL) {
        file = AppPaths(directory: directory).panelBackground
        do {
            let (cg, savedName): (CGImage, String) = try autoreleasepool {
                let s = try PropertyListDecoder().decode(SavedBackground.self, from: Data(contentsOf: file, options: .mappedIfSafe))
                guard let cg = try ClipImage.cgImage(from: s.png, requireComplete: true) else { throw Self.decodeError }
                return (cg, s.name)
            }
            setImage(cg, savedName)
        } catch CocoaError.fileReadNoSuchFile {} catch { loadError = error }
    }

    private func setImage(_ cg: CGImage, _ name: String) {
        (self.name, image, loadError) = (name, NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), nil)
    }
    private func ensureIdle() throws { if importing { throw AppError(L("正在导入背景图片。")) } }

    nonisolated private static func prepare(from url: URL) throws -> (SavedBackground, CGImage) {
        let src = try ClipImage.source(try Data(contentsOf: url, options: .mappedIfSafe))
        guard let type = CGImageSourceGetType(src), [UTType.png, .jpeg, .heic].contains(where: { $0.identifier == type as String }) else {
            throw AppError(L("请选择 PNG、JPEG 或 HEIC 图片。"))
        }
        let idx = CGImageSourceGetPrimaryImageIndex(src)
        // 解码前核验主图原始像素上限，拦截解压炸弹。
        guard let p = CGImageSourceCopyPropertiesAtIndex(src, idx, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= Limits.pixels / h else { throw decodeError }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: false, kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, idx, opts as CFDictionary),
              CGImageSourceGetStatusAtIndex(src, idx) == .statusComplete else { throw decodeError }
        return (SavedBackground(name: url.lastPathComponent, png: try ClipImage.png(img)), img)
    }

    func replace(with url: URL) async throws {
        try ensureIdle(); importing = true; onChange?(); defer { importing = false; onChange?() }
        let (name, img) = try await Task.detached(priority: .userInitiated) { [file] in
            try autoreleasepool {
                let (s, img) = try Self.prepare(from: url), enc = PropertyListEncoder()
                enc.outputFormat = .binary; try AppPaths.writePrivateFile(enc.encode(s), to: file)
                return (s.name, img)
            }
        }.value
        setImage(img, name)
    }

    func remove() throws {
        try ensureIdle()
        do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
        (name, image, loadError) = (nil, nil, nil); onChange?()
    }
}
