import Darwin
import Foundation

enum RankingWeights {
    // 先按是否全部精确命中分组，再比较可见预览、词边界及命中位置，最后保留原始顺序。
    static let visibleExact = 300, visiblePosition = 180, visibleBoundary = 80
    static let bodyExact = 100, bodyPosition = 64, bodyBoundary = 30, positionStride = 16
    // 别名匹配中精确包含优先。模糊路径奖励可见词、连续字母、单词边界和较短跨度。
    static let aliasExact = 1000, aliasPosition = 100
    static let fuzzyVisible = 40, fuzzySpan = 32, fuzzyBoundary = 10, fuzzyAdjacent = 8
}

enum SearchRanker {
    private typealias SearchField = EntryPresentation.SearchField
    private static let alphanumericSet = CharacterSet.alphanumerics as NSCharacterSet
    // 偏移达到该阈值后，正文位置加分已归零，后续无需继续扫描计算 UTF-16 偏移。
    static let bodyPositionCutoff = RankingWeights.bodyPosition * RankingWeights.positionStride

    typealias PreparedTerm = EntryPresentation.OCRQueryTerm

    /// 仅存索引而非 Entry 值副本，避免并发归并与排序阶段反复拷贝 ARC 引用计数。
    private struct Hit { let allExact: Bool, score: Int, order: Int, ranges: [NSRange] }

    static func evaluate(_ entries: [Entry], request: QueryParser,
                         matchesSourceApp: ((String, String) -> Bool)? = nil,
                         cancelled: () -> Bool) -> HistorySearch.Result {
        guard !entries.isEmpty else { return .entries([], [:], [:]) }
        var scratch = FuzzyMatcher.Scratch()
        let preparedApps = matchesSourceApp == nil ? request.apps.map(PreparedTerm.init) : []
        var appMatchCache: [String: Bool] = [:]

        func includes(_ entry: Entry) -> Bool {
            guard request.filter.matches(entry.content) else { return false }
            guard request.tags.allSatisfy({ term in entry.tags.contains { $0.lowercased().hasPrefix(term) } }) else { return false }
            guard !request.apps.isEmpty else { return true }
            guard let source = entry.sourceAppBundleID else { return false }
            if let cached = appMatchCache[source] { return cached }
            let matched = matchesSourceApp.map { fn in request.apps.allSatisfy { fn($0, source) } }
                ?? preparedApps.allSatisfy { AppMetadataCache.shared.matchesPrepared(term: $0, bundleID: source, scratch: &scratch) }
            appMatchCache[source] = matched
            return matched
        }

        let candidates: [Int]?
        if request.filter != .all || !request.apps.isEmpty || !request.tags.isEmpty {
            var list: [Int] = []
            list.reserveCapacity(entries.count)
            for index in entries.indices {
                if cancelled() { break }
                if includes(entries[index]) { list.append(index) }
            }
            candidates = list
        } else {
            candidates = nil
        }
        if request.terms.isEmpty {
            if let candidates { return .entries(candidates.map { entries[$0] }, [:], [:]) }
            return .entries(cancelled() ? [] : entries, [:], [:])
        }

        let preparedTerms = request.terms.map(PreparedTerm.init)
        let queryMask = preparedTerms.reduce(UInt64(0)) { $0 | $1.pattern.charMask }
        let total = candidates?.count ?? entries.count

        func scanRange(_ start: Int, step: Int, scratch: inout FuzzyMatcher.Scratch) -> [Hit] {
            var local: [Hit] = [], foldBuf: [UInt8] = []
            local.reserveCapacity(min(total / step, 32))
            for pos in stride(from: start, to: total, by: step) {
                if cancelled() { break }
                let order = candidates?[pos] ?? pos
                if let hit = match(preparedTerms, queryMask: queryMask, entry: entries[order],
                                   order: order, scratch: &scratch, foldBuf: &foldBuf, cancelled: cancelled) {
                    local.append(hit)
                }
            }
            return local
        }

        var hits: [Hit]
        // 交错分配相邻长文本。后续按分数排序，同分时按原始位置排序。
        let workers = searchWorkers(entries, candidates: candidates)
        if workers > 1 && !cancelled() {
            hits = HistorySearch.parallelHits(workers: workers) { worker in
                var localScratch = FuzzyMatcher.Scratch()
                return scanRange(worker, step: workers, scratch: &localScratch)
            }.flatMap { $0 }
        } else {
            hits = scanRange(0, step: 1, scratch: &scratch)
        }

        hits.sort { $0.allExact != $1.allExact ? $0.allExact : ($0.score != $1.score ? $0.score > $1.score : $0.order < $1.order) }
        var orderedEntries: [Entry] = []
        var highlights: [String: [NSRange]] = [:], ocrSnippets: [String: EntryPresentation.OCRSnippet] = [:]
        orderedEntries.reserveCapacity(hits.count)
        highlights.reserveCapacity(hits.count)
        for hit in hits {
            if cancelled() { break }
            let entry = entries[hit.order]
            orderedEntries.append(entry)
            if !hit.ranges.isEmpty { highlights[entry.id] = hit.ranges }
            if case .image = entry.content, let ocrText = entry.ocrText, !ocrText.isEmpty {
                let foldedOCR = entry.searchSnapshot.fields?.dropFirst().first
                if let snippet = EntryPresentation.ocrSnippet(in: ocrText, foldedOCR: foldedOCR, terms: preparedTerms,
                                                              allowFuzzyFallback: !hit.allExact, scratch: &scratch) {
                    ocrSnippets[entry.id] = snippet
                }
            }
        }
        return .entries(orderedEntries, highlights, ocrSnippets)
    }

