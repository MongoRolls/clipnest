import Foundation

extension FuzzyMatcher {
    private typealias DPOutcome = (score: Int, bestEnd: Int, length: Int)
    private enum BMPOutcome { case matched(DPOutcome), noMatch, fallback }

    package static func score(_ query: String, in text: String) -> Int? {
        let term = query.lowercased()
        if term.isEmpty { return 0 }
        if let position = firstExactRange(term, in: text) {
            return RankingWeights.aliasExact + max(0, RankingWeights.aliasPosition - position.location)
        }
        guard let prepared = PreparedQuery(term) else { return nil }
        var scratch = Scratch()
        return fuzzy(prepared, index: previewTokenIndex(text[...]), scratch: &scratch)?.score
    }

    /// 针对紧凑 SoA 词元索引的高速模糊匹配：整条 unionMask 一次排除 + 连续 masks 顺序扫描 + 零闭包 ASCII/BMP DP。
    static func fuzzy(_ prepared: PreparedQuery, index: TokenIndex, scratch: inout Scratch) -> Match? {
        let queryMask = prepared.mask
        guard (index.unionMask & queryMask) == queryMask, !index.masks.isEmpty else { return nil }
        var best: Match?
        index.masks.withUnsafeBufferPointer { masksBuf in
            index.metas.withUnsafeBufferPointer { metasBuf in
                index.bytes.withUnsafeBufferPointer { bytesBuf in
                    guard let bytesBase = bytesBuf.baseAddress else { return }
                    for i in 0..<masksBuf.count where (masksBuf[i] & queryMask) == queryMask {
                        let meta = metasBuf[i]
                        let slice = UnsafeBufferPointer(start: bytesBase.advanced(by: Int(meta.byteStart)),
                                                        count: Int(meta.byteLength))
                        guard let (out, fixedWidth) = matchToken(mask: masksBuf[i], slice: slice,
                                                                 prepared: prepared, scratch: &scratch) else { continue }
                        let previewOffset = meta.previewOffset >= 0 ? Int(meta.previewOffset) : nil
                        let score = out.score + (previewOffset == nil ? 0 : RankingWeights.fuzzyVisible)
                        if best == nil || score > best!.score {
                            let ranges = previewRanges(previewOffset: previewOffset, bestEnd: out.bestEnd, length: out.length,
                                                       queryCount: prepared.letters.count, fixedWidth: fixedWidth, scratch: &scratch)
                            best = Match(score: score, ranges: ranges)
                        }
                    }
                }
            }
        }
        return best
    }

    private static func matchToken(mask: UInt64, slice: UnsafeBufferPointer<UInt8>,
                                   prepared: PreparedQuery, scratch: inout Scratch) -> (DPOutcome, Bool)? {
        if (mask & nonASCIIBit) == 0 {
            return prepared.asciiBytes.flatMap { bestASCIIPath(for: $0, in: slice, ascii: prepared.ascii, scratch: &scratch) }
                .map { ($0, true) }
        }
        if let queryBMP = prepared.bmpScalars {
            switch bestBMPPath(for: queryBMP, in: slice, ascii: prepared.ascii, scratch: &scratch) {
            case .noMatch: return nil
            case .matched(let out): return (out, true)
            case .fallback: break
            }
        }
        return bestUnicodePath(for: prepared.letters, in: String(decoding: slice, as: UTF8.self),
                               ascii: prepared.ascii, scratch: &scratch).map { ($0, false) }
    }

    private static func previewRanges(previewOffset: Int?, bestEnd: Int, length: Int,
                                      queryCount: Int, fixedWidth: Bool, scratch: inout Scratch) -> [NSRange] {
        guard var offset = previewOffset else { return [] }
        var end = bestEnd
        for step in stride(from: queryCount - 1, through: 0, by: -1) {
            scratch.dp.positions[step] = end
            end = Int(scratch.dp.backtrack[step * length + end])
        }
        if fixedWidth {
            return (0..<queryCount).map { NSRange(location: offset + scratch.dp.positions[$0], length: 1) }
        }
        var ranges: [NSRange] = []
        ranges.reserveCapacity(queryCount)
        var matchStep = 0, nextMatch = scratch.dp.positions[0]
        for idx in 0..<length {
            let utf16Length = scratch.letters[idx].utf16.count
            if idx == nextMatch {
                ranges.append(NSRange(location: offset, length: utf16Length))
                matchStep += 1
                if matchStep == queryCount { break }
                nextMatch = scratch.dp.positions[matchStep]
            }
            offset += utf16Length
        }
        return ranges
    }

