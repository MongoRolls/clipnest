import AppKit

private final class SidebarItemButton: SettingsHoverButton {
    private static let regularFont = NSFont.systemFont(ofSize: 13, weight: .regular), selectedFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    let pane: SettingsPane, searchText: String
    private let label: NSTextField
    private let dot = SettingsLayerView { v, l in l.cornerRadius = 3.25; l.backgroundColor = v.cgColor(.systemOrange) }
    var showsDot = false { didSet { setIfChanged(&dot.isHidden, !showsDot) } }
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            label.font = isSelected ? Self.selectedFont : Self.regularFont; needsDisplay = true
        }
    }

    init(pane: SettingsPane, onSelect: @escaping (SettingsPane) -> Void) {
        self.pane = pane; searchText = (pane.title + " " + pane.searchKeywords).lowercased()
        label = NSTextField.makeLabel(pane.title, size: 13)
        super.init(active: .activeAlways, onHover: { $0.needsDisplay = true }, onClick: { onSelect(pane) })
        setButtonType(.momentaryChange); setAccessibilityLabel(pane.title)
        let icon = NSImageView.symbol(pane.symbol, pointSize: 14, tint: .controlAccentColor)
        dot.isHidden = true; fixSize(height: 32); icon.fixSize(width: 20, height: 20); dot.fixSize(width: 6.5, height: 6.5)
        label.setPriority(compress: .defaultLow)
        let row = NSStackView.make(.horizontal, spacing: 8, insets: .init(h: 10), views: [icon, label, NSStackView.spacer(), dot])
        row.setCustomSpacing(6, after: label); embed(row)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected || hovered else { return }
        (isSelected ? tintAlpha(0.12, 0.075) : tintAlpha(0.055, 0.038)).setFill()
        NSBezierPath(round: bounds, 8).fill()
    }
}

@MainActor
final class SettingsSidebarController: NSViewController, NSSearchFieldDelegate {
    private let search = NSSearchField(), empty = NSTextField.makeLabel(L("没有匹配的设置"), size: 12, color: .secondaryLabelColor, alignment: .center)
    private var sections: [(header: NSView, buttons: [SidebarItemButton])] = [], selected: SettingsPane
    private var buttons: [SidebarItemButton] { sections.flatMap(\.buttons) }
    var onSelect: ((SettingsPane, Bool) -> Void)?

    init(selected: SettingsPane) { self.selected = selected; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 214, height: 560)), drag = DragAreaView(); drag.fixSize(height: 44)
        (search.placeholderString, search.sendsSearchStringImmediately, search.delegate) = (L("搜索"), true, self)
        search.setAccessibilityLabel(L("搜索设置"))

        let (scroll, doc) = SettingsPage.makeVerticalScroll()
        scroll.setPriority(.vertical, hug: .defaultLow, compress: .defaultLow)
        let list = NSStackView.make(.vertical, spacing: 2)
        doc.embed(list, insets: .init(top: 2, left: 10, bottom: 12, right: 10))

        for (i, section) in SettingsPane.sidebarSections.enumerated() {
            let header = NSTextField.makeLabel(section.title, size: 11, weight: .semibold, color: .secondaryLabelColor)
                .wrapped(insets: .init(top: i == 0 ? 4 : 14, left: 8, bottom: 4, right: 0))
            list.addFullWidth(header)
            let group = section.panes.map { pane -> SidebarItemButton in
                let b = SidebarItemButton(pane: pane) { [weak self] in self?.onSelect?($0, true) }
                b.isSelected = pane == selected; list.addFullWidth(b); return b
            }
            sections.append((header, group))
        }

        let searchBox = search.wrapped(insets: .init(top: 0, left: 12, bottom: 10, right: 12))
        searchBox.setPriority(.vertical, hug: .required)
        NSStackView.fillColumn(in: root, [drag, searchBox, scroll])
        empty.isHidden = true; root.add(empty); empty.pinX(to: root, inset: 16)
        empty.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 24).isActive = true
        view = root
    }

    func setSelected(_ pane: SettingsPane) { selected = pane; buttons.forEach { $0.isSelected = $0.pane == pane } }
    func setAttentionDot(for pane: SettingsPane, visible: Bool) { buttons.first { $0.pane == pane }?.showsDot = visible }
    /// 历史导航切回被当前搜索词隐藏的分页时，清空过滤以保持侧栏状态一致。
    func ensureVisible(_ pane: SettingsPane) {
        guard buttons.first(where: { $0.pane == pane })?.isHidden == true else { return }
        search.stringValue = ""; applyFilter(autoSelect: false)
    }
    func controlTextDidChange(_ obj: Notification) { applyFilter(autoSelect: true) }

    private func applyFilter(autoSelect: Bool) {
        let terms = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var first: SettingsPane?, selectedVisible = false
        for section in sections {
            var hasVisible = false
            for b in section.buttons {
                let matched = terms.isEmpty || terms.allSatisfy(b.searchText.contains)
                setIfChanged(&b.isHidden, !matched)
                if matched { hasVisible = true; first = first ?? b.pane; selectedVisible = selectedVisible || b.pane == selected }
            }
            setIfChanged(&section.header.isHidden, !hasVisible)
        }
        setIfChanged(&empty.isHidden, first != nil)
        if autoSelect, !selectedVisible, let first { onSelect?(first, false) }
    }
}