    private static func searchWorkers(_ entries: [Entry], candidates: [Int]?) -> Int {
        let count = candidates?.count ?? entries.count
        let workers = min(4, max(1, count / 64))
        guard count >= 2, workers < 4 else { return workers }
        // 只估算可并行的工作量。单条长文本最多贡献一份，短列表仍串行。
        let bytesPerWorker = 256 * 1024
        var bytes = 0
        for pos in 0..<count {
            let index = candidates?[pos] ?? pos
            let text: String
            switch entries[index].content {
            case .text(let value): text = value
            case .image: guard let value = entries[index].ocrText else { continue }; text = value
            case .files: continue
            }
            guard text.isContiguousUTF8 else { continue }
            bytes += min(text.utf8.count, bytesPerWorker)
            if bytes >= 4 * bytesPerWorker { return 4 }
        }
        return max(workers, bytes / bytesPerWorker)
    }

    private static func match(_ queryTerms: [PreparedTerm], queryMask: UInt64, entry: Entry, order: Int,
                              scratch: inout FuzzyMatcher.Scratch, foldBuf: inout [UInt8],
                              cancelled: () -> Bool) -> Hit? {
        let name = entry.nameIndex
        func nameScore(_ term: PreparedTerm) -> Int? {
            guard let name, let position = scanSingleTerm(term, in: name.field, base: 0, startsAtBoundary: true) else { return nil }
            return RankingWeights.aliasExact + position
        }
        if queryTerms.count == 1, let score = nameScore(queryTerms[0]) {
            return Hit(allExact: true, score: score, order: order, ranges: [])
        }
        let snapshot = entry.searchSnapshot
        let mask = snapshot.combinedMask | (name?.field.charMask ?? 0)
        if (mask & queryMask) != queryMask { return nil }
        // 分块扫描会一直寻找未命中的词。先移除名称已命中的词，避免为它们读完整篇正文。
        var score = 0
        let terms: [PreparedTerm]
        if snapshot.fields == nil, name != nil, queryTerms.count > 1 {
            var pending: [PreparedTerm] = []
            for term in queryTerms {
                if cancelled() { return nil }
                if let points = nameScore(term) { score += points }
                else { pending.append(term) }
            }
            if pending.isEmpty { return Hit(allExact: true, score: score, order: order, ranges: []) }
            terms = pending
        } else { terms = queryTerms }
        let uncached = snapshot.fields == nil
            ? exactScoresUncached(for: terms, in: entry, foldBuf: &foldBuf, cancelled: cancelled) : nil
        let isImage = if case .image = entry.content { true } else { false }
        var exact = true, ranges: [NSRange] = []
        var previewField: SearchField?, fuzzyIndex: FuzzyMatcher.TokenIndex?
        for (index, term) in terms.enumerated() {
            if cancelled() { return nil }
            if snapshot.fields != nil, terms.count > 1, let points = nameScore(term) {
                score += points
            } else if let position = snapshot.fields.flatMap({ exactScore(for: term, in: $0) }) ?? uncached?[index] {
                let pf = previewField ?? entry.previewSearchField
                previewField = pf
                let visible = EntryPresentation.exactPreviewRanges(term, rawPreview: entry.preview,
                                                                   foldedPreview: pf, firstOnly: isImage)
                if let first = visible.first {
                    let atBoundary = isPreviewBoundary(at: first.location, rawPreview: entry.preview, foldedPreview: pf)
                    score += RankingWeights.visibleExact + max(0, RankingWeights.visiblePosition - first.location)
                        + (atBoundary ? RankingWeights.visibleBoundary : 0)
                    if !isImage { ranges += visible }
                }
                score += RankingWeights.bodyExact + position
            } else if let name, let query = term.fuzzyQuery, (name.field.charMask & query.mask) == query.mask,
                      let match = FuzzyMatcher.fuzzy(query, index: name.fuzzyIndex, scratch: &scratch) {
                exact = false
                score += match.score
            } else if let query = term.fuzzyQuery, (snapshot.combinedMask & query.mask) == query.mask {
                let index = fuzzyIndex ?? entry.fuzzyIndex
                fuzzyIndex = index
                guard let match = FuzzyMatcher.fuzzy(query, index: index, scratch: &scratch) else { return nil }
                exact = false
                score += match.score
                if !isImage { ranges += match.ranges }
            } else { return nil }
        }
        return Hit(allExact: exact, score: score, order: order, ranges: isImage ? [] : FuzzyMatcher.merged(ranges))
    }

