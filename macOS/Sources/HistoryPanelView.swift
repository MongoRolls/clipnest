import AppKit

@MainActor
final class SettingsGearButton: NSButton {
    private static let rotationPeriod: TimeInterval = 3

    private final class GearCell: NSButtonCell {
        var angle: CGFloat = 0

        override func drawImage(_ image: NSImage, withFrame frame: NSRect, in view: NSView) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            let transform = NSAffineTransform()
            transform.translateX(by: frame.midX, yBy: frame.midY)
            transform.rotate(byDegrees: view.isFlipped ? angle : -angle)
            transform.translateX(by: -frame.midX, yBy: -frame.midY)
            transform.concat()
            super.drawImage(image, withFrame: frame, in: view)
        }
    }

    private let gearCell = GearCell()
    private var hoverArea: NSTrackingArea?
    private var timer: Timer?
    private var lastFrame: TimeInterval?

    init() {
        super.init(frame: .zero)
        cell = gearCell
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateRotation),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool {
        didSet { if isEnabled != oldValue { updateRotation() } }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        let center = NotificationCenter.default
        if let window {
            center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        }
        stopRotation()
        if let newWindow {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(updateRotation), name: name, object: newWindow)
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRotation()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea(&hoverArea, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect])
        updateRotation()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if event.trackingArea === hoverArea { stopRotation() }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if event.trackingArea === hoverArea { updateRotation() }
    }

    @objc private func updateRotation() {
        guard let window, window.isVisible, window.isKeyWindow, isEnabled,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              !bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) else {
            return stopRotation()
        }
        guard timer == nil else { return }
        lastFrame = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                if let self { self.advanceRotation() } else { timer.invalidate() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func advanceRotation() {
        guard let lastFrame else { return }
        let now = ProcessInfo.processInfo.systemUptime
        self.lastFrame = now
        // 暂停期间保留最后绘制的角度。
        let degrees = CGFloat((now - lastFrame) / Self.rotationPeriod) * 360
        gearCell.angle = (gearCell.angle + degrees).truncatingRemainder(dividingBy: 360)
        needsDisplay = true
    }

    private func stopRotation() {
        timer?.invalidate()
        timer = nil
        lastFrame = nil
    }
}

final class FooterButton: NSButton {
    private static let defaultFont = NSFont.systemFont(ofSize: 13)
    private let shortcut: String
    private var hoverArea: NSTrackingArea?
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }

    convenience init(_ s: PanelShortcut, target: AnyObject, action: Selector) { self.init(title: s.menuTitle, shortcut: s.hint, target: target, action: action) }
    init(title: String, shortcut: String = "", target: AnyObject, action: Selector) {
        self.shortcut = shortcut; super.init(frame: .zero)
        (self.title, self.target, self.action, isBordered, font) = (title, target, action, false, Self.defaultFont)
        hugRequired(); fixSize(height: 26); updateTip()
        if !shortcut.isEmpty { setAccessibilityHelp(L("快捷键 %@", shortcut)) }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var title: String { didSet { if title != oldValue { updateTip(); invalidateIntrinsicContentSize(); needsDisplay = true } } }
    override var isEnabled: Bool { didSet { if isEnabled != oldValue { window?.invalidateCursorRects(for: self) } } }
    private func updateTip() { toolTip = shortcut.isEmpty ? title : "\(title) (\(shortcut))" }
    private func contains(_ pt: NSPoint) -> Bool { bounds.contains(convert(pt, from: nil)) }
    private var titleFont: NSFont { font ?? Self.defaultFont }
    private var titleSize: NSSize { (title as NSString).size(withAttributes: [.font: titleFont]) }
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(titleSize.width) + 16, height: 26) }
    override func resetCursorRects() { super.resetCursorRects(); if isEnabled { addCursorRect(bounds.intersection(visibleRect), cursor: .pointingHand) } }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea(&hoverArea, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect])
        hovered = window.map { $0.isKeyWindow && contains($0.mouseLocationOutsideOfEventStream) } ?? false
    }
    override func mouseEntered(with e: NSEvent) { super.mouseEntered(with: e); if e.trackingArea === hoverArea { hovered = contains(e.locationInWindow) } }
    override func mouseExited(with e: NSEvent) { super.mouseExited(with: e); if e.trackingArea === hoverArea { hovered = false } }
    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        if isEnabled && (hovered || isHighlighted) {
            let p = NSBezierPath(round: b.insetBy(dx: 2, dy: 0.5), 6), d = usesDarkAppearance
            (d ? NSColor.white : .black).withAlphaComponent(d ? (isHighlighted ? 0.18 : 0.11) : (isHighlighted ? 0.14 : 0.07)).setFill(); p.fill()
            NSColor.separatorColor.setStroke(); p.lineWidth = pixelWidth; p.stroke()
        }
        let s = titleSize
        (title as NSString).draw(at: NSPoint(x: b.midX - s.width / 2, y: b.midY - s.height / 2),
                                 withAttributes: [.font: titleFont, .foregroundColor: isEnabled ? NSColor.labelColor : .disabledControlTextColor])
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

