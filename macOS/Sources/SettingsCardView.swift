import AppKit
import QuartzCore

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

class SettingsLayerView: NSView {
    private let paint: ((SettingsLayerView, CALayer) -> Void)?
    override var wantsUpdateLayer: Bool { true }

    init(frame: NSRect = .zero, paint: ((SettingsLayerView, CALayer) -> Void)? = nil) {
        self.paint = paint; super.init(frame: frame)
        (translatesAutoresizingMaskIntoConstraints, wantsLayer, layerContentsRedrawPolicy) = (false, true, .onSetNeedsDisplay)
        configure()
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure() {}
    override func updateLayer() { if let layer { paint?(self, layer) } }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true; needsDisplay = true }

    static func keycap(_ text: String, monospaced: Bool = false) -> NSView {
        let v = SettingsLayerView { v, _ in v.applyCardLayer(radius: 6, fill: v.tintAlpha(0.08, 0.045), stroke: (0.12, 0.08)) }
        v.embed(NSTextField.makeLabel(text, size: 11.5, weight: .medium, color: .secondaryLabelColor, monospaced: monospaced), insets: .init(v: 3, h: 8))
        return v
    }
}

class SettingsHoverButton: NSButton {
    private let tracking: NSTrackingArea.Options
    private var tracker: NSTrackingArea?
    private(set) var hovered = false
    private let onHover: ((SettingsHoverButton) -> Void)?, onClick: (() -> Void)?

    init(active: NSTrackingArea.Options = .activeInKeyWindow, onHover: ((SettingsHoverButton) -> Void)? = nil, onClick: (() -> Void)? = nil) {
        (tracking, self.onHover, self.onClick) = ([.mouseEnteredAndExited, active, .inVisibleRect], onHover, onClick)
        super.init(frame: .zero)
        (isBordered, title, target, action) = (false, "", self, #selector(trigger))
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func trigger() { onClick?() }
    override func mouseEntered(with event: NSEvent) { if setIfChanged(&hovered, true) { onHover?(self) } }
    override func mouseExited(with event: NSEvent) { if setIfChanged(&hovered, false) { onHover?(self) } }
    override func updateTrackingAreas() { super.updateTrackingAreas(); installTrackingArea(&tracker, options: tracking) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); onHover?(self) }
}

extension NSView {
    func tintAlpha(_ dark: CGFloat, _ light: CGFloat, boost: CGFloat = 1) -> NSColor {
        let a = (usesDarkAppearance ? dark : light) * boost
        return (usesDarkAppearance ? NSColor.white : .black).withAlphaComponent(boost > 1 ? min(0.45, a) : a)
    }
    /// 用 CALayer 属性直接渲染浅底纹细描边圆角容器，避免分配软件 CABackingStore。
    func applyCardLayer(radius: CGFloat, fill: NSColor, stroke: (CGFloat, CGFloat), contrastBoost: CGFloat = 2.5) {
        guard let l = layer else { return }
        (l.cornerRadius, l.cornerCurve, l.borderWidth, l.backgroundColor) = (radius, .continuous, pixelWidth, cgColor(fill))
        l.borderColor = tintAlpha(stroke.0, stroke.1, boost: SelectionPalette.increaseContrast ? contrastBoost : 1).cgColor
    }
    func setPriority(_ axis: NSLayoutConstraint.Orientation = .horizontal,
                     hug: NSLayoutConstraint.Priority? = nil, compress: NSLayoutConstraint.Priority? = nil) {
        if let hug { (self as? NSStackView)?.setHuggingPriority(hug, for: axis); setContentHuggingPriority(hug, for: axis) }
        if let compress { setContentCompressionResistancePriority(compress, for: axis) }
    }
}

extension NSStackView {
    static func fillColumn(in parent: NSView, _ items: [NSView]) {
        let s = make(.vertical); s.distribution = .fill; items.forEach { s.addFullWidth($0) }; parent.embed(s)
    }
}

extension NSImageView {
    static func icon(_ image: NSImage, size: CGFloat) -> NSImageView {
        let v = NSImageView(image: image); v.imageScaling = .scaleProportionallyUpOrDown
        v.setAccessibilityElement(false); v.fixSize(width: size, height: size); return v
    }
}

extension NSTextField {
    static func wrapping(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let f = makeLabel(text, size: size, weight: weight, color: color, lineBreak: .byWordWrapping, wrapping: true)
        f.setPriority(hug: .defaultLow, compress: .defaultLow); return f
    }
}

final class SettingsHairlineView: SettingsLayerView {
    private let line = CALayer()
    override func configure() { layer?.addSublayer(line); fixSize(height: 1) }
    override func layout() {
        super.layout(); let px = pixelWidth
        CATransaction.withoutActions { line.frame = CGRect(x: 0, y: floor((bounds.height - px) / 2), width: bounds.width, height: px) }
    }
    override func updateLayer() {
        let color = tintAlpha(0.09, 0.07, boost: SelectionPalette.increaseContrast ? 2.2 : 1).cgColor
        CATransaction.withoutActions { line.backgroundColor = color }
    }
}

final class SettingsCardView: SettingsLayerView {
    private let stack = NSStackView.make(.vertical, alignment: .centerX)
    private var rows: [(view: NSView, divider: SettingsHairlineView?, obs: NSKeyValueObservation)] = []

