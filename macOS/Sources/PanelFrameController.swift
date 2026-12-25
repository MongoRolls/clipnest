import AppKit
import QuartzCore

@MainActor
final class PanelFrameController {
    private enum Anchor { case cursor(PanelPlacement), dragged }
    private let window: HistoryWindow
    private var anchor: Anchor?, adjusting = false
    var needsPosition: Bool { !window.isVisible || anchor == nil || !NSApp.isActive }

    init(window: HistoryWindow) { self.window = window }
    func endPresentation() { anchor = nil }
    func willMove() { if !adjusting, anchor != nil { anchor = .dragged } }

    func begin(at cursor: NSPoint, height: CGFloat) {
        guard let screen = NSScreen.nearest(to: cursor) else { return }
        anchor = .cursor(PanelPlacement(cursor: cursor, visibleFrame: screen.visibleFrame, height: height))
        resize(to: height)
    }

    func height(for content: PanelContent, extraHeight: CGFloat, failed: Bool) -> CGFloat {
        var total = HistoryLayout.controlsHeight + extraHeight
        if failed { return total + 170 }
        for row in 0..<content.count { if total >= HistoryLayout.height { break }; total += content.rowHeight(at: row) }
        return clamp(total, window.minSize.height, HistoryLayout.height)
    }

    func resize(to height: CGFloat) {
        guard let anchor else { return }
        let w = window, frame: NSRect
        switch anchor {
        case .cursor(let p): frame = p.frame(for: NSSize(width: w.frame.width, height: height))
        case .dragged:
            guard w.isVisible, let screen = w.screen else { return }
            frame = PanelPlacement.afterDrag(current: w.frame, height: height, visibleFrame: screen.visibleFrame)
        }
        guard frame != w.frame else { return }
        adjusting = true; defer { adjusting = false }
        if w.isVisible { w.setFrame(frame, display: true) }
        else {
            // 离屏同步提交坐标与阴影，避免 orderFront 闪现旧位置。
            CATransaction.withoutActions(flush: true) { w.setFrame(frame, display: false); w.layoutIfNeeded(); w.invalidateShadow() }
        }
    }
}

extension PanelPlacement {
    init(cursor: NSPoint, visibleFrame: NSRect, height: CGFloat) {
        self.init(cursor: cursor, visibleFrame: visibleFrame, height: height, margin: HistoryLayout.screenMargin, gap: HistoryLayout.cursorGap)
    }
    static func afterDrag(current: NSRect, height: CGFloat, visibleFrame: NSRect) -> NSRect {
        afterDrag(current: current, height: height, visibleFrame: visibleFrame, margin: HistoryLayout.screenMargin)
    }
}
