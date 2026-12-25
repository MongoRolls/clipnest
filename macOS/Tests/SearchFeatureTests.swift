import Foundation

@MainActor
enum SearchFeatureTests {
    static func search(_ directory: URL) throws {
        func entry(_ text: String, source: String? = nil) -> Entry {
            Entry(id: HistoryStore.fingerprint(.text(text)), date: Date(), content: .text(text), sourceAppBundleID: source)
        }
        func span(_ loc: Int, _ len: Int) -> NSRange { NSRange(location: loc, length: len) }
        let controller = TestProject.root.appendingPathComponent("macOS/Sources/HistoryPanelController.swift").deletingPathExtension().lastPathComponent
        let target = entry("📋 " + controller, source: "com.apple.finder"), chinese = entry("剪贴板历史")
        let exact = entry("hpc"), red = entry("#1E1E1E")
        let views = entry(try TestProject.source("HistoryViews")), app = entry(try TestProject.source("App"))
        let position = entry(try TestProject.source("PopupPosition"))
        let entries = [target, chinese, exact, red, views, app, position]
        func result(_ query: String, in list: [Entry]? = nil) throws -> ([String], [String: [NSRange]], [String: EntryPresentation.OCRSnippet]) {
            guard case let .entries(matches, ranges, snippets) = HistorySearch.evaluate(list ?? entries, query: query) else {
                throw AppError("预期查询返回记录：\(query)")
            }
            return (matches.map(\.id), ranges, snippets)
        }

        let fuzzy = try result("hpc", in: [target, exact])
        try Tests.expect(fuzzy.0 == [exact.id, target.id] && fuzzy.1[target.id] == [span(3, 1), span(10, 1), span(15, 1)],
                         "精确结果优先且驼峰高亮使用 UTF-16 位置")
        let clipboardAccess = entry(String(describing: ClipboardAccess.self))
        let capturePolicyTests = entry(String(describing: CapturePolicyTests.self))
        try Tests.expect(try result("ca", in: [clipboardAccess]).1[clipboardAccess.id] == [span(0, 1), span(9, 1)],
                         "CA 优先匹配 ClipboardAccess 的 C 和大写 A")
        try Tests.expect(try result("cpt", in: [capturePolicyTests]).1[capturePolicyTests.id] == [span(0, 1), span(7, 1), span(13, 1)],
                         "CPT 匹配 CapturePolicyTests 中三个单词的首字母")
        try Tests.expect(try result("剪历", in: [chinese]).1[chinese.id] == [span(0, 1), span(3, 1)], "中文短词高亮")
        try Tests.expect(try result("popupPosition", in: [app, views, position]).0 == [position.id, app.id], "长源码中的精确命中优先且模糊匹配不跨行")
        try Tests.expect(try result("cornerRadius NSGlassEffectView", in: [app, views]).0 == [views.id], "多词检索完整正文")
        try Tests.expect(try result("type:text @访达 hpc").0 == [target.id] && result("@com.apple.Finder").0 == [target.id],
                         "组合筛选同时匹配来源中文名和 Bundle ID")
        try Tests.expect(try result("#1e1e1e").0 == [red.id] && result("\\#1e1e1e").0 == [red.id], "井号按正文字符检索")
        try Tests.expect(try result("类型:文本").0 == entries.map(\.id), "仅筛选时维持原顺序")
        let icon = try Tests.icon(), pictureID = HistoryStore.fingerprint(icon)
        guard case let .image(_, width, _) = icon else { throw AppError("预期图标为图片。") }
        let picture = Entry(id: pictureID, date: Date(), content: icon.content, sourceAppBundleID: "com.apple.finder",
                            ocrText: "\(controller) 图片 Image \(width)\nERROR-2026")
        let ocrQueries = ["PanelController", "hpc", "/^ERROR-\\d+/m", "type:image @访达 hpc"]
        for query in ocrQueries + ["图片", "image", "\(width)", "img"] {
            let (ids, highlights, snippets) = try result(query, in: [picture])
            try Tests.expect(ids == [pictureID] && highlights.isEmpty, "图中检索命中且没有不可见的文字高亮：\(query)")
            if ocrQueries.contains(query) {
                try Tests.expect(snippets[pictureID]?.highlights.isEmpty == false, "图中 OCR 命中应由搜索结果附带高亮摘要：\(query)")
            }
        }
        try Tests.expect(try result("type:text hpc", in: [picture]).0.isEmpty, "文本筛选排除含 OCR 文字的图片")
        let repeated = entry("Clip clip CLIP"), allRanges = [span(0, 4), span(5, 4), span(10, 4)]
        try Tests.expect(try result("clip", in: [repeated]).1[repeated.id] == allRanges &&
                         result("/clip/i", in: [repeated]).1[repeated.id] == allRanges, "精确与正则均高亮全部命中")
        try Tests.expect(try result("/PanelC", in: [target]).0 == [target.id] &&
                         result("/^enum.*CaseIterable/ms", in: [position]).0 == [position.id], "未闭合正则与多行修饰符")
        let multiline = entry("import AppKit\nfunc openPanel() {}")
        try Tests.expect(try result("/^func/m", in: [multiline]).1[multiline.id] == [span(14, 4)], "原文第二行的行首匹配映射到单行预览")
        try Tests.expect(try result("/.+/s", in: [position]).1[position.id] == [span(0, 90), span(91, 90)], "整篇正文的匹配只高亮首尾真实字符")
        let path = TestProject.root.appendingPathComponent("macOS/Sources/Core/Models.swift").path
        let file = Entry(id: HistoryStore.fingerprint(.files([path])), date: Date(), content: .files([path]))
        try Tests.expect(try result("/Core\\/Models/", in: [file]).1[file.id] == [span(0, 6)], "目录与文件名的跨段匹配只高亮可见文件名")
        // 用冻结源码跑真实 ICU 匹配，分别验证用户换词及超时均能终止一次长时间扫描。
        let expensiveQuery = "/^(.+)+未命中的函数名$/s", started = ProcessInfo.processInfo.systemUptime
        if case .regexTimedOut = HistorySearch.evaluate([app], query: expensiveQuery) {} else { throw AppError("超时正则未终止") }
        try Tests.expect(ProcessInfo.processInfo.systemUptime - started < 4, "单条记录的正则时间预算")
        let cancelAt = ProcessInfo.processInfo.systemUptime + 0.02
        if case .entries = HistorySearch.evaluate([app], query: expensiveQuery, cancelled: { ProcessInfo.processInfo.systemUptime >= cancelAt }) {}
        else { throw AppError("已取消的正则仍占用搜索队列") }
        try Tests.expect(try result("popupPosition", in: [app]).0 == [app.id], "终止正则后继续搜索")
        if case .invalidRegex = HistorySearch.evaluate(entries, query: "/[") {} else { throw AppError("无效正则未提示") }
        if case .invalidRegex = HistorySearch.evaluate(entries, query: "/clip/z") {} else { throw AppError("无效正则修饰符未提示") }
        if case .commands("pause") = HistorySearch.evaluate(entries, query: ">pause") {} else { throw AppError("未切换命令查询") }
    }
}