    @inline(__always)
    private static func isPreviewBoundary(at start: Int, rawPreview: String, foldedPreview: SearchField) -> Bool {
        if start == 0 { return true }
        if foldedPreview.encoding == .ascii,
           let result = foldedPreview.text.utf8.withContiguousStorageIfAvailable({ buf in
               start - 1 >= buf.count || !FuzzyMatcher.isASCIIAlnum(buf[start - 1])
           }) { return result }
        return !alphanumericSet.characterIsMember((rawPreview as NSString).character(at: start - 1))
    }

    static func exactScores(for terms: [String], in entry: Entry, cancelled: () -> Bool) -> [Int?] {
        let prepared = terms.map(PreparedTerm.init)
        if let fields = entry.searchSnapshot.fields { return prepared.map { exactScore(for: $0, in: fields) } }
        var foldBuf: [UInt8] = []
        return exactScoresUncached(for: prepared, in: entry, foldBuf: &foldBuf, cancelled: cancelled)
    }

    private static func exactScore(for term: PreparedTerm, in fields: [SearchField]) -> Int? {
        guard !term.pattern.bytes.isEmpty else { return nil }
        for field in fields {
            if let score = scanSingleTerm(term, in: field, base: 0, startsAtBoundary: true) { return score }
        }
        return nil
    }

    @inline(__always)
    private static func bodyScore(base: Int, localOffset: Int, boundary: Bool) -> Int {
        let pos = base >= bodyPositionCutoff ? 0 : max(0, RankingWeights.bodyPosition - (base + localOffset) / RankingWeights.positionStride)
        return pos + (boundary ? RankingWeights.bodyBoundary : 0)
    }

