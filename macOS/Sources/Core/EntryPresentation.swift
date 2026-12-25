import Foundation

/// 线程安全惰性索引盒：推迟构建模糊词元、折叠搜索字段与正则预览映射；
/// 值拷贝共享只读盒，修改 OCR 或切换语言时替换为新盒维持值语义。
private final class EntrySearchIndexBox: @unchecked Sendable {
    private static let budgetLock = NSLock()
    private static var availableBytes = 32 * 1024 * 1024
    private var reservedBytes = 0
    deinit {
        if reservedBytes > 0 { Self.budgetLock.withLock { Self.availableBytes += reservedBytes } }
    }
    private let lock = NSLock()
    private var _fuzzyIndex: FuzzyMatcher.TokenIndex?
    private var _searchSnapshot: EntryPresentation.SearchSnapshot?
    private var _previewField: EntryPresentation.SearchField?
    private var _previewSpans: (spans: [Int: [EntryPresentation.PreviewSpan]], lastField: Int)?

    @inline(__always)
    private func cached<T>(_ slot: ReferenceWritableKeyPath<EntrySearchIndexBox, T?>, build: () -> T) -> T {
        if let existing = lock.withLock({ self[keyPath: slot] }) { return existing }
        let built = build()
        return lock.withLock {
            if let existing = self[keyPath: slot] { return existing }
            self[keyPath: slot] = built
            return built
        }
    }

    func fuzzyIndex(preview: String, content: Content, ocrText: String?) -> FuzzyMatcher.TokenIndex {
        cached(\._fuzzyIndex) { FuzzyMatcher.tokenIndex(preview: preview, content: content, ocrText: ocrText) }
    }

    func previewField(preview: EntryPresentation.Preview) -> EntryPresentation.SearchField {
        cached(\._previewField) { EntryPresentation.SearchField.makeFolded(preview.text) }
    }

    func previewSpans(content: Content) -> (spans: [Int: [EntryPresentation.PreviewSpan]], lastField: Int) {
        cached(\._previewSpans) { EntryPresentation.computePreviewSpans(content) }
    }

    func searchSnapshot(preview: EntryPresentation.Preview, content: Content, ocrText: String?) -> EntryPresentation.SearchSnapshot {
        if let existing = lock.withLock({ _searchSnapshot }) { return existing }
        let rawFields = content.searchFields(ocrText: ocrText)
        let fields = rawFields.reduce(0, { $0 + $1.utf8.count }) <= EntryPresentation.cacheLimit
            ? rawFields.map(EntryPresentation.SearchField.makeFolded(_:)) : nil
        var combinedMask: UInt64 = ~UInt64(0)
        var builtPreviewField: EntryPresentation.SearchField?
        if let fields {
            combinedMask = fields.reduce(UInt64(0)) { $0 | $1.charMask }
            switch content {
            case .text(let text) where !preview.isWhitespaceText:
                if preview.text == text { builtPreviewField = fields.first }
            case .image, .text:
                let pf = EntryPresentation.SearchField.makeFolded(preview.text)
                combinedMask |= pf.charMask
                builtPreviewField = pf
            case .files:
                break
            }
        }
        let built = EntryPresentation.SearchSnapshot(fields: fields, combinedMask: combinedMask)
        return lock.withLock {
            if let existing = _searchSnapshot { return existing }
            var stored = built
            if let fields {
                // 预算是软上限：单条不超过 64 KiB 的快照不记账，历史保留条数上限 500 时
                // 最多额外占用 500 × 64 KiB。改为全部记账会让大量条目退回分块扫描，
                // 500 条大小混合的长文本检索慢约 41%，只省约 10 MiB，故保留现状。
                let bytes = fields.reduce(0) { $0 + $1.text.utf8.count }
                if bytes > 64 * 1024 {
                    Self.budgetLock.withLock {
                        if bytes <= Self.availableBytes {
                            Self.availableBytes -= bytes
                            reservedBytes = bytes
                        } else {
                            // 掩码仍可拦截未命中查询，正文匹配复用分块扫描。
                            stored = EntryPresentation.SearchSnapshot(fields: nil, combinedMask: combinedMask)
                        }
                    }
                }
            }
            _searchSnapshot = stored
            if _previewField == nil, let builtPreviewField { _previewField = builtPreviewField }
            return built
        }
    }
}

