import Darwin
import Foundation

private struct RegexPrefilter {
    typealias SearchField = EntryPresentation.SearchField
    let literals: [SearchField.BytePattern]
    let combinedMask: UInt64, asciiOnlyMask: UInt64
    let caseInsensitive: Bool
    // 无嵌套量词、无反向引用、无 (? 扩展且不含多个无界通配符时，ICU 为线性时间，短字段可省去 .reportProgress 回调风暴。
    let linearSafe: Bool

    static func build(for expression: NSRegularExpression) -> Self? {
        let chars = Array(expression.pattern.unicodeScalars), n = chars.count
        var i = 0, depth = 0, wildcardQuantifiers = 0, totalGroups = 0
        var inClass = false, prevWasWildcard = false
        var groupHasQuantifier: [Bool] = [], currentRun: [UnicodeScalar] = [], runs: [String] = []

        func flushRun() {
            if currentRun.count >= 2 { runs.append(String(String.UnicodeScalarView(currentRun))) }
            currentRun.removeAll(keepingCapacity: true)
        }
        func isQuantifier(_ idx: Int) -> Bool {
            idx < n && (chars[idx].value == 42 || chars[idx].value == 43 || chars[idx].value == 123)
        }

        while i < n {
            let sc = chars[i], v = sc.value
            if v == 92 {
                guard i + 1 < n else { return nil }
                let next = chars[i + 1]
                let punctuation = next.isASCII && !FuzzyMatcher.isASCIIAlnum(UInt8(next.value))
                // Unicode、属性与引用等转义可能继续消费后面的字符，交给 ICU 解析。
                guard punctuation || "dDsSwW".unicodeScalars.contains(next) else { return nil }
                if !inClass {
                    if punctuation && depth == 0 { currentRun.append(next) } else { flushRun() }
                }
                prevWasWildcard = false
                i += 2
                continue
            }
            if inClass {
                if v == 91 { return nil }
                if v == 93 { inClass = false }
                i += 1
                continue
            }
            let wasWildcard = prevWasWildcard
            prevWasWildcard = false
            switch v {
            case 91: // '['
                flushRun()
                inClass = true
                i += 1
                if i < n && chars[i].value == 94 { i += 1 }
                if i < n && chars[i].value == 93 { i += 1 }
                continue
            case 40: // '('
                flushRun()
                if i + 1 < n && chars[i + 1].value == 63 { return nil }
                depth += 1
                totalGroups += 1
                groupHasQuantifier.append(false)
            case 41: // ')'
                flushRun()
                guard depth > 0, let hadQuant = groupHasQuantifier.popLast() else { return nil }
                depth -= 1
                if hadQuant && isQuantifier(i + 1) { return nil }
                if (isQuantifier(i + 1) || (i + 1 < n && chars[i + 1].value == 63)), !groupHasQuantifier.isEmpty {
                    groupHasQuantifier[groupHasQuantifier.count - 1] = true
                }
            case 124: // '|'
                if depth == 0 { return nil }
                flushRun()
            case 42, 43, 63, 123: // '*', '+', '?', '{'
                if (v == 42 || v == 63 || (v == 123 && i + 1 < n && chars[i + 1].value == 48)) && !currentRun.isEmpty {
                    currentRun.removeLast()
                }
                if wasWildcard && (v == 42 || v == 43 || v == 123) { wildcardQuantifiers += 1 }
                flushRun()
                if !groupHasQuantifier.isEmpty { groupHasQuantifier[groupHasQuantifier.count - 1] = true }
                if v == 123 { while i < n && chars[i].value != 125 { i += 1 } }
            case 46: // '.'
                flushRun()
                prevWasWildcard = true
            case 94, 36: flushRun()
            default:
                if depth == 0 { currentRun.append(sc) }
            }
            i += 1
        }
        flushRun()
        guard !runs.isEmpty else { return nil }

        var literals: [SearchField.BytePattern] = [], combinedMask: UInt64 = 0, asciiOnlyMask: UInt64 = 0
        for run in runs.sorted(by: { $0.utf8.count > $1.utf8.count }).prefix(4) {
            let folded = SearchField.makeFolded(run)
            guard folded.encoding == .ascii || folded.encoding == .basicUTF8 else { continue }
            let pat = SearchField.BytePattern(folded.text)
            guard pat.bytes.count >= 2, pat.encoding != .generalUnicode else { continue }
            literals.append(pat)
            combinedMask |= pat.charMask
            if pat.encoding == .ascii { asciiOnlyMask |= pat.charMask }
        }
        guard !literals.isEmpty else { return nil }
        return Self(literals: literals, combinedMask: combinedMask, asciiOnlyMask: asciiOnlyMask,
                    caseInsensitive: expression.options.contains(.caseInsensitive),
                    linearSafe: totalGroups == 0 && wildcardQuantifiers <= 1)
    }

