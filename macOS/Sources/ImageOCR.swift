import CoreGraphics
import Foundation
import Vision

// 取消状态与回调登记由同一把锁保护，调用回调前释放锁。
final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false, handler: (() -> Void)?
    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let notify: (() -> Void)? = lock.withLock {
            guard !cancelled else { return nil }
            cancelled = true; defer { handler = nil }
            return handler
        }
        notify?()
    }

    func setHandler(_ value: (() -> Void)?) {
        if lock.withLock({ if !cancelled { handler = value }; return cancelled }) { value?() }
    }
}

enum ImageOCR {
    private static let languageLock = NSLock()
    private static var cachedLanguages: (revision: Int, preferred: [String], resolved: [String])?

    static func recognize(pngData: Data, expectedSize: (Int, Int), maxPixelSize: Int,
                          cancellation: CancellationToken = CancellationToken()) throws -> String {
        guard !cancellation.isCancelled else { throw CancellationError() }
        return try autoreleasepool {
            let img = try ClipImage.thumbnail(pngData, maxPixelSize: min(maxPixelSize, max(expectedSize.0, expectedSize.1)), expectedSize: expectedSize)
            return try recognize(cgImage: img, maxPixelSize: maxPixelSize, cancellation: cancellation)
        }
    }

    static func recognize(cgImage: CGImage, maxPixelSize: Int, cancellation: CancellationToken = CancellationToken()) throws -> String {
        guard !cancellation.isCancelled else { throw CancellationError() }
        return try autoreleasepool {
            let target: CGImage = max(cgImage.width, cgImage.height) > maxPixelSize
                ? try downscaled(cgImage, maxPixelSize: maxPixelSize)
                    ?? ClipImage.thumbnail(try ClipImage.png(cgImage), maxPixelSize: maxPixelSize, expectedSize: (cgImage.width, cgImage.height))
                : cgImage
            let req = VNRecognizeTextRequest()
            cancellation.setHandler { req.cancel() }
            defer { cancellation.setHandler(nil) }
            req.recognitionLevel = .accurate; req.usesLanguageCorrection = true; req.automaticallyDetectsLanguage = true
            let langs = try recognitionLanguages(for: req)
            if !langs.isEmpty { req.recognitionLanguages = langs }
            guard !cancellation.isCancelled else { throw CancellationError() }
            try VNImageRequestHandler(cgImage: target).perform([req])
            guard !cancellation.isCancelled else { throw CancellationError() }
            guard let results = req.results else { throw AppError(L("图片文字识别未返回结果。"), code: .ocr) }
            return results.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// 直接通过 CGContext 缩放超限位图，避免先编 PNG 再解码带来的内存峰值。
    private static func downscaled(_ image: CGImage, maxPixelSize: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > maxPixelSize, maxPixelSize > 0 else { return image }
        let scale = Double(maxPixelSize) / Double(longest)
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let spaces = [image.colorSpace?.model == .rgb ? image.colorSpace : nil, CGColorSpace(name: CGColorSpace.sRGB), CGColorSpaceCreateDeviceRGB()].compactMap { $0 }
        guard let ctx = spaces.lazy.compactMap({
            CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: $0, bitmapInfo: info)
        }).first else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func recognitionLanguages(for req: VNRecognizeTextRequest) throws -> [String] {
        let rev = req.revision, pref = Locale.preferredLanguages
        if let c = languageLock.withLock({ cachedLanguages }), c.revision == rev, c.preferred == pref { return c.resolved }
        let supported = try req.supportedRecognitionLanguages()
        var langs: [String] = []
        for lang in ["zh-Hans", "zh-Hant", "en-US"] + pref {
            let id = Locale.Language(identifier: lang)
            let match = supported.first { $0 == lang } ?? supported.first {
                let c = Locale.Language(identifier: $0)
                return c.languageCode == id.languageCode && c.script == id.script
            }
            if let match, !langs.contains(match) { langs.append(match) }
        }
        languageLock.withLock { cachedLanguages = (rev, pref, langs) }
        return langs
    }
}
