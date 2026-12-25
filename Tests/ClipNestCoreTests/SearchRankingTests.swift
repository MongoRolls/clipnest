import Foundation
import XCTest
@testable import ClipNestCore

final class SearchRankingTests: XCTestCase {
    func testLargeFoldMatchesScalarPath() {
        typealias Field = EntryPresentation.SearchField
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.:"
        for length in [65535, 65536, 65537, 66559] {
            for prefix in ["A", alphabet, "中文 MixedCase，"] {
                let body = prefix + String(repeating: "x", count: length - prefix.utf8.count)
                for tail in ["", "Z9", "尾部", "Ａ", "İ", "e\u{301}", "📋"] {
                    let text = body + tail
                    let field = Field.makeFolded(text)
                    let reference = Field.makeFolded(text[...])
                    XCTAssertTrue(field.text.utf8.elementsEqual(reference.text.utf8))
                    XCTAssertEqual(field.encoding, reference.encoding)
                    XCTAssertEqual(field.charMask, reference.charMask)
                }
            }
        }
    }

    func testParallelLongTextKeepsTiesAndHighlights() {
        let body = String(repeating: "中文 MixedCase A从B到Z ", count: 12_000)
        let entries = (0..<12).map { textEntry("Alpha " + body + " Tail\($0)", id: "\($0)") }
        for _ in 0..<2 {
            guard case .entries(let hits, let ranges, _) = HistorySearch.evaluate(entries, query: "type:text alpha mixedcase") else {
                return XCTFail("搜索失败")
            }
            XCTAssertEqual(hits.map(\.id), entries.map(\.id))
            for hit in hits { XCTAssertEqual(ranges[hit.id]?.first, NSRange(location: 0, length: 5)) }
        }
        let large = textEntry(String(repeating: "中文 MixedCase A从B到Z ", count: 45_000) + " Tail")
        XCTAssertNil(large.searchSnapshot.fields)
        XCTAssertNoThrow(try assertWholeFieldScores(large, terms: ["mixedcase", "从b到z", "tail", "absent"]))
    }

