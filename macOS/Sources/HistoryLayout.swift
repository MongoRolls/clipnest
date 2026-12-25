import AppKit
import QuartzCore

@discardableResult
func setIfChanged<T: Equatable>(_ target: inout T, _ value: T) -> Bool {
    guard target != value else { return false }
    target = value; return true
}

enum HistoryLayout {
    static let width: CGFloat = 460, height: CGFloat = 620, minimumHeight: CGFloat = 160, controlsHeight: CGFloat = 96
    static let textRowHeight: CGFloat = 28, imageRowHeight: CGFloat = 54, imageHeight: CGFloat = 42
    static let rowInset: CGFloat = 10, rowTrailingInset: CGFloat = 14, shortcutWidth: CGFloat = 30
    static let cornerRadius: CGFloat = 16, screenMargin: CGFloat = 8, cursorGap: CGFloat = 12
    static let maxScrollerKnobLength: CGFloat = 50, maxScrollerKnobRatio: CGFloat = 0.5
}

final class DragAreaView: NSView { override var mouseDownCanMoveWindow: Bool { true } }
class PassthroughView: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }

class SelectableRowCell: NSTableCellView {
    static let shortcutFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    let shortcut = NSTextField(labelWithString: "")
    private var lastSelected: Bool?, lastDark: Bool?, lastRevision: UInt64?

    init(frame: NSRect, reuseIdentifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: frame)
        identifier = reuseIdentifier; shortcut.font = Self.shortcutFont; shortcut.alignment = .right
        add(shortcut)
        NSLayoutConstraint.activate([
            shortcut.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -HistoryLayout.rowTrailingInset),
            shortcut.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcut.widthAnchor.constraint(equalToConstant: HistoryLayout.shortcutWidth)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { refreshSelectionColors() } } }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); if lastDark != usesDarkAppearance { refreshSelectionColors() } }
    func pollSelectionState() -> (selected: Bool, dark: Bool, selectionChanged: Bool, appearanceChanged: Bool, paletteChanged: Bool) {
        let s = backgroundStyle == .emphasized, d = usesDarkAppearance, r = SelectionPalette.revision
        let out = (s, d, lastSelected != s, lastDark != d, lastRevision != r)
        (lastSelected, lastDark, lastRevision) = (s, d, r); return out
    }
    func refreshSelectionColors() {}
}

extension CATransaction {
    static func withoutActions(flush: Bool = false, _ body: () -> Void) {
        begin(); setDisableActions(true); body(); commit(); if flush { self.flush() }
    }
}

extension NSView {
    var usesDarkAppearance: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    var pixelWidth: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 1) }

    func cgColor(_ color: NSColor) -> CGColor {
        var c: CGColor!
        effectiveAppearance.performAsCurrentDrawingAppearance { c = color.cgColor }
        return c
    }
    func add(_ views: NSView...) { for v in views { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) } }
    func embed(_ child: NSView, insets: NSEdgeInsets = .init()) { addSubview(child); child.pinEdges(to: self, insets: insets) }
    func pinEdges(to p: NSView, insets: NSEdgeInsets = .init()) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: p.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: p.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: p.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: p.bottomAnchor, constant: -insets.bottom)
        ])
    }
    func pinCenter(to p: NSView) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([centerXAnchor.constraint(equalTo: p.centerXAnchor), centerYAnchor.constraint(equalTo: p.centerYAnchor)])
    }
    func fixSize(width: CGFloat? = nil, height: CGFloat? = nil) {
        translatesAutoresizingMaskIntoConstraints = false
        if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        if let height { heightAnchor.constraint(equalToConstant: height).isActive = true }
    }
    func wrapped(insets: NSEdgeInsets) -> NSView {
        let box = NSView(); box.translatesAutoresizingMaskIntoConstraints = false; box.embed(self, insets: insets); return box
    }
    func installTrackingArea(_ slot: inout NSTrackingArea?, options: NSTrackingArea.Options) {
        guard slot == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area); slot = area
    }
}