final class PanelBannerView: NSView {
    enum Tone { case warning, critical }
    private static let font = NSFont.systemFont(ofSize: 12, weight: .medium)

    let actionButton = NSButton(title: "", target: nil, action: nil)
    private let icon = NSImageView.symbol("", pointSize: 12, weight: .medium), titleLabel = NSTextField.makeLabel(size: 12, weight: .medium)
    private var tone: Tone = .warning
    private var toneColor: NSColor { tone == .critical ? .systemRed : .systemOrange }

    init(_ symbol: String, _ text: String, _ button: String, _ a11y: String, tone: Tone = .warning) {
        super.init(frame: .zero)
        let b = actionButton; titleLabel.compressLow(); (b.isBordered, b.font) = (false, Self.font); b.hugRequired()
        embed(NSStackView.make(spacing: 6, insets: NSEdgeInsets(v: 0, h: 8), views: [icon, titleLabel, NSStackView.spacer(), b]))
        fixSize(height: 24); icon.fixSize(width: 14, height: 14)
        configure(symbol, text, button, a11y, tone: tone)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ symbol: String, _ text: String, _ button: String, _ a11y: String, tone: Tone = .warning) {
        self.tone = tone; icon.image = .symbol(symbol); icon.contentTintColor = toneColor
        setIfChanged(&titleLabel.stringValue, text); actionButton.title = button; actionButton.setAccessibilityLabel(a11y)
        updateTitle(); needsDisplay = true
    }
    private func updateTitle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            actionButton.attributedTitle = NSAttributedString(string: actionButton.title, attributes: [.font: Self.font, .foregroundColor: NSColor.controlAccentColor])
        }
    }
    override func draw(_ dirtyRect: NSRect) { toneColor.withAlphaComponent(usesDarkAppearance ? 0.20 : 0.14).setFill(); NSBezierPath(round: bounds, 6).fill() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateTitle(); needsDisplay = true }
}

// 限制滑块最大长度，略微超出可视高度时仍保持紧凑滑块与完整行程。
final class PanelScroller: NSScroller {
    private let maxLen, maxRatio: CGFloat
    private var rawProp: CGFloat?

    init(maxKnobLength: CGFloat = HistoryLayout.maxScrollerKnobLength, maxKnobRatio: CGFloat = HistoryLayout.maxScrollerKnobRatio) {
        (maxLen, maxRatio) = (maxKnobLength, maxKnobRatio); super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    static func clampedProportion(_ proportion: CGFloat, slotLength: CGFloat, maxKnobLength: CGFloat, maxKnobRatio: CGFloat) -> CGFloat {
        guard proportion.isFinite, proportion > 0, proportion < 1, slotLength.isFinite, slotLength > 0,
              maxKnobLength.isFinite, maxKnobLength > 0, maxKnobRatio.isFinite, maxKnobRatio > 0 else { return proportion }
        return min(proportion, min(maxKnobRatio, maxKnobLength / slotLength))
    }
    override var knobProportion: CGFloat { get { super.knobProportion } set { rawProp = newValue; super.knobProportion = clamped(newValue) } }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); reapply() }
    override var scrollerStyle: NSScroller.Style { didSet { reapply() } }
    override var controlSize: NSControl.ControlSize { didSet { reapply() } }
    private func reapply() { if let rawProp, case let v = clamped(rawProp), abs(super.knobProportion - v) > 1e-6 { super.knobProportion = v } }
    private func clamped(_ v: CGFloat) -> CGFloat {
        bounds.height > 0 ? Self.clampedProportion(v, slotLength: rect(for: .knobSlot).height, maxKnobLength: maxLen, maxKnobRatio: maxRatio) : v
    }
}

@MainActor
final class HistoryPanelView {
    let window: HistoryWindow, surface: HistorySurface, search = NSSearchField(), table = HistoryTableView()
    let pausedBanner = PanelBannerView("pause.circle.fill", L("已暂停记录"), L("恢复"), L("恢复记录"))
    let accessibilityBanner = PanelBannerView("hand.raised.fill", L("直接粘贴需要辅助功能权限"), L("前往授权"), L("打开辅助功能设置"))
    var grantAccessibilityButton: NSButton { accessibilityBanner.actionButton }
    let blockingBanner = PanelBannerView("exclamationmark.triangle.fill", "", L("打开设置"), L("打开设置"), tone: .critical)
    let emptyText = NSTextField.makeLabel(size: 13, color: .secondaryLabelColor, alignment: .center, lineBreak: .byWordWrapping, wrapping: true)
    let operation = NSTextField.makeLabel(size: 11, color: .secondaryLabelColor, lines: 1)
    private let failureBox: NSStackView, failureReason: NSTextView
    let retryButton = NSButton.rounded(L("重新加载")), logButton = NSButton.rounded(L("打开错误日志"))
    let archiveButton = NSButton.rounded(L("归档旧库并重新开始…")), settingsButton: NSButton = SettingsGearButton()
    let listButton, clearButton: FooterButton
    let footer = NSStackView.make(spacing: 4)
    let mergeBar = MergeBar()