    private static func isBoundary(before byteOffset: Int, in haystack: UnsafeBufferPointer<UInt8>,
                                   rawText: String, rawByteBase: Int, fallback: Bool) -> Bool {
        if byteOffset == 0 { return fallback }
        let prevByte = haystack[byteOffset &- 1]
        if prevByte < 128 && (byteOffset == haystack.count || haystack[byteOffset] < 128) {
            return !FuzzyMatcher.isASCIIAlnum(prevByte)
        }
        let idx = rawText.utf8.index(rawText.utf8.startIndex, offsetBy: rawByteBase + byteOffset)
        let prev = rawText[rawText.index(before: idx)]
        return !prev.isLetter && !prev.isNumber
    }

    private static func scoreFoundByte(at byteOffset: Int, in haystack: UnsafeBufferPointer<UInt8>, isASCII: Bool,
                                       rawText: String, rawByteBase: Int, base: Int, startsAtBoundary: Bool) -> Int {
        let boundary = isBoundary(before: byteOffset, in: haystack, rawText: rawText,
                                  rawByteBase: rawByteBase, fallback: startsAtBoundary)
        let local = base >= bodyPositionCutoff ? 0
            : SearchField.utf16Count(haystack, to: byteOffset, isASCII: isASCII, limit: bodyPositionCutoff - base)
        return bodyScore(base: base, localOffset: local, boundary: boundary)
    }

    private static func scanSingleTerm(_ term: PreparedTerm, in field: SearchField, base: Int, startsAtBoundary: Bool) -> Int? {
        switch field.findByteOffset(of: term.pattern, allowSafeCJK: true, allowGeneralASCII: true) {
        case .miss: return nil
        case .found(let byteOffset):
            if let score = field.text.utf8.withContiguousStorageIfAvailable({ haystack in
                scoreFoundByte(at: byteOffset, in: haystack, isASCII: field.encoding == .ascii,
                               rawText: field.text, rawByteBase: 0, base: base, startsAtBoundary: startsAtBoundary)
            }) { return score }
        case .fallback: break
        }
        let text = field.text
        guard let start = text.range(of: term.text)?.lowerBound else { return nil }
        let boundary = start == text.startIndex ? startsAtBoundary : {
            let prev = text[text.index(before: start)]
            return !prev.isLetter && !prev.isNumber
        }()
        return bodyScore(base: base, localOffset: base >= bodyPositionCutoff ? 0 : start.utf16Offset(in: text), boundary: boundary)
    }

    /// 对 >1 MiB 未缓存大字段按 64 KiB 分块重叠扫描并在块间响应取消；纯快速词项走 32 字节展开 SWAR 折叠与 NEON memchr。
    static func exactScoresUncached(for terms: [PreparedTerm], in entry: Entry,
                                    foldBuf: inout [UInt8], cancelled: () -> Bool) -> [Int?] {
        var scores = Array<Int?>(repeating: nil, count: terms.count), remaining = terms.count
        let maxTermBytes = terms.reduce(0) { max($0, $1.pattern.bytes.count) }
        let chunkBytes = max(64 * 1024, maxTermBytes * 2)
        // 为跨块重叠留出字符边界对齐余量，保证无换行单行大文本不会漏检跨块词项。
        let overlapBytes = max(256, maxTermBytes + 64)
        let allFastTerms = terms.allSatisfy { $0.pattern.encoding != .generalUnicode }
        if allFastTerms && foldBuf.count < chunkBytes + 4096 + 8 {
            foldBuf = Array(repeating: 0, count: chunkBytes + 4096 + 8)
        }
        for rawText in entry.content.searchFields(ocrText: entry.ocrText) where remaining > 0 {
            var text = rawText
            text.makeContiguousUTF8()
            text.utf8.withContiguousStorageIfAvailable { full in
                scanUncachedField(full, text: text, terms: terms, allFastTerms: allFastTerms,
                                  chunkBytes: chunkBytes, overlapBytes: overlapBytes,
                                  scores: &scores, remaining: &remaining, foldBuf: &foldBuf, cancelled: cancelled)
            }
        }
        return scores
    }