    override func configure() { embed(stack) }
    @discardableResult
    func addRow<V: NSView>(_ row: V) -> V {
        let d = rows.isEmpty ? nil : SettingsHairlineView()
        if let d { stack.addFullWidth(d, inset: 14) }
        stack.addFullWidth(row)
        let obs = row.observe(\.isHidden, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateDividers() } }
        rows.append((row, d, obs)); updateDividers(); return row
    }
    @discardableResult
    func addRow(_ title: String, icon: String? = nil, badge: NSView? = nil, subtitle: String? = nil, _ trailing: NSView...) -> SettingsRowView {
        addRow(SettingsRowView(title, icon: icon, badge: badge, subtitle: subtitle, trailing: trailing))
    }
    func clearRows() { rows.removeAll(); stack.arrangedSubviews.forEach { $0.removeFromSuperview() } }
    private func updateDividers() {
        var saw = false
        for item in rows {
            let vis = !item.view.isHidden
            if let d = item.divider { setIfChanged(&d.isHidden, !(vis && saw)) }
            if vis { saw = true }
        }
    }
    override func updateLayer() {
        // 浅色模式卡片使用亮面 controlBackgroundColor 浮于浅灰窗口底布之上，对齐系统设置层级。
        applyCardLayer(radius: 10, fill: usesDarkAppearance ? .white.withAlphaComponent(0.055) : .controlBackgroundColor, stroke: (0.10, 0.09), contrastBoost: 2.6)
    }
}

final class SettingsStatusBadgeView: SettingsLayerView {
    private let dot = NSImageView.symbol("circle.fill", pointSize: 6.5), value = NSTextField.makeLabel(size: 11, weight: .medium)
    private static let horizontalInset: CGFloat = 7
    private static let dotSize: CGFloat = 7
    private static let spacing: CGFloat = 4.5
    private var tint: NSColor = .secondaryLabelColor

    convenience init(label: String) {
        self.init(); value.setAccessibilityLabel(label)
        dot.fixSize(width: Self.dotSize, height: Self.dotSize)
        let row = NSStackView.make(.horizontal, spacing: Self.spacing,
                                   insets: .init(v: 2, h: Self.horizontalInset), views: [dot, value])
        embed(row); setPriority(hug: .required, compress: .required); updateColors()
    }
    override var intrinsicContentSize: NSSize {
        let size = value.intrinsicContentSize
        return NSSize(width: ceil(size.width) + Self.dotSize + Self.spacing + 2 * Self.horizontalInset,
                      height: max(size.height, Self.dotSize) + 4)
    }
    func show(_ state: (text: String, color: NSColor)) {
        guard value.stringValue != state.text || tint != state.color else { return }
        (tint, value.stringValue) = (state.color, state.text)
        invalidateIntrinsicContentSize(); updateColors(); needsDisplay = true
    }
    private func updateColors() {
        dot.contentTintColor = tint; value.textColor = .labelColor.withAlphaComponent(usesDarkAppearance ? 0.86 : 0.72)
    }
    override func layout() { super.layout(); CATransaction.withoutActions { layer?.cornerRadius = bounds.height / 2 } }
    override func updateLayer() {
        layer?.cornerRadius = bounds.height / 2; layer?.backgroundColor = cgColor(tint.withAlphaComponent(usesDarkAppearance ? 0.16 : 0.11))
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColors() }
}