    func mayMatch(field: EntryPresentation.SearchField) -> Bool {
        let isBasic = field.encoding == .ascii || field.encoding == .basicUTF8
        if !isBasic && caseInsensitive { return true }
        let mask = (isBasic || field.encoding == .generalUnicodeSafeCJK) ? combinedMask : asciiOnlyMask
        guard (field.charMask & mask) == mask else { return false }
        return literals.allSatisfy {
            field.findByteOffset(of: $0, allowSafeCJK: true, allowGeneralASCII: true, checkSafeEdges: false) != .miss
        }
    }
}

enum RegexSearcher {
    private struct EntryOutcome { let order: Int, highlights: [NSRange], ocrSnippet: EntryPresentation.OCRSnippet? }
    private enum SingleResult { case matched(EntryOutcome), missed, timedOut }

    static func evaluate(_ entries: [Entry], body: Substring, cancelled: @escaping () -> Bool) -> HistorySearch.Result {
        let expression: NSRegularExpression
        switch QueryParser.regex(body) {
        case .empty: return .entries(entries, [:], [:])
        case .invalid: return .invalidRegex
        case .expression(let value): expression = value
        }
        let prefilter = RegexPrefilter.build(for: expression)
        let entryBudget = UInt64(Tuning.regexEntryTimeout * 1_000_000_000)
        let queryDeadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(Tuning.regexQueryTimeout * 1_000_000_000)

        func runSlice(_ range: Range<Int>, isStopped: @escaping () -> Bool, onTimeout: () -> Void) -> [EntryOutcome] {
            var local: [EntryOutcome] = []
            for pos in range {
                if isStopped() { break }
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= queryDeadline { onTimeout(); break }
                switch evaluateEntry(entries[pos], at: pos, expression: expression, prefilter: prefilter, now: now,
                                     queryDeadline: queryDeadline, entryBudget: entryBudget, cancelled: isStopped) {
                case .timedOut: onTimeout(); return local
                case .matched(let outcome): local.append(outcome)
                case .missed: break
                }
            }
            return local
        }

        let buckets: [[EntryOutcome]]
        if entries.count >= 64 {
            let workers = min(4, max(1, entries.count / 32)), chunkSize = (entries.count + workers - 1) / workers
            let timeoutLock = NSLock()
            var sharedTimedOut = false
            buckets = HistorySearch.parallelHits(workers: workers) { worker in
                let start = worker * chunkSize
                return runSlice(
                    start..<min(start + chunkSize, entries.count),
                    isStopped: { cancelled() || timeoutLock.withLock { sharedTimedOut } },
                    onTimeout: { timeoutLock.withLock { sharedTimedOut = true } }
                )
            }
            if timeoutLock.withLock({ sharedTimedOut }) { return .regexTimedOut }
        } else {
            var timedOut = false
            let single = runSlice(0..<entries.count, isStopped: cancelled, onTimeout: { timedOut = true })
            if timedOut { return .regexTimedOut }
            buckets = [single]
        }

        var matches: [Entry] = [], highlights: [String: [NSRange]] = [:], ocrSnippets: [String: EntryPresentation.OCRSnippet] = [:]
        matches.reserveCapacity(buckets.reduce(0) { $0 + $1.count })
        for outcome in buckets.joined() {
            let entry = entries[outcome.order]
            matches.append(entry)
            if !outcome.highlights.isEmpty { highlights[entry.id] = outcome.highlights }
            if let snippet = outcome.ocrSnippet { ocrSnippets[entry.id] = snippet }
        }
        return .entries(matches, highlights, ocrSnippets)
    }

