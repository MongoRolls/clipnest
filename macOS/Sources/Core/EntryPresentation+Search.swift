import Darwin
import Foundation

extension EntryPresentation {
    /// 已折叠搜索字段的字符范围分类：
    /// - `ascii` / `basicUTF8`：无规范分解与组合音标，可直接走字节级 memchr/memmem；
    /// - `generalUnicodeSafeCJK`：无 CJK 兼容汉字（F900..FAFF / 2F800..2FA1F），纯 ASCII/CJK 词仍可字节预筛；
    /// - `generalUnicode`：完整 Unicode 回退路径。
    enum FieldEncoding { case ascii, basicUTF8, generalUnicodeSafeCJK, generalUnicode }

    struct SearchField {
        enum FindResult: Equatable { case found(Int), miss, fallback }
        let text: String
        let encoding: FieldEncoding
        // 与模糊索引共用字符掩码，可直接排除不含查询字符的条目与字段。
        let charMask: UInt64
    }

    struct OCRQueryTerm {
        let text: String
        let pattern: SearchField.BytePattern
        let utf16Length: Int
        let fuzzyQuery: FuzzyMatcher.PreparedQuery?

        init(_ term: String) {
            text = term
            pattern = SearchField.BytePattern(term)
            utf16Length = pattern.encoding == .ascii ? pattern.bytes.count : term.utf16.count
            fuzzyQuery = FuzzyMatcher.PreparedQuery(term)
        }
    }

    /// 复用折叠预览字段上的 NEON memchr 快路径查找精确高亮区间；`firstOnly` 用于图片等仅需首个位置计分的场景。
    static func exactPreviewRanges(_ term: OCRQueryTerm, rawPreview: String, foldedPreview: SearchField,
                                   firstOnly: Bool = false) -> [NSRange] {
        let pat = term.pattern
        guard !pat.bytes.isEmpty, (foldedPreview.charMask & pat.charMask) == pat.charMask else { return [] }
        if (foldedPreview.encoding == .ascii || foldedPreview.encoding == .basicUTF8) && pat.encoding != .generalUnicode {
            if foldedPreview.encoding == .ascii && pat.encoding == .basicUTF8 { return [] }
            if let fast: [NSRange] = foldedPreview.text.utf8.withContiguousStorageIfAvailable({ haystack in
                guard let hBase = haystack.baseAddress else { return [] }
                let isASCII = foldedPreview.encoding == .ascii
                var ranges: [NSRange] = [], byteCursor = 0, utf16Cursor = 0
                while let rel = pat.find(in: hBase.advanced(by: byteCursor), count: haystack.count &- byteCursor) {
                    let foundByte = byteCursor &+ rel
                    if isASCII {
                        ranges.append(NSRange(location: foundByte, length: term.utf16Length))
                    } else {
                        utf16Cursor &+= SearchField.utf16Count(haystack, from: byteCursor, to: foundByte, isASCII: false)
                        ranges.append(NSRange(location: utf16Cursor, length: term.utf16Length))
                        utf16Cursor &+= term.utf16Length
                    }
                    if firstOnly { return ranges }
                    byteCursor = foundByte &+ pat.bytes.count
                }
                return ranges
            }) { return fast }
        }
        return firstOnly
            ? (FuzzyMatcher.firstExactRange(term.text, in: rawPreview).map { [$0] } ?? [])
            : FuzzyMatcher.exactRanges(term.text, in: rawPreview)
    }
}

extension EntryPresentation.SearchField {
    struct BytePattern {
        let bytes: [UInt8]
        let anchorIndex: Int, altAnchorIndex: Int
        let encoding: EntryPresentation.FieldEncoding
        let isASCIIOrCJK: Bool
        let charMask: UInt64