extension NSStackView {
    static func make(_ orientation: NSUserInterfaceLayoutOrientation = .horizontal, alignment: NSLayoutConstraint.Attribute? = nil,
                     spacing: CGFloat = 0, insets: NSEdgeInsets = .init(), views: [NSView] = []) -> NSStackView {
        let s = NSStackView(views: views)
        (s.orientation, s.alignment, s.spacing, s.edgeInsets) = (orientation, alignment ?? (orientation == .horizontal ? .centerY : .leading), spacing, insets)
        return s
    }
    func addFullWidth(_ v: NSView, inset: CGFloat = 0) {
        v.translatesAutoresizingMaskIntoConstraints = false; addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: widthAnchor, constant: -inset * 2).isActive = true
    }
    static func spacer() -> NSView { let v = NSView(); v.setContentHuggingPriority(.defaultLow, for: .horizontal); return v }
}

extension NSTextField {
    static func makeLabel(_ text: String = "", size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor,
                          alignment: NSTextAlignment = .natural, lines: Int = 0, lineBreak: NSLineBreakMode = .byTruncatingTail,
                          wrapping: Bool = false, monospaced: Bool = false) -> NSTextField {
        let f = wrapping ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        f.font = monospaced ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        (f.textColor, f.alignment, f.lineBreakMode) = (color, alignment, lineBreak)
        if wrapping { f.isSelectable = false }
        if lines > 0 { f.maximumNumberOfLines = lines }
        return f
    }
}

extension NSImageView {
    static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, tint: NSColor? = nil) -> NSImageView {
        let v = NSImageView()
        (v.image, v.symbolConfiguration) = (.symbol(name), .init(pointSize: pointSize, weight: weight))
        if let tint { v.contentTintColor = tint }
        v.setAccessibilityElement(false); return v
    }
}

extension NSButton {
    static func rounded(_ title: String, target: AnyObject? = nil, action: Selector? = nil, accessibilityLabel: String? = nil) -> NSButton {
        let b = NSButton(title: title, target: target, action: action); b.bezelStyle = .rounded
        if let accessibilityLabel { b.setAccessibilityLabel(accessibilityLabel) }
        return b
    }
}

extension NSMenu {
    @MainActor @discardableResult
    func add(_ title: String, target: AnyObject, action: Selector, key: String = "",
             modifiers: NSEvent.ModifierFlags = [], shortcut: PanelShortcut? = nil, tag: Int = 0) -> NSMenuItem {
        let item = addItem(withTitle: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers; shortcut?.apply(to: item); item.target = target; item.tag = tag
        return item
    }

    /// 带图标与快捷键提示的普通菜单项。快捷键无法在菜单中表示时退回标题后缀。
    @MainActor @discardableResult
    func addEntry(_ title: String, action: Selector? = nil, key: String = "", shortcut: PanelShortcut? = nil,
                  open: OpenShortcut? = nil, icon: String? = nil) -> NSMenuItem {
        let item = addItem(withTitle: title, action: action, keyEquivalent: key)
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        shortcut?.apply(to: item)
        if let open, !open.apply(to: item) { item.title = L("%@（%@）", item.title, open.title) }
        return item
    }

    @MainActor @discardableResult
    func addSubmenu(_ title: String = "", _ build: (NSMenu) -> Void) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), sub = NSMenu(title: title)
        build(sub); item.submenu = sub; addItem(item)
        return sub
    }
}

extension NSAlert {
    @MainActor
    static func confirmDestructive(title: String, message: String, confirmTitle: String,
                                   in window: NSWindow? = nil, onConfirm: @escaping () -> Void) {
        if let window, window.attachedSheet != nil { return }
        let a = NSAlert(); (a.alertStyle, a.messageText, a.informativeText) = (.warning, title, message)
        a.addButton(withTitle: L("取消")); a.addButton(withTitle: confirmTitle).hasDestructiveAction = true
        if let window { a.beginSheetModal(for: window) { if $0 == .alertSecondButtonReturn { onConfirm() } } }
        else if a.runModal() == .alertSecondButtonReturn { onConfirm() }
    }
}

