import Foundation

package enum EntryTransform: String, CaseIterable {
    case trim, singleLine, upper, lower, prettyJSON, compactJSON, encodeURL, decodeURL
    case hex, rgb, hsl, paths, reveal, savePNG

    package var title: String {
        switch self {
        case .trim: L("去除首尾空白")
        case .singleLine: L("合并为单行")
        case .upper: L("转为大写")
        case .lower: L("转为小写")
        case .prettyJSON: L("格式化 JSON")
        case .compactJSON: L("压缩 JSON")
        case .encodeURL: L("URL 组件编码")
        case .decodeURL: L("URL 解码")
        case .hex: L("转换为 HEX")
        case .rgb: L("转换为 RGB")
        case .hsl: L("转换为 HSL")
        case .paths: L("复制文件路径")
        case .reveal: L("在访达中显示")
        case .savePNG: L("另存为 PNG…")
        }
    }

    package static func available(for content: Content) -> [Self] {
        switch content {
        case .files: return [.paths, .reveal]
        case .image: return [.savePNG]
        case .text:
            let text: [Self] = [.trim, .singleLine, .upper, .lower, .prettyJSON, .compactJSON, .encodeURL, .decodeURL]
            return ClipboardColor.parse(content) == nil ? text : [.hex, .rgb, .hsl] + text
        }
    }

    package func transformed(_ content: Content) throws -> Payload {
        if self == .paths, case .files(let paths) = content { return .text(paths.joined(separator: "\n")) }
        guard case .text(let text) = content else { throw AppError(L("此记录不支持所选转换。")) }
        switch self {
        case .trim: return .text(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case .singleLine: return .text(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        case .upper: return .text(text.uppercased())
        case .lower: return .text(text.lowercased())
        case .prettyJSON, .compactJSON:
            let object = try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
            var options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]
            if self == .prettyJSON { options.insert(.prettyPrinted) }
            return .text(String(decoding: try JSONSerialization.data(withJSONObject: object, options: options), as: UTF8.self))
        case .encodeURL:
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            guard let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed) else { throw AppError(L("无法编码 URL 组件。")) }
            return .text(encoded)
        case .decodeURL:
            guard let decoded = text.removingPercentEncoding else { throw AppError(L("URL 百分号编码无效。")) }
            return .text(decoded)
        case .hex, .rgb, .hsl:
            guard let color = ClipboardColor.parse(content) else { throw AppError(L("此记录不支持所选转换。")) }
            return .text(format(color))
        default: throw AppError(L("此记录不支持所选转换。"))
        }
    }

    private func format(_ color: ClipboardColor) -> String {
        let r = color.red, g = color.green, b = color.blue, a = color.alpha
        let channels = [r, g, b].map { Int(($0 * 255).rounded()) }
        if self == .hex {
            let bytes = a < 1 ? channels + [Int((a * 255).rounded())] : channels
            return "#" + bytes.map { String(format: "%02X", $0) }.joined()
        }
        func number(_ value: CGFloat) -> String { String(Double((value * 10000).rounded() / 10000)) }
        let alpha = a < 1 ? " / " + number(a) : ""
        if self == .rgb { return "rgb(" + channels.map(String.init).joined(separator: " ") + alpha + ")" }
        let high = max(r, g, b), low = min(r, g, b), delta = high - low, lightness = (high + low) / 2
        var hue: CGFloat = 0, saturation: CGFloat = 0
        if delta > 0 {
            saturation = delta / (1 - abs(2 * lightness - 1))
            if high == r { hue = (g - b) / delta }
            else if high == g { hue = 2 + (b - r) / delta }
            else { hue = 4 + (r - g) / delta }
            hue = (360 + hue * 60).truncatingRemainder(dividingBy: 360)
        }
        return "hsl(\(number(hue)) \(number(100 * saturation))% \(number(100 * lightness))%\(alpha))"
    }
}