        init(_ foldedTerm: String) {
            var isASCII = true, isASCIIOrCJK = true, fallback = false
            var mask: UInt64 = 0
            for scalar in foldedTerm.unicodeScalars {
                let v = scalar.value
                if v < 128 {
                    // 含 CR/LF 时回退通用路径，避免与 CRLF 字素边界产生分歧。
                    if v == 13 || v == 10 { fallback = true; break }
                    mask |= FuzzyMatcher.asciiBit(UInt8(v))
                } else if v >= 0x4E00 && v <= 0x9FFF {
                    isASCII = false
                    mask |= FuzzyMatcher.cjkBit(v)
                } else if EntryPresentation.SearchField.isSafeBasicScalar(v) {
                    isASCII = false
                    isASCIIOrCJK = false
                } else {
                    fallback = true
                    break
                }
            }
            encoding = fallback ? .generalUnicode : (isASCII ? .ascii : .basicUTF8)
            charMask = fallback ? 0 : mask
            self.isASCIIOrCJK = fallback ? false : isASCIIOrCJK
            bytes = Array(foldedTerm.utf8)
            (anchorIndex, altAnchorIndex) = EntryPresentation.SearchField.rareAnchorPair(bytes)
        }

        @inline(__always)
        func find(in haystack: UnsafePointer<UInt8>, count: Int) -> Int? {
            guard bytes.count <= count else { return nil }
            return bytes.withUnsafeBufferPointer { needle in
                needle.baseAddress.flatMap {
                    EntryPresentation.SearchField.findBytes(haystack, count, $0, needle.count,
                                                            anchorIndex: anchorIndex, altAnchorIndex: altAnchorIndex)
                }
            }
        }
    }

    @inline(__always)
    static func isSafeBasicScalar(_ v: UInt32) -> Bool {
        switch v {
        case 0x00A0...0x00AC, 0x00AE...0x00BF, 0x00D7, 0x00F7, 0x2010...0x2027, 0x2030...0x205E,
             0x2190...0x21FF, 0x2300...0x2328, 0x232B...0x23FF, 0x2400...0x2426, 0x2500...0x259F,
             0x3000...0x3029, 0x3030...0x303F, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xFF01...0xFF5E, 0xFFE0...0xFFE6: return true
        default: return false
        }
    }

    /// 解码 2/3 字节 BMP UTF-8 标量并推进游标；遇 4 字节或截断序列返回 nil 且保持游标不变。
    @inline(__always)
    static func decodeBMPUTF8(_ buf: UnsafeBufferPointer<UInt8>, at i: inout Int) -> UInt32? {
        let b0 = buf[i]
        if b0 < 0xE0 {
            guard i &+ 1 < buf.count else { return nil }
            let sc = (UInt32(b0 & 0x1F) << 6) | UInt32(buf[i &+ 1] & 0x3F)
            i &+= 2
            return sc
        }
        if b0 < 0xF0 {
            guard i &+ 2 < buf.count else { return nil }
            let sc = (UInt32(b0 & 0x0F) << 12) | (UInt32(buf[i &+ 1] & 0x3F) << 6) | UInt32(buf[i &+ 2] & 0x3F)
            i &+= 3
            return sc
        }
        return nil
    }

    @inline(__always)
    private static func foldASCIIWord(_ w: UInt64) -> UInt64 {
        let geA = (w &+ 0x3F3F_3F3F_3F3F_3F3F) & 0x8080_8080_8080_8080
        let gtZ = (w &+ 0x2525_2525_2525_2525) & 0x8080_8080_8080_8080
        return w | ((geA & ~gtZ) >> 2)
    }

