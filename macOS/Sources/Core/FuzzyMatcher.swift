import Darwin
import Foundation

private struct FuzzyTokenBuilder {
    var unionMask: UInt64 = 0
    var masks: [UInt64] = [], metas: [FuzzyMatcher.TokenIndex.Meta] = [], bytes: [UInt8] = []
    private var buckets: [Int32] = [], bucketCount = 0

    @inline(__always)
    private static func hashBytes(_ ptr: UnsafePointer<UInt8>, count: Int) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for i in 0..<count { h = (h ^ UInt64(ptr[i])) &* 1099511628211 }
        return h
    }

    @inline(__always)
    private static func isTokenSeparator(_ ch: Character) -> Bool {
        if ch.isLetter || ch.isNumber { return false }
        guard ch.unicodeScalars.count == 1, let v = ch.unicodeScalars.first?.value else { return true }
        return v != 95 && v != 45 && v != 46 && v != 58
    }

    /// 返回可写入的空槽位索引；若词元已存在则返回 -1。
    @inline(__always)
    private func findSlot(_ ptr: UnsafePointer<UInt8>, len: Int, in base: UnsafePointer<UInt8>?) -> Int {
        let tableMask = buckets.count - 1
        var slot = Int(truncatingIfNeeded: Self.hashBytes(ptr, count: len)) & tableMask
        while true {
            let existing = buckets[slot]
            if existing < 0 { return slot }
            let em = metas[Int(existing)]
            if Int(em.byteLength) == len, let base,
               memcmp(base.advanced(by: Int(em.byteStart)), ptr, len) == 0 { return -1 }
            slot = (slot &+ 1) & tableMask
        }
    }

    private mutating func growBuckets() {
        var cap = max(16, buckets.count * 2)
        while cap < masks.count * 2 { cap <<= 1 }
        buckets = Array(repeating: -1, count: cap)
        bucketCount = 0
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for index in 0..<metas.count {
                let m = metas[index]
                let slot = findSlot(base.advanced(by: Int(m.byteStart)), len: Int(m.byteLength), in: base)
                if slot >= 0 { buckets[slot] = Int32(index); bucketCount += 1 }
            }
        }
    }

    private mutating func appendRaw(_ ptr: UnsafePointer<UInt8>, count len: Int, previewOffset: Int32, mask: UInt64) {
        guard len > 0, len <= 1024 else { return }
        var targetSlot = -1
        if previewOffset < 0 {
            if bucketCount * 2 >= buckets.count { growBuckets() }
            targetSlot = bytes.withUnsafeBufferPointer { findSlot(ptr, len: len, in: $0.baseAddress) }
            if targetSlot < 0 { return }
        }
        let tokenIndex = masks.count, byteStart = UInt32(bytes.count)
        bytes.append(contentsOf: UnsafeBufferPointer(start: ptr, count: len))
        masks.append(mask)
        metas.append(FuzzyMatcher.TokenIndex.Meta(byteStart: byteStart, byteLength: UInt16(len), previewOffset: previewOffset))
        unionMask |= mask
        if targetSlot >= 0 { buckets[targetSlot] = Int32(tokenIndex); bucketCount += 1 }
    }

    mutating func appendSplit(_ text: Substring, forPreview: Bool) {
        let resume = text.utf8.withContiguousStorageIfAvailable { buf -> (Int, Int)? in
            guard let base = buf.baseAddress else { return nil }
            var i = 0, startByte = 0, utf16Offset = 0, startUTF16 = 0, mask: UInt64 = 0
            func emitAndReset(_ endByte: Int, nextByte: Int) {
                let utf16Len = utf16Offset &- startUTF16
                if utf16Len > 0 && utf16Len <= 256 {
                    appendRaw(base.advanced(by: startByte), count: endByte &- startByte,
                              previewOffset: forPreview ? Int32(startUTF16) : -1, mask: mask)
                }
                utf16Offset &+= 1
                startByte = nextByte
                startUTF16 = utf16Offset
                mask = 0
            }
            while i < buf.count {
                let b0 = buf[i]
                if b0 < 128 {
                    let bit = FuzzyMatcher.asciiMaskTable[Int(b0)]
                    if bit == 0 { emitAndReset(i, nextByte: i &+ 1) } else { mask |= bit; utf16Offset &+= 1 }
                    i &+= 1
                    continue
                }
                let charStart = i
                guard let scalar = EntryPresentation.SearchField.decodeBMPUTF8(buf, at: &i) else { return (startByte, startUTF16) }
                if scalar >= 0x4E00 && scalar <= 0x9FFF {
                    mask |= FuzzyMatcher.nonASCIIBit | FuzzyMatcher.cjkBit(scalar)
                    utf16Offset &+= 1
                } else if FuzzyMatcher.isKnownNonASCIISeparator(scalar) {
                    emitAndReset(charStart, nextByte: i)
                } else { return (startByte, startUTF16) }
            }
            emitAndReset(buf.count, nextByte: buf.count)
            return nil
        } ?? (0, 0)
        guard let (startByte, utf16Offset) = resume else { return }

        // 已结束的词无需重新分词和去重。若组合字符附在分隔符上，从该字符的开头继续。
        var startUTF16 = utf16Offset
        var start = text.utf8.index(text.startIndex, offsetBy: startByte)
        while start > text.startIndex && String.Index(start, within: text) == nil {
            text.unicodeScalars.formIndex(before: &start)
            startUTF16 -= 1 // 快速分词只处理单个 UTF-16 单元的标量。
        }
        var offset = startUTF16, mask: UInt64 = 0
        func finish(_ end: String.Index) {
            guard start < end, offset - startUTF16 <= 256 else { return }
            var token = text[start..<end]
            token.withUTF8 { buf in
                if let base = buf.baseAddress {
                    appendRaw(base, count: buf.count, previewOffset: forPreview ? Int32(startUTF16) : -1, mask: mask)
                }
            }
        }
        for index in text[start...].indices {
            let ch = text[index]
            if Self.isTokenSeparator(ch) {
                finish(index)
                offset += ch.utf16.count
                start = text.index(after: index)
                startUTF16 = offset
                mask = 0
            } else {
                if ch.unicodeScalars.count == 1, let v = ch.unicodeScalars.first?.value {
                    let bit = v < 128 ? FuzzyMatcher.asciiBit(UInt8(v))
                        : (v >= 0x4E00 && v <= 0x9FFF ? (FuzzyMatcher.nonASCIIBit | FuzzyMatcher.cjkBit(v)) : 0)
                    mask |= bit != 0 ? bit : ~UInt64(0)
                } else { mask = ~UInt64(0) }
                offset += ch.utf16.count
            }
        }
        finish(text.endIndex)
    }

    func build() -> FuzzyMatcher.TokenIndex { .init(unionMask: unionMask, masks: masks, metas: metas, bytes: bytes) }
}