    init(listButton: FooterButton, clearButton: FooterButton) {
        (self.listButton, self.clearButton) = (listButton, clearButton)
        let w = HistoryWindow(contentRect: NSRect(x: 0, y: 0, width: HistoryLayout.width, height: HistoryLayout.height),
                              styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        (w.title, w.minSize, w.level) = ("ClipNest", NSSize(width: 360, height: HistoryLayout.minimumHeight), .floating)
        (w.backgroundColor, w.animationBehavior, w.collectionBehavior) = (.clear, .none, [.moveToActiveSpace, .fullScreenAuxiliary])
        (w.isReleasedWhenClosed, w.isOpaque, w.hasShadow) = (false, false, true)
        (w.acceptsMouseMovedEvents, w.hidesOnDeactivate, w.isMovableByWindowBackground) = (true, false, true)
        (window, surface) = (w, w.installSurface())

        let root = NSStackView.make(.vertical, alignment: .leading, spacing: 4, insets: NSEdgeInsets(v: 10, h: 8))
        surface.embed(root)

        let sb = search, heading = DragAreaView()
        (sb.placeholderString, sb.font, sb.sendsSearchStringImmediately) = (L("搜索…"), .systemFont(ofSize: 14), true)
        sb.setAccessibilityLabel(L("搜索剪贴板历史"))
        heading.add(sb); heading.fixSize(height: 32)
        // 保留搜索框两侧可拖动区域，输入与划词仍由搜索框接收。
        sb.pinX(to: heading, inset: 8); sb.pinCenterY(to: heading)
        for b in [pausedBanner, accessibilityBanner, blockingBanner] { b.isHidden = true }

        let t = table
        t.addTableColumn(NSTableColumn(identifier: .init("entry")))
        (t.headerView, t.backgroundColor, t.intercellSpacing, t.style) = (nil, .clear, .zero, .plain)
        (t.columnAutoresizingStyle, t.rowSizeStyle, t.verticalMotionCanBeginDrag) = (.lastColumnOnlyAutoresizingStyle, .custom, true)
        t.setDraggingSourceOperationMask(.move, forLocal: true); t.setDraggingSourceOperationMask([], forLocal: false)
        t.setAccessibilityLabel(L("剪贴板历史记录"))

        let listBox = NSView()
        listBox.embed(NSScrollView.plainVertical(document: t, scroller: PanelScroller())); listBox.add(emptyText)
        listBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        emptyText.pinX(to: listBox, inset: 20); emptyText.pinCenterY(to: listBox)

        let (reasonScroll, reasonView) = NSScrollView.readOnlyText(autohidesScrollers: true)
        failureReason = reasonView; retryButton.keyEquivalent = "\r"
        if #available(macOS 14.0, *) { archiveButton.hasDestructiveAction = true }
        archiveButton.contentTintColor = .systemRed
        func sep() -> NSBox { let b = NSBox(); b.boxType = .separator; return b }
        let fb = NSStackView.make(.vertical, alignment: .centerX, spacing: 8, insets: NSEdgeInsets(v: 8, h: 10))
        fb.addFullWidth(reasonScroll, inset: 10); fb.addArrangedSubview(NSStackView(views: [retryButton, logButton]))
        fb.addFullWidth(sep(), inset: 10); fb.addArrangedSubview(archiveButton)
        listBox.embed(fb); fb.isHidden = true; failureBox = fb; operation.compressLow()

        let quit = FooterButton(.quit, target: NSApplication.shared, action: #selector(NSApplication.terminate(_:)))
        let s = settingsButton, cfg = PanelShortcut.settings
        (s.title, s.bezelStyle, s.showsBorderOnlyWhileMouseInside, s.imagePosition) = ("", .accessoryBarAction, true, .imageOnly)
        s.image = .symbol("gearshape"); s.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        s.toolTip = cfg.hint; s.setAccessibilityLabel(cfg.menuTitle); s.setAccessibilityHelp(L("快捷键 %@", cfg.hint))
        s.fixSize(width: 28, height: 26)
        for button in [listButton, s, NSStackView.spacer(), clearButton, quit] { footer.addArrangedSubview(button) }
        footer.fixSize(height: 26)
        for v in [heading, pausedBanner, accessibilityBanner, blockingBanner, listBox, operation, sep(), footer] { root.addFullWidth(v, inset: 8) }
        mergeBar.row.isHidden = true
        root.addFullWidth(mergeBar.row, inset: 8)
    }

    func showFailure(_ error: Error?, canRetry: Bool, canArchive: Bool) {
        let hide = error == nil
        setIfChanged(&failureBox.isHidden, hide)
        if let scroll = table.enclosingScrollView { setIfChanged(&scroll.isHidden, !hide) }
        guard let error else { return }
        setIfChanged(&emptyText.isHidden, true)
        setIfChanged(&failureReason.string, L("无法加载历史记录。%@", error.localizedDescription))
        setIfChanged(&retryButton.isEnabled, canRetry); setIfChanged(&archiveButton.isEnabled, canArchive)
    }
}
