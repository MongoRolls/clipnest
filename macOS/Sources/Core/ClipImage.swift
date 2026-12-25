import Foundation
import ImageIO
import UniformTypeIdentifiers

package enum ClipImage {
    package static func isImageFile(_ url: URL) -> Bool {
        url.isFileURL && UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }
    private static let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
    private static let directDecode = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: false] as CFDictionary
    private static let pngHeader: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D, 0x49, 0x48, 0x44, 0x52]

    package static func source(_ data: Data) throws -> CGImageSource {
        // 关闭 ImageIO 源级缓存，防止尺寸读取和下采样保留多余大图位图。
        guard let src = CGImageSourceCreateWithData(data as CFData, noCache) else { throw AppError(L("无法读取图片数据。")) }
        return src
    }

    package static func cgImage(from source: CGImageSource, immediate: Bool = false, requireComplete: Bool = false) -> CGImage? {
        guard let img = CGImageSourceCreateImageAtIndex(source, 0, immediate ? directDecode : nil) else { return nil }
        return (!requireComplete || CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete) ? img : nil
    }

    package static func cgImage(from data: Data, immediate: Bool = false, requireComplete: Bool = false) throws -> CGImage? {
        cgImage(from: try source(data), immediate: immediate, requireComplete: requireComplete)
    }

    package static func size(_ data: Data) throws -> (Int, Int) { try size(source(data)) }

    package static func size(_ source: CGImageSource, at index: Int = 0) throws -> (Int, Int) {
        guard let p = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= Limits.pixels / h else { throw AppError(L("图片无法读取或超过 3200 万像素。")) }
        return (w, h)
    }

    private static func pngDimensions(_ data: Data) -> (Int, Int)? {
        guard data.count >= 24 else { return nil }
        return data.withUnsafeBytes { raw -> (Int, Int)? in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), memcmp(p, pngHeader, 16) == 0 else { return nil }
            func be32(_ i: Int) -> Int { (Int(p[i]) << 24) | (Int(p[i + 1]) << 16) | (Int(p[i + 2]) << 8) | Int(p[i + 3]) }
            let w = be32(16), h = be32(20)
            return (w > 0 && h > 0 && w <= Limits.pixels / h) ? (w, h) : nil
        }
    }

    package static func thumbnail(_ data: Data, maxPixelSize: Int, expectedSize: (Int, Int)? = nil) throws -> CGImage {
        let fast = pngDimensions(data)
        if let expectedSize, let fast, fast != expectedSize { throw AppError(L("图片尺寸校验失败。")) }
        let src = try source(data), dims = try fast ?? size(src)
        if fast == nil, let expectedSize, dims != expectedSize { throw AppError(L("图片尺寸校验失败。")) }
        // 尺寸已满足上限时惰性创建 CGImage，跳过重采样与冷启动全量解压。
        let image: CGImage? = max(dims.0, dims.1) <= maxPixelSize
            ? CGImageSourceCreateImageAtIndex(src, 0, nil)
            : CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: false
            ] as CFDictionary)
        guard let image else { throw AppError(L("无法解码图片缩略图。")) }
        return image
    }

    package static func encode(_ image: CGImage, type: UTType, options: [CFString: Any]? = nil) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { throw AppError(L("无法创建 PNG 图片。")) }
        CGImageDestinationAddImage(dest, image, options as CFDictionary?)
        guard CGImageDestinationFinalize(dest) else { throw AppError(L("无法编码 PNG 图片。")) }
        guard out.length > 0 else { return Data() }
        // 移交 NSMutableData 独占缓冲所有权，避免转 Data 时整块拷贝。
        let retained = Unmanaged.passRetained(out)
        return Data(bytesNoCopy: out.mutableBytes, count: out.length, deallocator: .custom { _, _ in retained.release() })
    }

    package static func png(_ image: CGImage) throws -> Data { try encode(image, type: .png) }
}