    private static func bestASCIIPath(for query: [UInt8], in buf: UnsafeBufferPointer<UInt8>,
                                      ascii: Bool, scratch: inout Scratch) -> DPOutcome? {
        let n = buf.count, m = query.count
        guard n >= m else { return nil }
        if scratch.lowerASCII.count < n { scratch.lowerASCII = Array(repeating: 0, count: max(n, 256)) }
        if scratch.boundaries.count < n { scratch.boundaries = Array(repeating: false, count: max(n, 256)) }
        let matched = scratch.lowerASCII.withUnsafeMutableBufferPointer { lowerBuf -> Bool in
            var qIndex = 0, target = query[0]
            for i in 0..<n {
                var b = buf[i]
                if b >= 65 && b <= 90 { b &+= 32 }
                lowerBuf[i] = b
                if qIndex < m && b == target {
                    qIndex &+= 1
                    if qIndex < m { target = query[qIndex] }
                }
            }
            return qIndex == m
        }
        guard matched else { return nil }
        scratch.boundaries.withUnsafeMutableBufferPointer { boundBuf in
            boundBuf[0] = true
            for k in 1..<n {
                let prev = buf[k &- 1], cur = buf[k]
                boundBuf[k] = !isASCIIAlnum(prev) || ((cur >= 65 && cur <= 90) && (prev >= 97 && prev <= 122))
            }
        }
        return runDP(query: query, lower: scratch.lowerASCII, length: n, boundaries: scratch.boundaries, ascii: ascii, dp: &scratch.dp)
    }

    @inline(__always)
    private static func isBMPAlnum(_ v: UInt32) -> Bool {
        if v < 128 { return isASCIIAlnum(UInt8(v)) }
        switch v {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xFF10...0xFF19, 0xFF21...0xFF3A, 0xFF41...0xFF5A: return true
        default: return false
        }
    }

    /// 零分配 BMP 码点模糊匹配（覆盖中英文与全角混排词元），消除逐字 Character.lowercased() 堆分配。
    private static func bestBMPPath(for query: [UInt32], in buf: UnsafeBufferPointer<UInt8>,
                                    ascii: Bool, scratch: inout Scratch) -> BMPOutcome {
        let m = query.count
        scratch.bmpRaw.removeAll(keepingCapacity: true)
        scratch.bmpLower.removeAll(keepingCapacity: true)
        var i = 0, qIndex = 0, target = query[0]
        while i < buf.count {
            let b0 = buf[i]
            let sc: UInt32
            if b0 < 128 {
                sc = UInt32(b0)
                i &+= 1
            } else {
                guard let decoded = EntryPresentation.SearchField.decodeBMPUTF8(buf, at: &i) else { return .fallback }
                sc = decoded
            }
            let lower: UInt32
            if sc < 128 {
                lower = (sc >= 65 && sc <= 90) ? (sc &+ 32) : sc
            } else if (sc >= 0x4E00 && sc <= 0x9FFF) || (sc >= 0x3400 && sc <= 0x4DBF) || isKnownNonASCIISeparator(sc) {
                lower = sc
            } else if sc >= 0xFF01 && sc <= 0xFF5E {
                lower = (sc >= 0xFF21 && sc <= 0xFF3A) ? (sc &+ 32) : sc
            } else {
                return .fallback
            }
            scratch.bmpRaw.append(sc)
            scratch.bmpLower.append(lower)
            if qIndex < m && lower == target {
                qIndex &+= 1
                if qIndex < m { target = query[qIndex] }
            }
        }
        let n = scratch.bmpRaw.count
        guard n >= m && qIndex == m else { return .noMatch }
        if scratch.boundaries.count < n { scratch.boundaries = Array(repeating: false, count: max(n, 256)) }
        scratch.boundaries.withUnsafeMutableBufferPointer { boundBuf in
            boundBuf[0] = true
            for k in 1..<n {
                let prev = scratch.bmpRaw[k &- 1], cur = scratch.bmpRaw[k]
                let curUpper = (cur >= 65 && cur <= 90) || (cur >= 0xFF21 && cur <= 0xFF3A)
                let prevLower = (prev >= 97 && prev <= 122) || (prev >= 0xFF41 && prev <= 0xFF5A)
                boundBuf[k] = !isBMPAlnum(prev) || (curUpper && prevLower)
            }
        }
        return runDP(query: query, lower: scratch.bmpLower, length: n,
                     boundaries: scratch.boundaries, ascii: ascii, dp: &scratch.dp).map(BMPOutcome.matched) ?? .noMatch
    }

    private static func bestUnicodePath(for query: [String], in text: String,
                                        ascii: Bool, scratch: inout Scratch) -> DPOutcome? {
        let m = query.count
        scratch.letters.removeAll(keepingCapacity: true)
        scratch.letters.append(contentsOf: text)
        let n = scratch.letters.count
        guard n >= m else { return nil }
        scratch.folded.removeAll(keepingCapacity: true)
        scratch.folded.reserveCapacity(n)
        var qIndex = 0, target = query[0]
        for char in scratch.letters {
            let foldedChar = char.lowercased()
            scratch.folded.append(foldedChar)
            if qIndex < m && foldedChar == target {
                qIndex += 1
                if qIndex < m { target = query[qIndex] }
            }
        }
        guard qIndex == m else { return nil }
        if scratch.boundaries.count < n { scratch.boundaries = Array(repeating: false, count: max(n, 256)) }
        scratch.boundaries[0] = true
        for at in 1..<n {
            let prev = scratch.letters[at - 1]
            scratch.boundaries[at] = !(prev.isLetter || prev.isNumber) || (scratch.letters[at].isUppercase && prev.isLowercase)
        }
        return runDP(query: query, lower: scratch.folded, length: n, boundaries: scratch.boundaries, ascii: ascii, dp: &scratch.dp)
    }