final class SettingsRowView: NSStackView {
    private let subtitle: NSTextField

    init(_ title: String, icon: String? = nil, badge: NSView? = nil, subtitle: String? = nil, trailing: [NSView] = []) {
        let titleLabel = NSTextField.wrapping(title, size: 13, weight: .medium)
        self.subtitle = .wrapping(subtitle ?? "", size: 11.5, color: .secondaryLabelColor)
        super.init(frame: .zero)
        (orientation, alignment, distribution, spacing, edgeInsets) = (.horizontal, .centerY, .fill, 14, .init(v: 8, h: 14))
        self.subtitle.isHidden = subtitle?.isEmpty ?? true

        let textStack = NSStackView.make(.vertical, spacing: 3, insets: .init(v: 2, h: 0))
        textStack.setPriority(hug: .defaultLow, compress: .defaultLow)
        if let badge {
            titleLabel.setPriority(hug: .required)
            // 让留白吸收多余宽度，重新挂载页面时徽章仍贴着标题。
            let header = NSStackView.make(.horizontal, spacing: 8, views: [titleLabel, badge, NSStackView.spacer()])
            textStack.addFullWidth(header)
        } else { textStack.addFullWidth(titleLabel) }
        textStack.addFullWidth(self.subtitle)

        if let icon {
            let box = SettingsLayerView { v, l in
                (l.cornerRadius, l.cornerCurve) = (7, .continuous)
                l.backgroundColor = v.cgColor(.controlAccentColor.withAlphaComponent(v.usesDarkAppearance ? 0.22 : 0.12))
            }
            let glyph = NSImageView.symbol(icon, pointSize: 14, weight: .medium, tint: .controlAccentColor)
            box.addSubview(glyph); box.fixSize(width: 28, height: 28); glyph.pinCenter(to: box)
            addArrangedSubview(box); setCustomSpacing(12, after: box)
        }
        addArrangedSubview(textStack)
        if !trailing.isEmpty {
            let acc = NSStackView.make(.horizontal, spacing: 8, views: trailing)
            // NSStackView 默认水平 hugging 较低，必须显式设为 required 以防多个控件间被拉散。
            acc.setPriority(.vertical, hug: .required)
            for v in [acc] + trailing { v.setPriority(hug: .required, compress: .required) }
            addArrangedSubview(acc)
        }
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func setSubtitle(_ text: String, color: NSColor = .secondaryLabelColor) {
        setIfChanged(&subtitle.stringValue, text); setIfChanged(&subtitle.textColor, color); setIfChanged(&subtitle.isHidden, text.isEmpty)
    }
}

@MainActor
final class SettingsPage {
    let view: NSScrollView
    private let sections = NSStackView.make(.vertical, spacing: 20)

    static func makeVerticalScroll() -> (scroll: NSScrollView, document: NSView) {
        let doc = FlippedView(); doc.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView.plainVertical(document: doc)
        NSLayoutConstraint.activate([
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])
        return (scroll, doc)
    }

    init() {
        let (scroll, doc) = Self.makeVerticalScroll(); view = scroll
        doc.embed(sections, insets: .init(top: 18, left: 24, bottom: 24, right: 24))
    }
    func addCard(_ title: String? = nil, footer: String? = nil) -> SettingsCardView {
        let card = SettingsCardView(); addSection(title, content: card, footer: footer); return card
    }
    @discardableResult
    func addSection(_ title: String? = nil, content: NSView, footer: String? = nil) -> NSTextField? {
        let group = NSStackView.make(.vertical, spacing: 6)
        if let title, !title.isEmpty {
            group.addArrangedSubview(NSTextField.makeLabel(title, size: 13, weight: .semibold).wrapped(insets: .init(top: 0, left: 2, bottom: 2, right: 0)))
        }
        group.addFullWidth(content)
        let field = footer.map { text -> NSTextField in
            let label = NSTextField.wrapping(text, size: 11.5, color: .secondaryLabelColor)
            let box = label.wrapped(insets: .init(top: 2, left: 4, bottom: 0, right: 4))
            box.isHidden = text.isEmpty; group.addFullWidth(box); return label
        }
        sections.addFullWidth(group); return field
    }
    func scrollToTop() { view.contentView.scroll(to: .zero); view.reflectScrolledClipView(view.contentView) }
}