    private static func evaluateEntry(_ entry: Entry, at order: Int, expression: NSRegularExpression, prefilter: RegexPrefilter?,
                                      now: UInt64, queryDeadline: UInt64, entryBudget: UInt64,
                                      cancelled: @escaping () -> Bool) -> SingleResult {
        let preparedFields = prefilter == nil ? nil : entry.searchSnapshot.fields
        // 记住首个候选字段，避免从头再次筛选路径。名称单独匹配，不向路径数组追加元素。
        var first = 0
        if let prefilter, let preparedFields {
            first = preparedFields.firstIndex(where: prefilter.mayMatch) ?? preparedFields.count
            if first == preparedFields.count && entry.nameIndex == nil { return .missed }
        }

        var found = false, timedOut = false, ranges: [NSRange] = [], ocrFirstMatch: NSRange?
        let deadline = min(queryDeadline, now &+ entryBudget)
        let fields = entry.content.searchFields(ocrText: entry.ocrText)
        let nameIndex = fields.count
        let hasOCR = if case .image = entry.content { fields.count > 1 } else { false }
        var spanInfo: (spans: [Int: [EntryPresentation.PreviewSpan]], lastField: Int)?

        autoreleasepool {
            for index in first...nameIndex {
                let field: String
                if index == nameIndex {
                    guard !found, let name = entry.nameIndex, prefilter?.mayMatch(field: name.field) != false else { break }
                    field = name.text
                } else {
                    if index != first, let prefilter, let preparedFields, !prefilter.mayMatch(field: preparedFields[index]) { continue }
                    field = fields[index]
                }
                let isOCRField = hasOCR && index == 1
                if found && !isOCRField {
                    let info = spanInfo ?? entry.previewSpanInfo
                    spanInfo = info
                    if index > info.lastField || ranges.count >= 256 { break }
                    if info.spans[index] == nil { continue }
                }
                let snippetOnly = isOCRField && found
                let fieldDeadline = snippetOnly ? min(deadline, DispatchTime.now().uptimeNanoseconds &+ 25_000_000) : deadline
                let utf16Len = index < nameIndex && preparedFields?[index].encoding == .ascii ? field.utf8.count : field.utf16.count
                let options: NSRegularExpression.MatchingOptions = (prefilter?.linearSafe == true && utf16Len <= 65_536) ? [] : .reportProgress
                var progressTicks = 0, cachedSpans: [EntryPresentation.PreviewSpan]?, cachedVisibleEnd = 0
                expression.enumerateMatches(in: field, options: options, range: NSRange(location: 0, length: utf16Len)) { match, _, stop in
                    if match == nil {
                        progressTicks &+= 1
                        if (progressTicks & 15) != 0 { return }
                    }
                    if cancelled() || DispatchTime.now().uptimeNanoseconds >= fieldDeadline {
                        if !snippetOnly && !cancelled() { timedOut = true }
                        stop.pointee = true
                        return
                    }
                    guard let match else { return }
                    found = true
                    // 名称不映射到正文预览，首次命中就可以结束。
                    if index == nameIndex { stop.pointee = true; return }
                    if isOCRField {
                        if match.range.length > 0 { ocrFirstMatch = match.range }
                        stop.pointee = true
                        return
                    }
                    if cachedSpans == nil {
                        let info = spanInfo ?? entry.previewSpanInfo
                        spanInfo = info
                        let resolved = info.spans[index] ?? []
                        cachedSpans = resolved
                        cachedVisibleEnd = resolved.last.map { NSMaxRange($0.source) } ?? 0
                    }
                    for span in cachedSpans! {
                        if let part = span.highlight(match.range) { ranges.append(part) }
                    }
                    if NSMaxRange(match.range) >= cachedVisibleEnd || ranges.count >= 256 { stop.pointee = true }
                }
                if !snippetOnly && DispatchTime.now().uptimeNanoseconds >= deadline && !cancelled() { timedOut = true }
                if timedOut || cancelled() { break }
            }
        }
        if timedOut { return .timedOut }
        guard found else { return .missed }
        let snippet = ocrFirstMatch.flatMap { match in
            entry.ocrText.flatMap {
                EntryPresentation.regexOCRSnippet(in: $0, expression: expression, firstMatch: match,
                                                  deadline: deadline, cancelled: cancelled)
            }
        }
        return .matched(EntryOutcome(order: order, highlights: FuzzyMatcher.merged(ranges), ocrSnippet: snippet))
    }
}