package enum FuzzyMatcher {
    static let nonASCIIBit: UInt64 = 1 << 63

    /// 128 项 ASCII 字符掩码查找表：大小写字母映射到同一位，无分支完成掩码聚合与分隔符判定。
    static let asciiMaskTable: [UInt64] = {
        var table = Array<UInt64>(repeating: 0, count: 128)
        for c in 97...122 {
            let bit = UInt64(1) << UInt64(c - 97)
            table[c] = bit
            table[c - 32] = bit
        }
        for c in 48...57 { table[c] = UInt64(1) << UInt64(26 + (c - 48)) }
        for (byte, bit) in [(95, 36), (45, 37), (46, 38), (58, 39)] { table[byte] = UInt64(1) << bit }
        return table
    }()

    /// 平铺原始 UTF-8 字节，避免为每个词分配字符串。非预览词的 previewOffset 为 -1。
    struct TokenIndex {
        struct Meta { let byteStart: UInt32, byteLength: UInt16, previewOffset: Int32 }
        // 位 0..39 记录 ASCII 词元字符，位 40..62 记录常用汉字散列，位 63 标记含非 ASCII 字符。
        let unionMask: UInt64, masks: [UInt64], metas: [Meta], bytes: [UInt8]
    }

    struct Match { let score: Int, ranges: [NSRange] }

    struct Path {
        let start: Int32, letterScore: Int32, strongHits: Int32, previous: Int32
        var gen: Int32
        static let empty = Path(start: 0, letterScore: 0, strongHits: 0, previous: -1, gen: 0)

        @inline(__always)
        func score(endingAt end: Int) -> Int { Int(letterScore) + max(0, RankingWeights.fuzzySpan - (end - Int(start) + 1)) }

        @inline(__always)
        func isPreferred(to other: Path, endingAt end: Int, ascii: Bool) -> Bool {
            // 短中文词优先保留起点靠后的路径，后续字仍有足够的跨度可用。
            if !ascii && start != other.start { return start > other.start }
            if strongHits != other.strongHits { return strongHits > other.strongHits }
            return score(endingAt: end) > other.score(endingAt: end)
        }
    }

    /// 每次查询只准备一次词项拆解、ASCII/BMP 码点和过滤掩码，避免在所有记录上重复分配。
    struct PreparedQuery {
        let letters: [String], ascii: Bool, asciiBytes: [UInt8]?, bmpScalars: [UInt32]?, mask: UInt64

        init?(_ term: String) {
            // 超过 64 个字符只做精确搜索，避免为整段粘贴的文本逐字分配字符串。
            let query = term.prefix(65).map { $0.lowercased() }
            guard (2...64).contains(query.count) else { return nil }
            var bytes: [UInt8]? = [], bmp: [UInt32]? = [], mask: UInt64 = 0
            for needle in query {
                guard needle.unicodeScalars.count == 1, let v = needle.unicodeScalars.first?.value else {
                    bytes = nil
                    bmp = nil
                    continue
                }
                if v < 128 {
                    bytes?.append(UInt8(v))
                    bmp?.append(v)
                    mask |= FuzzyMatcher.asciiBit(UInt8(v))
                } else {
                    bytes = nil
                    if v <= 0xFFFF && EntryPresentation.SearchField.isSafeBasicScalar(v) { bmp?.append(v) } else { bmp = nil }
                    if v >= 0x4E00 && v <= 0x9FFF { mask |= FuzzyMatcher.cjkBit(v) }
                }
            }
            letters = query
            ascii = term.utf8.allSatisfy { $0 < 128 }
            asciiBytes = bytes
            bmpScalars = bmp
            self.mask = mask
        }
    }

    /// 在单次搜索的全量记录间复用动态规划缓冲，消除逐词元数组分配。
    struct Scratch {
        struct DP {
            // 单块连续缓冲存 ping-pong 两行 Path，减少分配并提升 L1 局部性。
            var paths: [Path] = [], backtrack: [Int32] = [], positions: [Int] = []
            var generation: Int32 = 0

            mutating func ensureCapacity(length: Int, queryCount: Int) {
                if paths.count < length * 2 { paths = Array(repeating: .empty, count: length * 2) }
                if backtrack.count < queryCount * length { backtrack = Array(repeating: -1, count: queryCount * length) }
                if positions.count < queryCount { positions = Array(repeating: 0, count: queryCount) }
                // 代次递增替代每轮清零，仅在极罕见回绕前归零。
                if generation > Int32.max - 128 {
                    for i in paths.indices { paths[i].gen = 0 }
                    generation = 0
                }
            }
        }

        var dp = DP()
        var lowerASCII: [UInt8] = [], bmpRaw: [UInt32] = [], bmpLower: [UInt32] = []
        var letters: [Character] = [], folded: [String] = [], boundaries: [Bool] = []
    }

    @inline(__always) static func asciiBit(_ byte: UInt8) -> UInt64 { byte < 128 ? asciiMaskTable[Int(byte)] : 0 }
    @inline(__always) static func cjkBit(_ scalarValue: UInt32) -> UInt64 {
        UInt64(1) << (40 + (((UInt64(scalarValue) &* 2654435761) >> 24) % 23))
    }
    @inline(__always) static func isASCIIAlnum(_ byte: UInt8) -> Bool {
        (byte >= 97 && byte <= 122) || (byte >= 65 && byte <= 90) || (byte >= 48 && byte <= 57)
    }

    @inline(__always)
    static func isKnownNonASCIISeparator(_ v: UInt32) -> Bool {
        switch v {
        case 0x00A0, 0x00B7, 0x00D7, 0x00F7, 0x2010...0x2027, 0x2190...0x21FF,
             0x2300...0x2328, 0x232B...0x23FF, 0x3000...0x3002, 0x3008...0x301F,
             0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF5E: return true
        default: return false
        }
    }

    static func tokenIndex(preview: String, content: Content, ocrText: String? = nil) -> TokenIndex {
        var builder = FuzzyTokenBuilder()
        builder.appendSplit(preview[...], forPreview: true)
        switch content {
        case let .text(text):
            if preview != text { builder.appendSplit(text.prefix(4096), forPreview: false) }
        case let .files(paths):
            // 分词器已将斜杠视为分隔符，每条路径只需扫描一次。
            for path in paths { builder.appendSplit(path[...], forPreview: false) }
        case .image:
            if let ocrText, !ocrText.isEmpty { builder.appendSplit(ocrText.prefix(4096), forPreview: false) }
        }
        return builder.build()
    }

    static func previewTokenIndex(_ text: Substring) -> TokenIndex {
        var builder = FuzzyTokenBuilder()
        builder.appendSplit(text, forPreview: true)
        return builder.build()
    }

    static func firstExactRange(_ term: String, in text: String) -> NSRange? {
        guard !term.isEmpty else { return nil }
        let range = (text as NSString).range(of: term, options: .caseInsensitive)
        return (range.location != NSNotFound && range.length > 0) ? range : nil
    }

    static func exactRanges(_ term: String, in text: String) -> [NSRange] {
        guard !term.isEmpty else { return [] }
        let target = text as NSString
        var ranges: [NSRange] = [], position = 0
        while position < target.length {
            let range = target.range(of: term, options: .caseInsensitive,
                                     range: NSRange(location: position, length: target.length - position))
            guard range.location != NSNotFound, range.length > 0 else { break }
            ranges.append(range)
            position = NSMaxRange(range)
        }
        return ranges
    }

    static func merged(_ ranges: [NSRange]) -> [NSRange] {
        let allPositive = ranges.allSatisfy { $0.length > 0 }
        if ranges.count <= 1 { return allPositive ? ranges : [] }
        // 已严格递增、正长且互不相邻时零分配直接复用原数组。
        if allPositive && zip(ranges, ranges.dropFirst()).allSatisfy({ NSMaxRange($0) < $1.location }) { return ranges }
        let ordered = (allPositive ? ranges : ranges.filter { $0.length > 0 }).sorted { $0.location < $1.location }
        var result: [NSRange] = []
        result.reserveCapacity(ordered.count)
        for range in ordered {
            if let last = result.last, NSMaxRange(last) >= range.location { result[result.count - 1] = NSUnionRange(last, range) }
            else { result.append(range) }
        }
        return result
    }
}
