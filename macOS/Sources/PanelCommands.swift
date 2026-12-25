import AppKit

enum PanelRowID: Equatable { case entry(String), command(PanelCommand), transform(EntryTransform) }

enum PanelContent {
    case entries([Entry], highlights: [String: [NSRange]], ocrSnippets: [String: EntryPresentation.OCRSnippet] = [:])
    case commands([PanelCommand])
    case transforms([EntryTransform])
    case message(String)

    var entries: [Entry] { if case let .entries(e, _, _) = self { return e }; return [] }
    var commands: [PanelCommand]? { if case let .commands(c) = self { return c }; return nil }
    var transforms: [EntryTransform]? { if case .transforms(let actions) = self { return actions }; return nil }
    var isActionList: Bool { commands != nil || transforms != nil }
    var count: Int { transforms?.count ?? commands?.count ?? entries.count }
    var emptyMessage: String? { switch self { case .message(let t): t; case .commands, .transforms: L("没有匹配的命令。"); case .entries: nil } }
    func highlights(for id: String) -> [NSRange] { if case let .entries(_, m, _) = self { return m[id] ?? [] }; return [] }
    func ocrSnippet(for id: String) -> EntryPresentation.OCRSnippet? { if case let .entries(_, _, m) = self { return m[id] }; return nil }
    func id(at row: Int) -> PanelRowID? {
        guard (0..<count).contains(row) else { return nil }
        if let transforms { return .transform(transforms[row]) }
        return commands.map { .command($0[row]) } ?? .entry(entries[row].id)
    }
    func rowHeight(at row: Int) -> CGFloat {
        if entries.indices.contains(row), case .image = entries[row].content { return HistoryLayout.imageRowHeight }
        if entries.indices.contains(row), entries[row].favoriteName != nil { return 46 }
        return HistoryLayout.textRowHeight
    }
}

struct PanelCommandContext {
    var paused = false, directPaste = false, plainText = false, imageOCR = true
}

enum PanelCommand: String, CaseIterable {
    case pin, pause, clear, settings, favorites, history
    case system = "appearance system", dark = "appearance dark", light = "appearance light"
    case paste, plainText = "plain", imageOCR = "ocr", quit
    case privacy, restorePins = "pin unlock"

    private func meta(_ context: PanelCommandContext) -> (String, String) {
        switch self {
        case .pin: (L("固定剪贴板到屏幕"), "固定剪贴板到屏幕 贴图 置顶 float clipboard")
        case .pause: (context.paused ? L("恢复记录") : L("暂停记录"), "暂停记录 恢复记录 resume capture recording")
        case .clear: (L("清空历史…"), "清空历史 history")
        case .settings: (L("打开设置…"), "打开设置 preferences")
        case .favorites: (L("查看收藏"), "查看收藏 saved")
        case .history: (L("返回历史"), "返回历史 show")
        case .system: (L("面板外观 · 跟随系统"), "面板外观 跟随系统")
        case .dark: (L("面板外观 · 深色"), "面板外观 深色")
        case .light: (L("面板外观 · 浅色"), "面板外观 浅色")
        case .paste: (context.directPaste ? L("关闭直接粘贴") : L("开启直接粘贴"), "开启直接粘贴 关闭直接粘贴 enable disable direct")
        case .plainText: (context.plainText ? L("关闭默认纯文本") : L("开启默认纯文本"), "开启默认纯文本 关闭默认纯文本 复制纯文本 text format rich")
        case .imageOCR: (context.imageOCR ? L("关闭图片文字搜索") : L("开启图片文字搜索"), "开启图片文字搜索 关闭图片文字搜索 自动识别图片文字 图片搜索 image text search")
        case .privacy: (L("切换共享隐私模式"), "screen sharing")
        case .restorePins: (L("恢复贴图鼠标交互"), "取消穿透 click through")
        case .quit: (L("退出 ClipNest"), "退出 ClipNest exit")
        }
    }

    func title(in context: PanelCommandContext) -> String { meta(context).0 }
    static func matching(_ query: String, context: PanelCommandContext) -> [PanelCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines), terms = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return allCases }
        let norm = trimmed.lowercased()
        return allCases.enumerated().compactMap { i, cmd -> (PanelCommand, Int, Int)? in
            let (t, a) = cmd.meta(context), text = "\(cmd.rawValue) \(t) \(a)"
            let scores = terms.compactMap { FuzzyMatcher.score($0, in: text) }
            guard scores.count == terms.count else { return nil }
            return (cmd, scores.reduce(0, +) + (norm == cmd.rawValue ? 2000 : 0), i)
        }.sorted { $0.1 == $1.1 ? $0.2 < $1.2 : $0.1 > $1.1 }.map(\.0)
    }
}

final class PanelCommandCell: SelectableRowCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("panel-command")
    private let title = NSTextField.makeLabel(size: 14), alias = NSTextField.makeLabel(size: 11, monospaced: true)

    override init(frame: NSRect, reuseIdentifier: NSUserInterfaceItemIdentifier = PanelCommandCell.reuseIdentifier) {
        super.init(frame: frame, reuseIdentifier: reuseIdentifier)
        let t = title; t.compressLow(); add(t, alias); t.pinCenterY(to: self); alias.pinCenterY(to: self)
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: leadingAnchor, constant: HistoryLayout.rowInset),
            t.trailingAnchor.constraint(equalTo: alias.leadingAnchor, constant: -8),
            alias.trailingAnchor.constraint(equalTo: shortcut.leadingAnchor, constant: -8)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func refreshSelectionColors() {
        let s = pollSelectionState(), pal = SelectionPalette.self
        guard s.selectionChanged || s.appearanceChanged || s.paletteChanged else { return }
        title.textColor = s.selected ? pal.foreground(in: effectiveAppearance) : .labelColor
        let sec: NSColor = s.selected ? pal.secondaryForeground(in: effectiveAppearance) : .secondaryLabelColor
        alias.textColor = sec; shortcut.textColor = sec
    }

    func configure(command: PanelCommand, title: String, shortcut: String) {
        configure(title: title, alias: ">\(command.rawValue)", shortcut: shortcut)
    }

    func configure(title: String, alias a: String, shortcut: String) {
        let titleChanged = setIfChanged(&self.title.stringValue, title)
        let aliasChanged = setIfChanged(&alias.stringValue, a)
        setIfChanged(&self.shortcut.stringValue, shortcut); refreshSelectionColors()
        if titleChanged || aliasChanged { setA11yLabel(a.isEmpty ? title : "\(title) · \(a)") }
    }
}