    /// 对齐前缀 + 32 字节展开 + 8 字节 + 尾字节 64 位 SWAR 折叠纯 ASCII 前缀（-Osize 零调用开销），遇非 ASCII 停止。
    @inline(__always)
    static func foldASCIIPrefix(src: UnsafePointer<UInt8>, dst: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        var i = 0
        while i < count && ((UInt(bitPattern: dst) &+ UInt(i)) & 7) != 0 {
            let b = src[i]
            if b >= 128 { return i }
            dst[i] = (b >= 65 && b <= 90) ? (b &+ 32) : b
            i &+= 1
        }
        let srcRaw = UnsafeRawPointer(src), dstRaw = UnsafeMutableRawPointer(dst), hi: UInt64 = 0x8080_8080_8080_8080
        while i &+ 32 <= count {
            let w0 = srcRaw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
            let w1 = srcRaw.loadUnaligned(fromByteOffset: i &+ 8, as: UInt64.self)
            let w2 = srcRaw.loadUnaligned(fromByteOffset: i &+ 16, as: UInt64.self)
            let w3 = srcRaw.loadUnaligned(fromByteOffset: i &+ 24, as: UInt64.self)
            if ((w0 | w1 | w2 | w3) & hi) != 0 { break }
            dstRaw.storeBytes(of: foldASCIIWord(w0), toByteOffset: i, as: UInt64.self)
            dstRaw.storeBytes(of: foldASCIIWord(w1), toByteOffset: i &+ 8, as: UInt64.self)
            dstRaw.storeBytes(of: foldASCIIWord(w2), toByteOffset: i &+ 16, as: UInt64.self)
            dstRaw.storeBytes(of: foldASCIIWord(w3), toByteOffset: i &+ 24, as: UInt64.self)
            i &+= 32
        }
        while i &+ 8 <= count {
            let w = srcRaw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
            if (w & hi) != 0 { break }
            dstRaw.storeBytes(of: foldASCIIWord(w), toByteOffset: i, as: UInt64.self)
            i &+= 8
        }
        while i < count {
            let b = src[i]
            if b >= 128 { break }
            dst[i] = (b >= 65 && b <= 90) ? (b &+ 32) : b
            i &+= 1
        }
        return i
    }

    /// 将未缓存分块就地折叠进复用缓冲；遇到非安全标量或全角大写字母时中止并交回通用路径。
    static func foldChunk(from src: UnsafePointer<UInt8>, count len: Int, into buf: inout [UInt8]) -> (isASCII: Bool, isSafe: Bool) {
        if buf.count < len { buf = Array(repeating: 0, count: len) }
        var isASCII = true
        return buf.withUnsafeMutableBufferPointer { dst in
            guard let dstPtr = dst.baseAddress else { return (true, true) }
            var mask: UInt64 = 0
            let isSafe = foldBytes(src, len, dstPtr, mask: &mask, isASCII: &isASCII)
            return (isASCII, isSafe)
        }
    }

    private static func foldBytes(_ src: UnsafePointer<UInt8>, _ len: Int, _ dstPtr: UnsafeMutablePointer<UInt8>,
                                  mask: inout UInt64, isASCII: inout Bool) -> Bool {
        let slice = UnsafeBufferPointer(start: src, count: len)
        var i = 0
        while i < len {
            if src[i] < 128 {
                i &+= foldASCIIPrefix(src: src.advanced(by: i), dst: dstPtr.advanced(by: i), count: len &- i)
                continue
            }
            isASCII = false
            let charStart = i
            guard let sc = decodeBMPUTF8(slice, at: &i), isSafeBasicScalar(sc), !(sc >= 0xFF21 && sc <= 0xFF3A) else {
                return false
            }
            if sc >= 0x4E00 && sc <= 0x9FFF { mask |= FuzzyMatcher.cjkBit(sc) }
            for pos in charStart..<i { dstPtr[pos] = src[pos] }
        }
        return true
    }

    @inline(__always)
    static func utf16Count(_ buf: UnsafeBufferPointer<UInt8>, from start: Int = 0, to end: Int,
                           isASCII: Bool, limit: Int = .max) -> Int {
        if isASCII { return end &- start }
        var units = 0, cursor = start
        while cursor < end {
            let b = buf[cursor]
            if (b & 0xC0) != 0x80 {
                units &+= (b >= 0xF0) ? 2 : 1
                if units >= limit { break }
            }
            cursor &+= 1
        }
        return units
    }