    private static func scanUncachedField(
        _ full: UnsafeBufferPointer<UInt8>, text: String, terms: [PreparedTerm], allFastTerms: Bool,
        chunkBytes: Int, overlapBytes: Int, scores: inout [Int?], remaining: inout Int,
        foldBuf: inout [UInt8], cancelled: () -> Bool
    ) {
        guard let fullBase = full.baseAddress else { return }
        let total = full.count
        var start = 0, base = 0
        while start < total && remaining > 0 && !cancelled() {
            let cut = min(start + chunkBytes, total)
            let end: Int, nextStart: Int
            if cut == total {
                end = total
                nextStart = total
            } else {
                var nlPos = -1, wsPos = -1
                for k in cut..<min(cut + 4096, total) {
                    let b = full[k]
                    if b == 10 { nlPos = k; break }
                    if wsPos < 0 && (b == 32 || b == 9 || b == 13) { wsPos = k }
                }
                if nlPos >= 0 {
                    end = nlPos + 1
                    nextStart = end
                } else {
                    end = alignBoundary(full, in: text, at: wsPos >= 0 ? wsPos + 1 : cut, limit: total, grapheme: !allFastTerms)
                    let cand = end == total ? total
                        : alignBoundary(full, in: text, at: max(start, end - overlapBytes), limit: end, grapheme: !allFastTerms)
                    nextStart = cand > start ? cand : end
                }
            }

            let len = end - start
            let startsAtBoundary = isBoundary(before: start, in: full, rawText: text, rawByteBase: 0, fallback: true)
            let foldedFast = allFastTerms
                ? SearchField.foldChunk(from: fullBase.advanced(by: start), count: len, into: &foldBuf)
                : (isASCII: false, isSafe: false)
            var isASCII = foldedFast.isASCII

            if foldedFast.isSafe {
                foldBuf.withUnsafeBufferPointer { haystack in
                    guard let hBase = haystack.baseAddress else { return }
                    for index in terms.indices where scores[index] == nil {
                        let pat = terms[index].pattern
                        guard !pat.bytes.isEmpty, !(isASCII && pat.encoding == .basicUTF8),
                              let byteOffset = pat.find(in: hBase, count: len) else { continue }
                        scores[index] = scoreFoundByte(at: byteOffset, in: haystack, isASCII: isASCII, rawText: text,
                                                       rawByteBase: start, base: base, startsAtBoundary: startsAtBoundary)
                        remaining -= 1
                    }
                }
            } else {
                let sIdx = text.utf8.index(text.utf8.startIndex, offsetBy: start)
                let eIdx = text.utf8.index(text.utf8.startIndex, offsetBy: end)
                let folded = SearchField.makeFolded(text[sIdx..<eIdx])
                isASCII = folded.encoding == .ascii
                for index in terms.indices where scores[index] == nil {
                    if let score = scanSingleTerm(terms[index], in: folded, base: base, startsAtBoundary: startsAtBoundary) {
                        scores[index] = score
                        remaining -= 1
                    }
                }
            }

            if base < bodyPositionCutoff { base += SearchField.utf16Count(full, from: start, to: nextStart, isASCII: isASCII) }
            start = nextStart
        }
    }

    private static func alignBoundary(_ buf: UnsafeBufferPointer<UInt8>, in text: String,
                                      at pos: Int, limit: Int, grapheme: Bool) -> Int {
        var idx = pos
        while idx < limit && (buf[idx] & 0xC0) == 0x80 { idx &+= 1 }
        guard grapheme, idx < limit else { return idx }
        var strIdx = text.utf8.index(text.utf8.startIndex, offsetBy: idx)
        let endIdx = text.utf8.index(text.utf8.startIndex, offsetBy: limit)
        while strIdx < endIdx && strIdx.samePosition(in: text) == nil { text.utf8.formIndex(after: &strIdx) }
        return text.utf8.distance(from: text.utf8.startIndex, to: strIdx)
    }
}
