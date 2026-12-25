import Foundation

/// 同一次展示只选一次屏幕和方向，搜索和异步加载沿指针旁的同一条边伸缩。
package struct PanelPlacement {
    private let area: CGRect, cursorX, edgeY: CGFloat, above: Bool

    package init(cursor: CGPoint, visibleFrame: CGRect, height: CGFloat, margin: CGFloat, gap: CGFloat) {
        area = visibleFrame.insetBy(dx: margin, dy: margin)
        cursorX = cursor.x
        let low = min(area.maxY, max(area.minY, cursor.y - gap)), high = min(area.maxY, max(area.minY, cursor.y + gap))
        let below = low - area.minY
        above = below < height && (area.maxY - high) > below
        edgeY = above ? high : low
    }

    package func frame(for size: CGSize) -> CGRect {
        let w = min(size.width, area.width), h = min(size.height, above ? area.maxY - edgeY : edgeY - area.minY)
        return CGRect(x: min(max(cursorX, area.minX), area.maxX - w), y: above ? edgeY : edgeY - h, width: w, height: h)
    }

    package static func afterDrag(current: CGRect, height: CGFloat, visibleFrame: CGRect, margin: CGFloat) -> CGRect {
        let area = visibleFrame.insetBy(dx: margin, dy: margin)
        let w = min(current.width, area.width), h = min(height, area.height)
        return CGRect(x: min(max(current.minX, area.minX), area.maxX - w), y: min(max(current.maxY - h, area.minY), area.maxY - h), width: w, height: h)
    }
}