    static func makeFolded(_ source: String) -> Self {
        // 大字段按字批量转换大小写，再用独立的表查询累加掩码，避免逐字节分支。
        if source.isContiguousUTF8, source.utf8.count >= 64 * 1024,
           let field = source.utf8.withContiguousStorageIfAvailable(foldLargeField) ?? nil { return field }
        return makeFolded(source[...], original: source)
    }

    private static func foldLargeField(_ src: UnsafeBufferPointer<UInt8>) -> Self? {
        // 没有大写字母的正文通常能直接共享原字符串，避免为它分配副本。
        guard src.prefix(1024).contains(where: { $0 >= 65 && $0 <= 90 }) else { return nil }
        var mask: UInt64 = 0, isASCII = true
        let folded = String(unsafeUninitializedCapacity: src.count) { dst in
            foldBytes(src.baseAddress!, src.count, dst.baseAddress!, mask: &mask, isASCII: &isASCII) ? src.count : 0
        }
        guard !folded.isEmpty else { return nil }
        if !isASCII { mask |= FuzzyMatcher.nonASCIIBit }
        let table = byteMask
        var i = 0
        let asciiBits: UInt64 = (1 << 40) - 1
        while i < src.count && mask & asciiBits != asciiBits {
            let end = min(i + 1024, src.count)
            while i + 4 <= end {
                mask |= table[Int(src[i])] | table[Int(src[i + 1])] | table[Int(src[i + 2])] | table[Int(src[i + 3])]
                i += 4
            }
            while i < end { mask |= table[Int(src[i])]; i += 1 }
        }
        return Self(text: folded, encoding: isASCII ? .ascii : .basicUTF8, charMask: mask)
    }

    private static let byteMask = FuzzyMatcher.asciiMaskTable + Array(repeating: UInt64(0), count: 128)

    static func makeFolded(_ source: Substring, original: String? = nil) -> Self {
        if let fast = makeFastFolded(source, original: original) { return fast }
        let lowered = source.lowercased()
        // 无 CJK 兼容汉字时精确记录 ASCII 与 CJK 掩码位，仅出现兼容汉字时置位全部 CJK 位以保证规范等价不漏检。
        let (mask, hasCJKCompat) = lowered.utf8.withContiguousStorageIfAvailable { buf -> (UInt64, Bool) in
            var mask = FuzzyMatcher.nonASCIIBit, hasCompat = false, i = 0
            while i < buf.count {
                let b0 = buf[i]
                if b0 < 128 {
                    mask |= FuzzyMatcher.asciiMaskTable[Int(b0)]
                    i &+= 1
                } else if let sc = decodeBMPUTF8(buf, at: &i) {
                    if sc >= 0x4E00 && sc <= 0x9FFF { mask |= FuzzyMatcher.cjkBit(sc) }
                    else if sc >= 0xF900 && sc <= 0xFAFF { hasCompat = true }
                } else if i &+ 3 < buf.count {
                    let sc = (UInt32(b0 & 0x07) << 18) | (UInt32(buf[i &+ 1] & 0x3F) << 12)
                        | (UInt32(buf[i &+ 2] & 0x3F) << 6) | UInt32(buf[i &+ 3] & 0x3F)
                    if sc >= 0x2F800 && sc <= 0x2FA1F { hasCompat = true }
                    i &+= 4
                } else { i &+= 1 }
            }
            if hasCompat { mask |= 0xFFFF_FF00_0000_0000 }
            return (mask, hasCompat)
        } ?? (~UInt64(0), true)
        return Self(text: lowered, encoding: hasCJKCompat ? .generalUnicode : .generalUnicodeSafeCJK, charMask: mask)
    }