    func testOCRRefreshUsesEffectiveTypeFilter() {
        XCTAssertFalse(HistorySearch.includesImages(in: "类型:图片 type:text word"))
        XCTAssertFalse(HistorySearch.includesImages(in: "类型:文件 /path"))
        XCTAssertTrue(HistorySearch.includesImages(in: #"tag:"type:text" word"#))
        XCTAssertTrue(HistorySearch.includesImages(in: "/type:text/"))
        XCTAssertTrue(HistorySearch.includesImages(in: "type:text type:image word"))
    }

    func testBudgetedSearchKeepsColdAndRepeatedMatches() {
        let entries = (0..<48).map { textEntry(String(repeating: "A", count: 768 * 1024) + " Needle-\($0)", id: "\($0)") }
        for _ in 0..<2 {
            guard case .entries(let hits, _, _) = HistorySearch.evaluate(entries, query: "needle-47") else { return XCTFail("查询失败") }
            XCTAssertEqual(hits.map(\.id), ["47"])
        }
        XCTAssertTrue(entries.contains { $0.searchSnapshot.fields == nil })
    }
    private func textEntry(_ text: String, id: String? = nil) -> Entry {
        Entry(id: id ?? HistoryStore.fingerprint(.text(text)), date: .distantPast, content: .text(text))
    }

    func testRankingSnapshot() {
        let entries = ["HistoryStore.swift", "StorageMetadataTests", "Store", "HistoryStore"].map { textEntry($0, id: $0) }
        guard case .entries(let sorted, let highlights, _) = HistorySearch.evaluate(entries, query: "type:text store") else {
            return XCTFail("预期返回普通搜索结果")
        }
        XCTAssertEqual(sorted.map(\.id), ["Store", "HistoryStore.swift", "HistoryStore", "StorageMetadataTests"])
        XCTAssertEqual(highlights["Store"], [NSRange(location: 0, length: 5)])
        XCTAssertEqual(highlights["HistoryStore.swift"], [NSRange(location: 7, length: 5)])
    }

    func testLargeFieldMatchesWholeFieldUnicodeScores() throws {
        let source = try CoreTestFiles.source("HistoryStore")
        let corpus = String(repeating: source, count: 1 + 1024 * 1024 / source.utf8.count)
        let line = "import Foundation "
        let first = String(String(repeating: line, count: 65536 / line.utf8.count + 1).prefix(65536))
        let terms = ["ΟΣ", "ΟΣΑ", "Café", "HEAD", "TAIL", "missing-suffix"].map { $0.lowercased() }
        for text in [
            first + "ΟΣ TAIL\nHEAD Cafe\u{301} ΟΣΑ\n" + corpus,
            "HEAD " + corpus.replacingOccurrences(of: "\n", with: " ") + " ΟΣ Cafe\u{301} ΟΣΑ TAIL"
        ] {
            let entry = textEntry(text)
            XCTAssertNil(entry.searchSnapshot.fields)
            try assertWholeFieldScores(entry, terms: terms)
            try assertWholeFieldScores(entry, terms: terms.reversed())
        }
    }

    func testPathScoresRestartAtEachField() throws {
        let first = CoreTestFiles.project.appendingPathComponent("macOS/Sources/Core/RecordCipher.swift").path
        let second = CoreTestFiles.project.appendingPathComponent("macOS/Sources/Core/KeyProvider.swift").path
        let paths = Array(repeating: first, count: 1 + 1024 * 1024 / first.utf8.count) + [second]
        let entry = Entry(id: HistoryStore.fingerprint(.files(paths)), date: .distantPast, content: .files(paths))
        XCTAssertNil(entry.searchSnapshot.fields)
        try assertWholeFieldScores(entry, terms: ["recordcipher", "keyprovider"])
    }

    func testFilePreviewKeepsOriginalIndicesAndSearchesHiddenPaths() {
        let paths = ["/📁/First-👨‍👩‍👧‍👦.txt"] + (0..<300).map { "/目录/文件\($0)-e\u{301}.txt" }
            + ["/HistoryPanelController/Hidden.swift", "/📁/Last-🌈.txt"]
        let entry = Entry(id: "files", date: .distantPast, content: .files(paths))
        let full = paths.map { ($0 as NSString).lastPathComponent }.joined(separator: L("、"))
        let expected = String(full.prefix(90)) + "…" + full.suffix(90)
        XCTAssertEqual(entry.preview, expected)
        XCTAssertEqual(entry.previewSpanInfo.lastField, paths.count - 1)
        for query in ["文件150", "/文件150/", "hpc"] {
            guard case let .entries(hits, highlights, _) = HistorySearch.evaluate([entry], query: query) else {
                return XCTFail(query)
            }
            XCTAssertEqual(hits.map(\.id), [entry.id], query)
            XCTAssertTrue(highlights.isEmpty, query)
        }
        guard case let .entries(_, highlights, _) = HistorySearch.evaluate([entry], query: "/First|Last/") else {
            return XCTFail("文件名正则未返回结果")
        }
        XCTAssertEqual(highlights[entry.id], ["First", "Last"].map { (expected as NSString).range(of: $0) })
    }

    func testLongQueriesKeepFullExactTermAndFuzzyLimit() {
        let prefix = String(repeating: "中", count: 64)
        XCTAssertNotNil(FuzzyMatcher.PreparedQuery(prefix))
        XCTAssertNil(FuzzyMatcher.PreparedQuery(prefix + "文"))
        let entries = [textEntry(prefix + "甲", id: "a"), textEntry(prefix + "乙", id: "b")]
        guard case let .entries(hits, ranges, _) = HistorySearch.evaluate(entries, query: prefix + "乙") else {
            return XCTFail("长词精确搜索未返回结果")
        }
        XCTAssertEqual(hits.map(\.id), ["b"])
        XCTAssertEqual(ranges["b"], [NSRange(location: 0, length: 65)])
    }

    func testFuzzyResumeKeepsUnicodeOffsetsAndPathBoundaries() throws {
        let prefix = "FirstTag 目录、\u{301}e\u{301} 🗂️ "
        let index = FuzzyMatcher.previewTokenIndex((prefix + "VisualStudioCode")[...])
        let query = try XCTUnwrap(FuzzyMatcher.PreparedQuery("vsc"))
        var scratch = FuzzyMatcher.Scratch()
        XCTAssertEqual(FuzzyMatcher.fuzzy(query, index: index, scratch: &scratch)?.ranges,
                       [0, 6, 12].map { NSRange(location: prefix.utf16.count + $0, length: 1) })
        let paths = (0..<24).map { "/FirstTag/目录\($0)/🗂️/e\u{301}/VisualStudioCode" }
        let files = FuzzyMatcher.tokenIndex(preview: "", content: .files(paths))
        XCTAssertEqual(files.metas.count, paths.count + 3)
        XCTAssertTrue(files.metas.allSatisfy { $0.previewOffset == -1 })
        XCTAssertNotNil(FuzzyMatcher.fuzzy(query, index: files, scratch: &scratch))
        let crossPath = try XCTUnwrap(FuzzyMatcher.PreparedQuery("gv"))
        XCTAssertNil(FuzzyMatcher.fuzzy(crossPath, index: files, scratch: &scratch))
    }

    func testLongFavoriteScoresNameAndBodyIndependently() {
        var entry = textEntry("Import " + String(repeating: "z", count: 1024 * 1024), id: "large")
        entry.favoriteName = "AccountHistory 项目记录"
        let body = textEntry("AccountHistory 项目记录 Import AH", id: "short")
        for query in ["项目记录 import", "import 项目记录", "account 项目记录", "ah import"] {
            guard case let .entries(hits, ranges, _) = HistorySearch.evaluate([body, entry], query: query) else {
                return XCTFail(query)
            }
            XCTAssertEqual(hits.map(\.id), query == "ah import" ? ["short", "large"] : ["large", "short"], query)
            XCTAssertEqual(ranges["large"], query.contains("import") ? [NSRange(location: 0, length: 6)] : nil, query)
        }
    }

    private func assertWholeFieldScores(_ entry: Entry, terms: [String]) throws {
        let originalFields = entry.content.searchFields(ocrText: entry.ocrText).map { $0.lowercased() }
        let expected: [Int?] = terms.map { term in
            for field in originalFields {
                guard let start = field.range(of: term)?.lowerBound else { continue }
                let previous = start == field.startIndex ? nil : field[field.index(before: start)]
                let boundary = previous.map { !$0.isLetter && !$0.isNumber } ?? true
                return max(0, 64 - start.utf16Offset(in: field) / 16) + (boundary ? 30 : 0)
            }
            return nil
        }
        XCTAssertEqual(SearchRanker.exactScores(for: terms, in: entry, cancelled: { false }), expected)
    }

    private final class LazyASCIIString: NSString {
        private var units: [unichar] = []
        static func make(_ text: String) -> String {
            let box = LazyASCIIString()
            box.units = Array(text.utf16)
            return box as String
        }
        override var length: Int { units.count }
        override func character(at index: Int) -> unichar { units[index] }
        override func copy(with zone: NSZone? = nil) -> Any { self }
    }

    func testBridgedNonContiguousNSStringFuzzyMatch() throws {
        let bridged = LazyASCIIString.make("com.apple.VisualStudioCode")
        XCTAssertNil(bridged.utf8.withContiguousStorageIfAvailable { _ in true })
        let index = FuzzyMatcher.previewTokenIndex(bridged[...])
        XCTAssertEqual(index.masks.count, 1)
        XCTAssertEqual(index.unionMask & FuzzyMatcher.nonASCIIBit, 0)
        XCTAssertEqual(index.bytes, Array(bridged.utf8))
        let query = try XCTUnwrap(FuzzyMatcher.PreparedQuery("vsc"))
        var scratch = FuzzyMatcher.Scratch()
        XCTAssertEqual(FuzzyMatcher.fuzzy(query, index: index, scratch: &scratch)?.ranges, [
            NSRange(location: 10, length: 1), NSRange(location: 16, length: 1), NSRange(location: 22, length: 1)
        ])
        guard case .entries(let matched, let highlights, _) = HistorySearch.evaluate([textEntry(bridged, id: "bridged")], query: "vsc") else {
            return XCTFail("桥接 NSString 应命中模糊搜索")
        }
        XCTAssertEqual(matched.map(\.id), ["bridged"])
        XCTAssertEqual(highlights["bridged"]?.count, 3)
    }

    func testHugeSingleLineChunkBoundaryAndCancellation() {
        let head = "STARTMARKER", cross = "CROSSBOUNDARYMARKER", middle = "MIDDLEMARKER", tail = "ENDMARKER"
        // 构造无换行、无空格的 1.5 MiB 单行文本，使 CROSSBOUNDARYMARKER 精确横跨 64 KiB 块边界（65536）。
        let singleLine = head
            + String(repeating: "a", count: 65_530 - head.utf8.count) + cross
            + String(repeating: "b", count: 780_000 - 65_530 - cross.utf8.count) + middle
            + String(repeating: "c", count: 1_572_864 - 780_000 - middle.utf8.count - tail.utf8.count) + tail
        XCTAssertGreaterThan(singleLine.utf8.count, 1_500_000)
        XCTAssertFalse(singleLine.contains("\n"))
        XCTAssertFalse(singleLine.contains(" "))

        let entry = textEntry(singleLine)
        XCTAssertNil(entry.searchSnapshot.fields)
        XCTAssertEqual(
            SearchRanker.exactScores(for: ["startmarker", "crossboundarymarker", "middlemarker", "endmarker", "missingmarker"],
                                     in: entry, cancelled: { false }),
            [94, 0, 0, 0, nil]
        )
        var cancelChecks = 0
        XCTAssertEqual(SearchRanker.exactScores(for: ["endmarker"], in: entry, cancelled: {
            cancelChecks += 1
            return cancelChecks >= 3
        }), [nil])
        XCTAssertEqual(cancelChecks, 3)
    }

    func testLazySearchIndexIsolationAndLargeLimit() throws {
        let original = Entry(id: "img-lazy", date: .distantPast, content: .image(width: 200, height: 100), ocrText: "AlphaToken")
        let alpha = try XCTUnwrap(FuzzyMatcher.PreparedQuery("alphatoken"))
        let beta = try XCTUnwrap(FuzzyMatcher.PreparedQuery("betatoken"))
        var scratch = FuzzyMatcher.Scratch()
        XCTAssertEqual(original.searchSnapshot.fields?.last?.text, "alphatoken")
        XCTAssertNotNil(FuzzyMatcher.fuzzy(alpha, index: original.fuzzyIndex, scratch: &scratch))

        let updated = original.withOCR("BetaToken")
        XCTAssertEqual(original.searchSnapshot.fields?.last?.text, "alphatoken")
        XCTAssertEqual(updated.searchSnapshot.fields?.last?.text, "betatoken")
        XCTAssertNil(FuzzyMatcher.fuzzy(beta, index: original.fuzzyIndex, scratch: &scratch))
        XCTAssertNotNil(FuzzyMatcher.fuzzy(beta, index: updated.fuzzyIndex, scratch: &scratch))
        XCTAssertNil(FuzzyMatcher.fuzzy(alpha, index: updated.fuzzyIndex, scratch: &scratch))

        XCTAssertFalse(textEntry("Hello ClipNest", id: "plain").needsRelocalize)
        XCTAssertTrue(textEntry("   \n\t", id: "blank").needsRelocalize)
        XCTAssertTrue(original.needsRelocalize)
        XCTAssertEqual(original.relocalized().searchSnapshot.fields?.last?.text, "alphatoken")
        XCTAssertEqual(original.searchSnapshot.fields?.last?.text, "alphatoken")

        let large = textEntry(String(repeating: "z", count: 1024 * 1024 + 16), id: "large")
        XCTAssertNil(large.searchSnapshot.fields)
    }

    func testFindBytesPathologicalAndEdgeCases() {
        func find(_ haystack: String, _ needle: String) -> Int? {
            let h = Array(haystack.utf8), n = Array(needle.utf8)
            let anchors = EntryPresentation.SearchField.rareAnchorPair(n)
            return h.withUnsafeBufferPointer { hb in
                n.withUnsafeBufferPointer { nb in
                    guard let hp = hb.baseAddress, let np = nb.baseAddress else { return n.isEmpty ? 0 : nil }
                    return EntryPresentation.SearchField.findBytes(
                        hp, hb.count, np, nb.count, anchorIndex: anchors.primary, altAnchorIndex: anchors.secondary
                    )
                }
            }
        }
        XCTAssertEqual(find("abcdef", "a"), 0)
        XCTAssertEqual(find("abcdef", "f"), 5)
        XCTAssertEqual(find("abcdef", "ef"), 4)
        XCTAssertNil(find("abc", "abcd"))
        XCTAssertEqual(find("中文剪贴板历史", "剪贴板"), "中文".utf8.count)
        // 触发备用锚点切换与 >16 次高密度碰撞回退 memmem 的退化模式。
        let repetitive = String(repeating: "a", count: 256) + "b"
        XCTAssertEqual(find(repetitive, "aaaaab"), 251)
        XCTAssertNil(find(repetitive, "aaaaac"))
        XCTAssertEqual(find(String(repeating: "x_y_", count: 200) + "x_y_z", "x_y_z"), 800)
    }

    func testRegexPrefilterAgreesWithICUEscapes() throws {
        let samples = ["Afoo", "42foo", ".foo", "中foo", "A]foo", "bfoo", "nomatch"]
        let entries = samples.map { textEntry($0, id: $0) }
        for pattern in [#"\u0041foo"#, #"\x41foo"#, #"\x{4E2D}foo"#, #"\p{Nd}+foo"#,
                        #"[[:digit:]]+foo"#, #"[[:digit:]]foo"#, #"[a-z&&[^aeiou]]foo"#,
                        #"\d+foo"#, #"\.foo"#, #"\QA]\Efoo"#] {
            let expression = try NSRegularExpression(pattern: pattern)
            let expected = samples.filter { expression.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
            XCTAssertFalse(expected.isEmpty, pattern)
            guard case .entries(let hits, _, _) = HistorySearch.evaluate(entries, query: "/" + pattern + "/") else {
                return XCTFail("正则查询失败 \(pattern)")
            }
            XCTAssertEqual(hits.map(\.id), expected, pattern)
        }
    }

    func testParallelRegexPreservesOrderAndFieldHighlights() {
        let entries = (0..<133).map { i -> Entry in
            switch i % 4 {
            case 0: return Entry(id: String(i), date: .distantPast, content: .files(["/one.txt", "/Clip.txt"]))
            case 1: return Entry(id: String(i), date: .distantPast, content: .image(width: 80, height: 60), ocrText: "Clip")
            case 2:
                var named = textEntry("无关正文", id: String(i))
                named.favoriteName = "Clip"
                return named
            default: return textEntry("clip", id: String(i))
            }
        }
        guard case let .entries(hits, highlights, snippets) = HistorySearch.evaluate(entries, query: "/Clip/") else {
            return XCTFail("正则查询未返回结果")
        }
        XCTAssertEqual(hits.map(\.id), entries.indices.filter { $0 % 4 != 3 }.map(String.init))
        for i in entries.indices {
            let entry = entries[i]
            let expected = (entry.preview as NSString).range(of: "Clip")
            XCTAssertEqual(highlights[entry.id], i % 4 == 0 ? [expected] : nil)
            XCTAssertEqual(snippets[entry.id]?.highlights, i % 4 == 1 ? [NSRange(location: 0, length: 4)] : nil)
        }
    }

    func testCatastrophicRegexStillTimesOut() {
        let entry = textEntry(String(repeating: "a", count: 40) + "!", id: "re")
        if case .regexTimedOut = HistorySearch.evaluate([entry], query: "/^(.+)+未命中的函数名$/s") { return }
        XCTFail("含嵌套量词的灾难性回溯正则不应被预过滤误跳过，必须触发超时保护")
    }

    func testGeneralUnicodeSafeCJKAndCompatIdeograph() {
        let entries = [
            textEntry("📋 ClipNest 剪贴板历史 Café", id: "emoji"),
            textEntry("\u{F900}测试", id: "compat") // 豈 -> 豈
        ]
        if case .entries(let hit1, _, _) = HistorySearch.evaluate(entries, query: "剪贴板") {
            XCTAssertEqual(hit1.map(\.id), ["emoji"])
        } else { XCTFail("含 emoji 文本应命中汉字精确搜索") }
        if case .entries(let hit2, _, _) = HistorySearch.evaluate(entries, query: "豈") {
            XCTAssertEqual(hit2.map(\.id), ["compat"])
        } else { XCTFail("CJK 兼容汉字应走通用 Unicode 规范等价匹配") }
    }

    func testAppMetadataCacheFastPath() {
        let cache = AppMetadataCache(applicationURL: { _ in nil })
        XCTAssertTrue(cache.matches("xcode", bundleID: "com.apple.dt.Xcode"))
        XCTAssertTrue(cache.matches("vsc", bundleID: "com.microsoft.VSCode"))
        XCTAssertFalse(cache.matches("safari", bundleID: "com.microsoft.VSCode"))
    }
}