extension NSScreen {
    static func nearestIndex(for p: NSPoint, in frames: [NSRect]) -> Int? {
        if let exact = frames.firstIndex(where: { $0.contains(p) }) { return exact }
        func d2(_ r: NSRect) -> CGFloat { let dx = p.x - clamp(p.x, r.minX, r.maxX), dy = p.y - clamp(p.y, r.minY, r.maxY); return dx * dx + dy * dy }
        return frames.indices.min { d2(frames[$0]) < d2(frames[$1]) }
    }
    static func nearest(to p: NSPoint) -> NSScreen? {
        let s = NSScreen.screens; return nearestIndex(for: p, in: s.map(\.frame)).map { s[$0] } ?? NSScreen.main ?? s.first
    }
}

extension NSTableView { func select(row: Int) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) } }

extension DateFormatter {
    @MainActor private static let historyTimestamp: DateFormatter = {
        let f = DateFormatter(); (f.timeZone, f.dateStyle, f.timeStyle) = (.autoupdatingCurrent, .short, .short); return f
    }()
    @MainActor static func historyDate(_ date: Date) -> String {
        let locale = L10n.locale; if historyTimestamp.locale != locale { historyTimestamp.locale = locale }
        return historyTimestamp.string(from: date)
    }
}

extension ClipboardColor { var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) } }

/// 根据系统强调色与无障碍对比度偏好动态推导选中行前景与搜索命中底衬，保证非蓝强调色仍具备高可读性。
@MainActor
enum SelectionPalette {
    private static let darkForeground = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)
    private static var observersInstalled = false, _revision: UInt64 = 0
    static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    static var revision: UInt64 {
        if !observersInstalled {
            observersInstalled = true
            let bump: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated { _revision &+= 1 } }
            NotificationCenter.default.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main, using: bump)
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main, using: bump)
        }
        return _revision
    }
    static func usesDarkForeground(in a: NSAppearance) -> Bool {
        var resolved: NSColor?
        a.performAsCurrentDrawingAppearance { resolved = NSColor.selectedContentBackgroundColor.usingColorSpace(.sRGB) }
        guard let c = resolved else { return false }
        func lin(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.redComponent) + 0.7152 * lin(c.greenComponent) + 0.0722 * lin(c.blueComponent) > 0.52
    }
    static func foreground(in a: NSAppearance) -> NSColor { usesDarkForeground(in: a) ? darkForeground : .white }
    static func secondaryForeground(in a: NSAppearance) -> NSColor { foreground(in: a).withAlphaComponent(increaseContrast ? 0.90 : 0.78) }
    static func tertiaryForeground(in a: NSAppearance) -> NSColor { foreground(in: a).withAlphaComponent(increaseContrast ? 0.96 : 0.88) }
    static func selectedHighlightBackground(in a: NSAppearance) -> NSColor {
        usesDarkForeground(in: a) ? NSColor.white.withAlphaComponent(increaseContrast ? 0.44 : 0.34)
            : NSColor.black.withAlphaComponent(increaseContrast ? 0.28 : 0.20)
    }
}

extension NSScrollView {
    static func plainVertical(document: NSView, scroller: NSScroller? = nil) -> NSScrollView {
        let s = NSScrollView()
        (s.drawsBackground, s.borderType, s.hasVerticalScroller, s.hasHorizontalScroller, s.autohidesScrollers) = (false, .noBorder, true, false, true)
        if let scroller { s.verticalScroller = scroller }
        (s.scrollerStyle, s.horizontalScrollElasticity, s.documentView) = (.overlay, .none, document)
        return s
    }
    static func readOnlyText(_ value: String = "", width: CGFloat = 0, autohidesScrollers: Bool = false) -> (scroll: NSScrollView, textView: NSTextView) {
        let t = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        (t.isEditable, t.isSelectable, t.isRichText, t.drawsBackground) = (false, true, false, false)
        (t.font, t.textColor, t.isVerticallyResizable, t.isHorizontallyResizable, t.autoresizingMask) = (.systemFont(ofSize: 13), .labelColor, true, false, [.width])
        t.textContainer?.widthTracksTextView = true
        // 对长文本与大段 OCR 预览开启非连续排版，避免主线程一次性排版全部不可见区域。
        t.layoutManager?.allowsNonContiguousLayout = true
        if width > 0 { t.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude) }
        t.string = value
        let s = NSScrollView()
        (s.hasVerticalScroller, s.autohidesScrollers, s.drawsBackground, s.documentView) = (true, autohidesScrollers, false, t)
        return (s, t)
    }
}