    private static func makeFastFolded(_ source: Substring, original: String?) -> Self? {
        let scan: (encoding: EntryPresentation.FieldEncoding, upperASCII: Bool, upperFW: Bool, mask: UInt64)? =
            source.utf8.withContiguousStorageIfAvailable { buf in
                var i = 0, upperASCII = false, upperFW = false, isASCII = true, mask: UInt64 = 0
                while i < buf.count {
                    let b0 = buf[i]
                    if b0 < 128 {
                        if b0 >= 65 && b0 <= 90 { upperASCII = true }
                        mask |= FuzzyMatcher.asciiMaskTable[Int(b0)]
                        i &+= 1
                        continue
                    }
                    isASCII = false
                    guard let sc = decodeBMPUTF8(buf, at: &i) else { return nil }
                    if sc >= 0x4E00 && sc <= 0x9FFF {
                        mask |= FuzzyMatcher.nonASCIIBit | FuzzyMatcher.cjkBit(sc)
                    } else if isSafeBasicScalar(sc) {
                        mask |= FuzzyMatcher.nonASCIIBit
                        if sc >= 0xFF21 && sc <= 0xFF3A { upperFW = true }
                    } else { return nil }
                }
                return (isASCII ? .ascii : .basicUTF8, upperASCII, upperFW, mask)
            } ?? nil
        guard let scan else { return nil }
        let folded: String
        if !scan.upperASCII && !scan.upperFW {
            folded = original ?? String(source)
        } else if !scan.upperFW {
            folded = String(unsafeUninitializedCapacity: source.utf8.count) { dest in
                source.utf8.withContiguousStorageIfAvailable { src -> Int in
                    guard let srcBase = src.baseAddress, let dstBase = dest.baseAddress else { return 0 }
                    var i = 0
                    while i < src.count {
                        i &+= foldASCIIPrefix(src: srcBase.advanced(by: i), dst: dstBase.advanced(by: i), count: src.count &- i)
                        while i < src.count && srcBase[i] >= 128 { dstBase[i] = srcBase[i]; i &+= 1 }
                    }
                    return src.count
                } ?? 0
            }
        } else { folded = source.lowercased() }
        return Self(text: folded, encoding: scan.encoding, charMask: scan.mask)
    }

    @inline(__always)
    private static func byteFrequencyRank(_ b: UInt8) -> UInt8 {
        switch b {
        case 32, 10, 9, 101: return 6
        case 116, 97, 111, 105, 110, 115, 114, 0xE4...0xE9: return 5
        case 104, 108, 100, 99, 117, 109, 112, 48...57: return 4
        case 95, 45, 47, 46, 58, 61: return 3
        case 102, 103, 121, 98, 119, 118, 107: return 2
        case 0x80...0xBF: return 1
        default: return 0
        }
    }

    /// 选出主/备两个最稀有字节作为 NEON memchr 锚点，兼顾代码符号与 UTF-8 汉字分布。
    static func rareAnchorPair(_ bytes: [UInt8]) -> (primary: Int, secondary: Int) {
        let n = bytes.count
        guard n > 1 else { return (0, 0) }
        var best1 = n &- 1, rank1 = byteFrequencyRank(bytes[best1])
        for i in 0..<(n &- 1) {
            let r = byteFrequencyRank(bytes[i])
            if r < rank1 { rank1 = r; best1 = i }
        }
        let primary = bytes[best1]
        var best2 = best1 == 0 ? n &- 1 : 0
        var rank2: UInt8 = bytes[best2] == primary ? 255 : byteFrequencyRank(bytes[best2])
        for i in 0..<n where bytes[i] != primary {
            let r = byteFrequencyRank(bytes[i])
            if r < rank2 { rank2 = r; best2 = i }
        }
        return (best1, best2)
    }