    @inline(__always)
    private static func runDP<Element: Equatable>(
        query: [Element], lower: [Element], length n: Int,
        boundaries: [Bool], ascii: Bool, dp: inout Scratch.DP
    ) -> DPOutcome? {
        dp.ensureCapacity(length: n, queryCount: query.count)
        return query.withUnsafeBufferPointer { needle in
            lower.withUnsafeBufferPointer { lowerBuf in
                boundaries.withUnsafeBufferPointer { boundBuf in
                    dp.paths.withUnsafeMutableBufferPointer { pathsBuf in
                        dp.backtrack.withUnsafeMutableBufferPointer { btBuf in
                            runDirectDP(length: n, queryCount: query.count, ascii: ascii,
                                        needle: needle, lower: lowerBuf, boundaries: boundBuf,
                                        paths: pathsBuf.baseAddress!, backtrack: btBuf.baseAddress!,
                                        generation: &dp.generation)
                        }
                    }
                }
            }
        }
    }

    /// 泛型零闭包指针 DP：WMO 下对 UInt8 / UInt32 / String 自动特化，代次内嵌于单块 ping-pong Path 缓冲。
    @inline(__always)
    private static func runDirectDP<Element: Equatable>(
        length n: Int, queryCount m: Int, ascii: Bool,
        needle: UnsafeBufferPointer<Element>, lower: UnsafeBufferPointer<Element>, boundaries: UnsafeBufferPointer<Bool>,
        paths: UnsafeMutablePointer<Path>, backtrack btBase: UnsafeMutablePointer<Int32>, generation: inout Int32
    ) -> DPOutcome? {
        generation &+= 1
        var prevGen = generation, prevMin = n, prevMax = -1
        var prevP = paths, nextP = paths.advanced(by: n)
        for end in 0...(n - m) where lower[end] == needle[0] {
            let b: Int32 = boundaries[end] ? 1 : 0
            prevP[end] = Path(start: Int32(end), letterScore: Int32(RankingWeights.fuzzyBoundary) * b,
                              strongHits: b, previous: -1, gen: prevGen)
            btBase[end] = -1
            if end < prevMin { prevMin = end }
            prevMax = end
        }
        guard prevMax >= 0 else { return nil }

        for step in 1..<m {
            generation &+= 1
            let curGen = generation, endLow = max(step, prevMin + 1), endHigh = min(n - m + step, prevMax + 16)
            guard endLow <= endHigh else { return nil }
            var curMin = n, curMax = -1
            let rowOffset = step * n, stepNeedle = needle[step]
            for pos in endLow...endHigh where lower[pos] == stepNeedle {
                let b: Int32 = boundaries[pos] ? 1 : 0
                var hasBest = false, bestPath = Path.empty
                for prior in max(prevMin, pos - 16)...min(pos - 1, prevMax) {
                    let path = prevP[prior]
                    guard path.gen == prevGen, ascii || (pos - Int(path.start) + 1) <= m * 3 else { continue }
                    let adj: Int32 = prior + 1 == pos ? 1 : 0
                    let bonus = Int32(RankingWeights.fuzzyBoundary) * b + Int32(RankingWeights.fuzzyAdjacent) * adj
                    let candidate = Path(start: path.start, letterScore: path.letterScore + bonus,
                                         strongHits: path.strongHits + b + adj, previous: Int32(prior), gen: curGen)
                    if !hasBest || candidate.isPreferred(to: bestPath, endingAt: pos, ascii: ascii) {
                        bestPath = candidate
                        hasBest = true
                    }
                }
                if hasBest {
                    nextP[pos] = bestPath
                    btBase[rowOffset + pos] = bestPath.previous
                    if pos < curMin { curMin = pos }
                    curMax = pos
                }
            }
            guard curMax >= 0 else { return nil }
            swap(&prevP, &nextP)
            (prevGen, prevMin, prevMax) = (curGen, curMin, curMax)
        }

        var bestEnd = -1, bestScore = Int.min
        for fin in prevMin...prevMax {
            let path = prevP[fin]
            guard path.gen == prevGen, !ascii || m < 3 || Int(path.strongHits) * 3 >= m * 2 else { continue }
            let score = path.score(endingAt: fin)
            if score > bestScore { bestEnd = fin; bestScore = score }
        }
        return bestEnd >= 0 ? (bestScore, bestEnd, n) : nil
    }
}
