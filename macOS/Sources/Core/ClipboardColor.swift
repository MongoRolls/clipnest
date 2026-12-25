import Foundation

package struct ClipboardColor: Equatable {
    package let red, green, blue, alpha: CGFloat

    package static func parse(_ content: Content) -> Self? {
        // 先在原串切片上零分配去空白并校验首尾字节，快速拒绝绝大多数非色值文本。
        guard case let .text(text) = content, text.utf8.prefix(1025).count <= 1024 else { return nil }
        let s = trim(text[...])
        guard let first = s.utf8.first else { return nil }
        if first == 35 { return hex(s.dropFirst()) }
        guard s.utf8.last == 41, first == 114 || first == 82 || first == 104 || first == 72 else { return nil }
        return functional(s)
    }

    private static func hex(_ digits: Substring) -> Self? {
        let n = digits.utf8.count
        guard n == 3 || n == 4 || n == 6 || n == 8 else { return nil }
        var bits: UInt32 = 0
        for b in digits.utf8 {
            let v: UInt32
            switch b {
            case 48...57: v = UInt32(b - 48)
            case 97...102: v = UInt32(b - 87)
            case 65...70: v = UInt32(b - 55)
            default: return nil
            }
            bits = (bits << 4) | v
        }
        if n == 3 { bits = (bits << 4) | 0xF } else if n == 6 { bits = (bits << 8) | 0xFF }
        let short = n <= 4, step: UInt32 = short ? 4 : 8
        func ch(_ i: UInt32) -> CGFloat {
            let shifted: UInt32 = bits >> (i * step)
            let channel: UInt32 = short ? (shifted & 0xF) * 17 : shifted & 0xFF
            return CGFloat(channel) / 255
        }
        return Self(red: ch(3), green: ch(2), blue: ch(1), alpha: ch(0))
    }

    private static func functional(_ value: Substring) -> Self? {
        guard let open = value.firstIndex(of: "(") else { return nil }
        let name = value[..<open].lowercased(), isRGB = name == "rgb" || name == "rgba"
        guard isRGB || name == "hsl" || name == "hsla" else { return nil }
        let body = value[value.index(after: open)..<value.index(before: value.endIndex)]
        let ch: [Substring], alphaText: Substring
        if body.utf8.contains(44) {
            let parts = body.split(separator: ",", omittingEmptySubsequences: false).map(trim)
            guard parts.count == 3 || parts.count == 4 else { return nil }
            (ch, alphaText) = (Array(parts.prefix(3)), parts.count == 4 ? parts[3] : "1")
        } else {
            let parts = body.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 1 || parts.count == 2 else { return nil }
            (ch, alphaText) = (parts[0].split(whereSeparator: \.isWhitespace), parts.count == 2 ? trim(parts[1]) : "1")
        }
        guard ch.count == 3, let alpha = fraction(alphaText, maxVal: 1) else { return nil }
        if isRGB {
            guard let r = fraction(ch[0], maxVal: 255), let g = fraction(ch[1], maxVal: 255), let b = fraction(ch[2], maxVal: 255) else { return nil }
            return Self(red: r, green: g, blue: b, alpha: alpha)
        }
        guard let hue = degrees(ch[0]), ch[1].utf8.last == 37, ch[2].utf8.last == 37,
              let sat = fraction(ch[1], maxVal: 100), let light = fraction(ch[2], maxVal: 100) else { return nil }
        let amp = sat * min(light, 1 - light)
        func comp(_ offset: CGFloat) -> CGFloat {
            let k = (offset + hue / 30).truncatingRemainder(dividingBy: 12)
            return light - amp * max(-1, min(k - 3, 9 - k, 1))
        }
        return Self(red: comp(0), green: comp(8), blue: comp(4), alpha: alpha)
    }

    private static func trim(_ value: Substring) -> Substring {
        var s = value.drop(while: \.isWhitespace)
        while let last = s.last, last.isWhitespace { s = s.dropLast() }
        return s
    }

    private static func number(_ value: Substring) -> Double? {
        guard value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 43 || $0 == 45 || $0 == 46 || $0 == 101 || $0 == 69 }),
              let v = Double(value), v.isFinite else { return nil }
        return v
    }

    private static func fraction(_ value: Substring, maxVal: Double) -> CGFloat? {
        let pct = value.utf8.last == 37
        guard let v = number(pct ? value.dropLast() : value) else { return nil }
        return CGFloat(max(0, min(1, v / (pct ? 100 : maxVal))))
    }

    private static func degrees(_ value: Substring) -> CGFloat? {
        let lower = value.lowercased()
        for (suffix, turn) in [("turn", 1.0), ("grad", 400.0), ("rad", 2 * Double.pi), ("deg", 360.0), ("", 360.0)] where lower.hasSuffix(suffix) {
            guard let v = number(lower.dropLast(suffix.count)) else { return nil }
            let deg = v.truncatingRemainder(dividingBy: turn) / turn * 360
            return CGFloat(deg < 0 ? deg + 360 : deg)
        }
        return nil
    }
}