    /// NEON memchr 锚点查找 + 端字节预判 + memcmp；局部碰撞偏高切备用锚点，高密度退化（步进 < 8 B）回退 O(N) memmem。
    @inline(__always)
    static func findBytes(_ haystack: UnsafePointer<UInt8>, _ hLen: Int,
                          _ needle: UnsafePointer<UInt8>, _ nLen: Int,
                          anchorIndex: Int, altAnchorIndex: Int = 0) -> Int? {
        if nLen == 0 { return 0 }
        if nLen > hLen { return nil }
        if nLen == 1 { return memchr(haystack, Int32(needle[0]), hLen).map { UnsafeRawPointer(haystack).distance(to: $0) } }
        var curAnchor = anchorIndex, anchorByte = Int32(needle[curAnchor])
        var checkIndex = curAnchor == 0 ? nLen &- 1 : 0, checkByte = needle[checkIndex]
        var startPos = 0, misses = 0, checkBase = 0
        let maxStart = hLen &- nLen
        var switched = altAnchorIndex == curAnchor || needle[altAnchorIndex] == needle[curAnchor]
        while startPos <= maxStart {
            guard let p = memchr(haystack.advanced(by: startPos &+ curAnchor), anchorByte, (maxStart &- startPos) &+ 1) else { return nil }
            let start = UnsafeRawPointer(haystack).distance(to: UnsafeRawPointer(p)) &- curAnchor
            if haystack[start &+ checkIndex] == checkByte,
               nLen == 2 || memcmp(haystack.advanced(by: start), needle, nLen) == 0 { return start }
            startPos = start &+ 1
            misses &+= 1
            if misses == 16 {
                let progressed = startPos &- checkBase
                if !switched && progressed < 16 * 48 {
                    switched = true
                    curAnchor = altAnchorIndex
                    anchorByte = Int32(needle[curAnchor])
                    checkIndex = curAnchor == 0 ? nLen &- 1 : 0
                    checkByte = needle[checkIndex]
                } else if progressed < 16 * 8 {
                    guard startPos <= maxStart,
                          let hit = memmem(haystack.advanced(by: startPos), hLen &- startPos, needle, nLen) else { return nil }
                    return UnsafeRawPointer(haystack).distance(to: UnsafeRawPointer(hit))
                }
                misses = 0
                checkBase = startPos
            }
        }
        return nil
    }

    func findByteOffset(of pattern: BytePattern, allowSafeCJK: Bool, allowGeneralASCII: Bool,
                        checkSafeEdges: Bool = true) -> FindResult {
        guard !pattern.bytes.isEmpty else { return .found(0) }
        if (charMask & pattern.charMask) != pattern.charMask { return .miss }
        if encoding == .ascii && pattern.encoding == .basicUTF8 { return .miss }
        let isBasic = encoding == .ascii || encoding == .basicUTF8
        let fastAllowed = (isBasic && pattern.encoding != .generalUnicode)
            || (allowSafeCJK && encoding == .generalUnicodeSafeCJK && pattern.isASCIIOrCJK)
            || (allowGeneralASCII && encoding == .generalUnicode && pattern.encoding == .ascii)
        guard fastAllowed else { return .fallback }
        return text.utf8.withContiguousStorageIfAvailable { haystack -> FindResult in
            guard let hBase = haystack.baseAddress,
                  let offset = pattern.find(in: hBase, count: haystack.count) else { return .miss }
            if checkSafeEdges && !isBasic {
                // 前后紧邻非安全字节时可能接触组合音标或代理字素，保守回退原生匹配。
                let end = offset &+ pattern.bytes.count
                let prevSafe = offset == 0 || haystack[offset &- 1] < 128
                let nextSafe = end == haystack.count || haystack[end] < 128 || (haystack[end] >= 0xE4 && haystack[end] <= 0xE9)
                if !prevSafe || !nextSafe { return .fallback }
            }
            return .found(offset)
        } ?? .fallback
    }

    func containsExact(_ term: EntryPresentation.OCRQueryTerm, rawText: String) -> Bool {
        switch findByteOffset(of: term.pattern, allowSafeCJK: false, allowGeneralASCII: false) {
        case .found: return true
        case .miss: return false
        case .fallback: return FuzzyMatcher.firstExactRange(term.text, in: rawText) != nil
        }
    }
}