package struct EntryPresentation {
    /// 名称属于收藏，不能放进历史与收藏共享的正文缓存。改名时替换整个对象，旧搜索仍可持有原名称。
    final class FavoriteNameIndex: Sendable {
        let text: String
        let field: SearchField
        private let index = EntrySearchIndexBox()

        init(_ text: String) {
            self.text = text
            field = SearchField.makeFolded(text)
        }

        var fuzzyIndex: FuzzyMatcher.TokenIndex {
            index.fuzzyIndex(preview: text, content: .text(text), ocrText: nil)
        }
    }

    package struct OCRSnippet: Equatable {
        package let text: String
        package let highlights: [NSRange]
    }

    struct SearchSnapshot { let fields: [SearchField]?, combinedMask: UInt64 }
    struct Preview { let text: String, isWhitespaceText: Bool }

    struct PreviewSpan {
        let source: NSRange, destination: Int

        func highlight(_ match: NSRange) -> NSRange? {
            let part = NSIntersectionRange(source, match)
            guard part.length > 0 else { return nil }
            return NSRange(location: destination + part.location - source.location, length: part.length)
        }
    }

    // 保留大文本原文，按需折叠大小写。精确和正则仍可检索任意位置。
    fileprivate static let cacheLimit = 1024 * 1024
    private static let whitespaceScalars = CharacterSet.whitespacesAndNewlines
    private static let previewEdge = 90
    let preview: Preview
    let color: ClipboardColor?
    private var searchIndex = EntrySearchIndexBox()

    init(content: Content) {
        preview = Self.render(content)
        color = ClipboardColor.parse(content)
    }

    // 旧快照仍可在后台搜索，更新 OCR 时只替换当前副本的索引。
    mutating func resetSearchIndex() { searchIndex = EntrySearchIndexBox() }

    func fuzzyIndex(content: Content, ocrText: String?) -> FuzzyMatcher.TokenIndex {
        searchIndex.fuzzyIndex(preview: preview.text, content: content, ocrText: ocrText)
    }
    func searchSnapshot(content: Content, ocrText: String?) -> SearchSnapshot {
        searchIndex.searchSnapshot(preview: preview, content: content, ocrText: ocrText)
    }
    var previewField: SearchField { searchIndex.previewField(preview: preview) }
    func previewSpans(content: Content) -> (spans: [Int: [PreviewSpan]], lastField: Int) {
        preview.isWhitespaceText ? ([:], -1) : searchIndex.previewSpans(content: content)
    }

    static func label(for content: Content) -> String {
        switch content { case .text: return L("文本"); case .image: return L("图片"); case .files: return L("文件") }
    }

    @inline(__always)
    static func isWhitespaceScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return v < 128 ? (v == 0x20 || (v >= 0x09 && v <= 0x0D)) : whitespaceScalars.contains(scalar)
    }

    private static func replaceLineBreaksAndTabs(_ text: String) -> String {
        guard text.utf8.contains(where: { $0 == 13 || $0 == 10 || $0 == 9 }) else { return text }
        return String(unsafeUninitializedCapacity: text.utf8.count) { dest in
            var i = 0
            for b in text.utf8 {
                dest[i] = (b == 13 || b == 10 || b == 9) ? 32 : b
                i += 1
            }
            return i
        }
    }

    private typealias FileName = (field: Int, name: String)

    // 只取足够覆盖首尾的文件名。两端各多留一个字符，避免在省略处改变组合字符的边界。
    private static func filePreview(_ paths: [String], separator: String) -> (text: String, names: [FileName]) {
        var remaining = paths.indices, head = "", tail = ""
        var first: [FileName] = [], last: [FileName] = []
        while head.count <= previewEdge, let i = remaining.popFirst() {
            let name = (paths[i] as NSString).lastPathComponent
            if i > 0 { head += separator }
            head += name
            first.append((i, name))
        }
        while tail.count <= previewEdge, let i = remaining.popLast() {
            let name = (paths[i] as NSString).lastPathComponent
            tail = separator + name + tail
            last.append((i, name))
        }
        return (head + tail, first + last.reversed())
    }

    private static func needsTruncation(_ text: String) -> Bool {
        text.index(text.startIndex, offsetBy: 2 * previewEdge + 1, limitedBy: text.endIndex) != nil
    }

    static func render(_ content: Content) -> Preview {
        let value: String
        switch content {
        case let .text(text) where text.unicodeScalars.allSatisfy(isWhitespaceScalar):
            return Preview(text: L("空白文本 · %ld 个字符", text.count), isWhitespaceText: true)
        case let .files(files):
            value = filePreview(files, separator: L("、")).text
        case let .image(width, height):
            return Preview(text: L("图片 · %ld × %ld 像素", width, height), isWhitespaceText: false)
        case let .text(text):
            value = text
        }
        let shortened = needsTruncation(value) ? String(value.prefix(previewEdge)) + "…" + value.suffix(previewEdge) : value
        return Preview(text: replaceLineBreaksAndTabs(shortened), isWhitespaceText: false)
    }

    // 文件每条路径单独检索。仅在正则搜索时按需计算可对应到可见预览的原始 UTF-16 区间。
    fileprivate static func computePreviewSpans(_ content: Content) -> (spans: [Int: [PreviewSpan]], lastField: Int) {
        let value: String
        var names: [FileName] = [], separator = ""
        switch content {
        case .image: return ([:], -1)
        case let .files(files):
            separator = L("、")
            (value, names) = filePreview(files, separator: separator)
        case let .text(text): value = text
        }
        let totalUTF16 = value.utf16.count
        let visible: [PreviewSpan]
        if needsTruncation(value) {
            let headUTF16 = value.prefix(previewEdge).utf16.count, tailUTF16 = value.suffix(previewEdge).utf16.count
            visible = [PreviewSpan(source: NSRange(location: 0, length: headUTF16), destination: 0),
                       PreviewSpan(source: NSRange(location: totalUTF16 - tailUTF16, length: tailUTF16), destination: headUTF16 + 1)]
        } else {
            visible = [PreviewSpan(source: NSRange(location: 0, length: totalUTF16), destination: 0)]
        }
        guard case let .files(paths) = content else { return ([0: visible], 0) }
        var spans: [Int: [PreviewSpan]] = [:], lastField = -1, offset = 0
        let sepLen = separator.utf16.count
        for (field, name) in names {
            let joined = NSRange(location: offset, length: name.utf16.count)
            for window in visible {
                let part = NSIntersectionRange(joined, window.source)
                guard part.length > 0 else { continue }
                let filename = (paths[field] as NSString).range(of: name, options: .backwards)
                guard filename.location != NSNotFound else { continue }
                spans[field, default: []].append(PreviewSpan(
                    source: NSRange(location: filename.location + part.location - offset, length: part.length),
                    destination: window.destination + part.location - window.source.location
                ))
                lastField = field
            }
            offset += joined.length + sepLen
        }
        return (spans, lastField)
    }

    static func detail(for content: Content) -> String {
        if case .image = content { return render(content).text }
        let value = content.searchText
        let end = value.index(value.startIndex, offsetBy: 12_000, limitedBy: value.endIndex) ?? value.endIndex
        return String(value[..<end]) + (end != value.endIndex ? "\n\n" + L("预览已截断，复制保留完整内容。") : "")
    }

    /// 为命中 OCR 文字的图片提取居中摘要与高亮区间，优先复用已折叠字段的 NEON memchr 快路径。
    static func ocrSnippet(in ocrText: String, foldedOCR: SearchField?, terms: [OCRQueryTerm],
                           allowFuzzyFallback: Bool, scratch: inout FuzzyMatcher.Scratch) -> OCRSnippet? {
        guard !terms.isEmpty, !ocrText.isEmpty else { return nil }
        var anchor = terms.compactMap { firstExactRangeInOCR($0, rawOCR: ocrText, foldedOCR: foldedOCR) }
            .min { $0.location < $1.location }
        if anchor == nil && allowFuzzyFallback {
            let index = FuzzyMatcher.previewTokenIndex(ocrText.prefix(4096))
            anchor = terms.compactMap { term in
                term.fuzzyQuery.flatMap { FuzzyMatcher.fuzzy($0, index: index, scratch: &scratch)?.ranges.first }
            }.min { $0.location < $1.location }
        }
        guard let anchor else { return nil }
        let window = flattenOCR(snippetWindow(in: ocrText, around: anchor))
        guard !window.isEmpty else { return nil }
        let foldedWindow = SearchField.makeFolded(window)
        var highlights: [NSRange] = [], windowIndex: FuzzyMatcher.TokenIndex?
        for term in terms {
            let exact = exactPreviewRanges(term, rawPreview: window, foldedPreview: foldedWindow)
            if !exact.isEmpty {
                highlights += exact
            } else if let prepared = term.fuzzyQuery {
                let index = windowIndex ?? FuzzyMatcher.previewTokenIndex(window[...])
                windowIndex = index
                if let fuzzy = FuzzyMatcher.fuzzy(prepared, index: index, scratch: &scratch) { highlights += fuzzy.ranges }
            }
        }
        return OCRSnippet(text: window, highlights: FuzzyMatcher.merged(highlights))
    }

    private static func firstExactRangeInOCR(_ term: OCRQueryTerm, rawOCR: String, foldedOCR: SearchField?) -> NSRange? {
        guard !term.pattern.bytes.isEmpty else { return nil }
        if let folded = foldedOCR {
            switch folded.findByteOffset(of: term.pattern, allowSafeCJK: true, allowGeneralASCII: false) {
            case .miss: return nil
            case .found(let byteOffset):
                if folded.encoding == .ascii { return NSRange(location: byteOffset, length: term.utf16Length) }
                if let loc = folded.text.utf8.withContiguousStorageIfAvailable({ SearchField.utf16Count($0, to: byteOffset, isASCII: false) }) {
                    return NSRange(location: loc, length: term.utf16Length)
                }
            case .fallback: break
            }
        }
        return FuzzyMatcher.firstExactRange(term.text, in: rawOCR)
    }

    /// 复用正则搜索阶段已定位的首个 OCR 命中区间，仅在摘要窗口内提取高亮，避免重复扫描整段 OCR。
    static func regexOCRSnippet(in ocrText: String, expression: NSRegularExpression, firstMatch: NSRange,
                                deadline: UInt64, cancelled: () -> Bool) -> OCRSnippet? {
        guard firstMatch.length > 0, let swiftRange = Range(firstMatch, in: ocrText) else { return nil }
        let collapsed = flattenOCR(snippetWindow(in: ocrText, around: firstMatch))
        guard !collapsed.isEmpty else { return nil }
        var ranges: [NSRange] = []
        expression.enumerateMatches(in: collapsed, options: .reportProgress,
                                    range: NSRange(location: 0, length: collapsed.utf16.count)) { match, _, stop in
            if cancelled() || DispatchTime.now().uptimeNanoseconds >= deadline { stop.pointee = true; return }
            if let match, match.range.length > 0 { ranges.append(match.range) }
            if ranges.count >= 32 { stop.pointee = true }
        }
        if ranges.isEmpty {
            let literal = flattenOCR(String(ocrText[swiftRange]))
            if !literal.isEmpty { ranges = FuzzyMatcher.exactRanges(literal, in: collapsed) }
        }
        return OCRSnippet(text: collapsed, highlights: FuzzyMatcher.merged(ranges))
    }

    private static func flattenOCR(_ text: String) -> String {
        text.unicodeScalars.split(whereSeparator: isWhitespaceScalar).map { String($0) }.joined(separator: " ")
    }

    private static func snippetWindow(in text: String, around match: NSRange, maxLength: Int = 110) -> String {
        let utf16 = text.utf16, total = utf16.count
        guard total > maxLength else { return text }
        var startOffset = min(max(0, match.location - min(28, maxLength / 3)), max(0, total - maxLength))
        var startU16 = utf16.index(utf16.startIndex, offsetBy: startOffset)
        while startU16 > utf16.startIndex && startU16.samePosition(in: text) == nil {
            utf16.formIndex(before: &startU16)
            startOffset -= 1
        }
        let startIdx = startU16.samePosition(in: text) ?? text.startIndex
        var endU16 = utf16.index(startU16, offsetBy: min(maxLength, total - startOffset))
        while endU16 < utf16.endIndex && endU16.samePosition(in: text) == nil { utf16.formIndex(after: &endU16) }
        let endIdx = endU16.samePosition(in: text) ?? text.endIndex
        return (startIdx > text.startIndex ? "…" : "")
            + String(text[startIdx..<endIdx]).trimmingCharacters(in: .whitespaces)
            + (endIdx < text.endIndex ? "…" : "")
    }
}
