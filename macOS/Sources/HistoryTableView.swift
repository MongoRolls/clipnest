import AppKit

final class HistoryTableView: NSTableView {
    var rowIDAtRow: ((Int) -> PanelRowID?)?, onHoverRow: ((Int) -> Void)?
    var onHoverExit, onInteraction: (() -> Void)?
    var allowsHoverSelection: () -> Bool = { true }
    var draggedSinceMouseDown = false
    var mergeMode = false
    var toggleMerge: ((Int) -> Void)?
    private var mergePress: (Int, PanelRowID)?
    private var pressed: (row: Int, id: PanelRowID?)?, hoverArea: NSTrackingArea?, scrollObs: NSObjectProtocol?
    private var scrollPtr: (pt: NSPoint, time: TimeInterval)?, scrollUpdated = false

    var clickMatchesEntry: Bool {
        guard !draggedSinceMouseDown else { return false }
        guard let p = pressed else { return true }
        return p.row == clickedRow && p.id != nil && p.id == rowIDAtRow?(clickedRow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let nc = NotificationCenter.default
        if let scrollObs { nc.removeObserver(scrollObs); self.scrollObs = nil }
        guard window != nil, let clip = enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        scrollObs = nc.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
            guard let self, let p = scrollPtr, ProcessInfo.processInfo.systemUptime - p.time < 1, NSApp.currentEvent?.type != .keyDown else { return }
            scrollUpdated = true; hoverSelect(at: p.pt)
        }
    }
    deinit { if let scrollObs { NotificationCenter.default.removeObserver(scrollObs) } }
    func clearScrollPointer() { scrollPtr = nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // inVisibleRect 随滚动自动更新；重建会让静止指针误触发进入事件。
        installTrackingArea(&hoverArea, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect])
    }
    private var acceptsHover: Bool { isEnabled && window?.isVisible == true && (window?.isKeyWindow == true || NSApp.keyWindow?.parent === window) }
    override func mouseEntered(with e: NSEvent) { hoverSelect(at: e.locationInWindow, notify: true) }
    override func mouseMoved(with e: NSEvent) { scrollPtr = nil; hoverSelect(at: e.locationInWindow, notify: true) }
    override func mouseExited(with _: NSEvent) { scrollPtr = nil; onHoverExit?() }
    override func scrollWheel(with e: NSEvent) {
        onInteraction?(); let pt = e.locationInWindow; scrollPtr = (pt, e.timestamp); scrollUpdated = false
        super.scrollWheel(with: e); if !scrollUpdated { hoverSelect(at: pt) }
    }

    private func hoverSelect(at pt: NSPoint, notify: Bool = false) {
        guard acceptsHover, allowsHoverSelection() else { return }
        let local = convert(pt, from: nil), idx = visibleRect.contains(local) ? row(at: local) : -1
        if (0..<numberOfRows).contains(idx) {
            if idx != selectedRow { select(row: idx) }
            if notify { onHoverRow?(idx) }
        } else if notify { onHoverExit?() }
    }
    private func eventRow(_ e: NSEvent) -> Int { row(at: convert(e.locationInWindow, from: nil)) }
    override func mouseDown(with e: NSEvent) {
        onInteraction?(); draggedSinceMouseDown = false
        let idx = eventRow(e)
        mergePress = nil
        if mergeMode || e.modifierFlags.contains(.command) {
            if isEnabled, idx >= 0, let id = rowIDAtRow?(idx), case .entry = id {
                mergePress = (idx, id)
            }
            return
        }
        pressed = (idx, rowIDAtRow?(idx)); defer { pressed = nil }
        super.mouseDown(with: e)
    }
    override func mouseUp(with event: NSEvent) {
        guard let (row, id) = mergePress else { super.mouseUp(with: event); return }
        mergePress = nil
        if isEnabled, eventRow(event) == row, rowIDAtRow?(row) == id { toggleMerge?(row) }
    }
    override func menu(for e: NSEvent) -> NSMenu? {
        onInteraction?(); let idx = eventRow(e)
        guard !mergeMode, let menu, isEnabled, idx >= 0 else { return nil }
        select(row: idx); return menu // 跳过 super，避免系统右键蓝色边框。
    }
    func scrollAnchor() -> (id: PanelRowID, offset: CGFloat)? {
        guard visibleRect.minY > 0 else { return nil }
        let idx = row(at: NSPoint(x: visibleRect.midX, y: visibleRect.minY))
        return rowIDAtRow?(idx).map { ($0, visibleRect.minY - rect(ofRow: idx).minY) }
    }
}

final class HistoryRowView: NSTableRowView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("history-row")
    private var isActive: Bool { isSelected && isEmphasized && ((superview as? NSTableView)?.isEnabled ?? true) }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { isActive ? .emphasized : .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        let active = isActive, r = bounds.insetBy(dx: 2, dy: 0)
        (active ? NSColor.selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor).setFill()
        NSBezierPath(round: r, 6).fill()
        guard SelectionPalette.increaseContrast else { return }
        let px = pixelWidth, p = NSBezierPath(round: r.insetBy(dx: px / 2, dy: px / 2), 6)
        (active ? SelectionPalette.foreground(in: effectiveAppearance).withAlphaComponent(0.55) : .separatorColor).setStroke()
        p.lineWidth = px; p.stroke()
    }
}
