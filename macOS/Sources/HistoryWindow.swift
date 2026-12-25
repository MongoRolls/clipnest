import AppKit

extension NSEdgeInsets { init(v: CGFloat = 0, h: CGFloat = 0) { self.init(top: v, left: h, bottom: v, right: h) } }
extension NSBezierPath { convenience init(round r: NSRect, _ radius: CGFloat) { self.init(roundedRect: r, xRadius: radius, yRadius: radius) } }
extension NSImage { static func symbol(_ name: String, desc: String? = nil) -> NSImage? { NSImage(systemSymbolName: name, accessibilityDescription: desc) } }

extension NSView {
    func roundLayer(radius: CGFloat, curve: CALayerCornerCurve = .continuous, background: CGColor? = nil) {
        wantsLayer = true; guard let l = layer else { return }
        l.cornerRadius = radius; l.cornerCurve = curve; l.masksToBounds = true
        if let background { l.backgroundColor = background }
    }
    func pinX(to p: NSView, inset: CGFloat = 0) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([leadingAnchor.constraint(equalTo: p.leadingAnchor, constant: inset),
                                     trailingAnchor.constraint(equalTo: p.trailingAnchor, constant: -inset)])
    }
    func pinCenterY(to p: NSView) { translatesAutoresizingMaskIntoConstraints = false; centerYAnchor.constraint(equalTo: p.centerYAnchor).isActive = true }
    @discardableResult
    func pinColumn(_ head: NSView, _ body: NSView, insetX: CGFloat = 0, top: CGFloat = 0, gap: CGFloat = 0, bottom: CGFloat = 0) -> NSLayoutConstraint {
        add(head, body); head.pinX(to: self, inset: insetX); body.pinX(to: self, inset: insetX)
        let tail = body.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottom)
        NSLayoutConstraint.activate([head.topAnchor.constraint(equalTo: topAnchor, constant: top),
                                     body.topAnchor.constraint(equalTo: head.bottomAnchor, constant: gap), tail])
        return tail
    }
    func compressLow() { setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
    func hugRequired() { setContentHuggingPriority(.required, for: .horizontal) }
    func setA11yLabel(_ text: String) { if accessibilityLabel() != text { setAccessibilityLabel(text) } }
}

extension NSTableView {
    func reuse<T: NSView>(_ id: NSUserInterfaceItemIdentifier, make: () -> T) -> T {
        if let v = makeView(withIdentifier: id, owner: nil) as? T { return v }
        let v = make(); v.identifier = id; return v
    }
}

final class HistorySurface: NSView {
    private struct RenderKey: Equatable { let id: ObjectIdentifier, w: Int, h: Int, dark: Bool, fraction: CGFloat }

    override var allowsVibrancy: Bool { false }
    // 屏幕渲染直接绑定 layer.contents，无背景图时零软件背板。
    override var wantsUpdateLayer: Bool { true }
    private var bg: NSImage?, fraction: CGFloat = 0, cachedKey: RenderKey?, cachedRender: CGImage?
    private var scale: CGFloat { max(1, window?.backingScaleFactor ?? 1) }
    private var validBg: NSImage? { bg.flatMap { !bounds.isEmpty && $0.size.width > 0 && $0.size.height > 0 ? $0 : nil } }

    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layerContentsRedrawPolicy = .onSetNeedsDisplay }
    required init?(coder: NSCoder) { fatalError() }

    func setBackground(_ image: NSImage?, intensity: Int) {
        let v = CGFloat(intensity) / 100
        guard bg !== image || fraction != v else { return }
        (bg, fraction) = (image, v); clearRenderCache(); needsDisplay = true
    }
    func clearRenderCache() { (cachedKey, cachedRender) = (nil, nil); layer?.contents = nil; redrawBg() }

    override func updateLayer() {
        guard let l = layer else { return }
        guard let img = validBg else { l.contents = nil; return }
        l.contentsScale = scale; l.contentsGravity = .resize; l.contents = render(img)
    }

    // 供 cacheDisplay 离屏绘制回退。
    override func draw(_ dirtyRect: NSRect) {
        guard let img = validBg else { return }
        if let ctx = NSGraphicsContext.current?.cgContext, let cg = render(img) {
            ctx.saveGState(); ctx.interpolationQuality = .none; ctx.draw(cg, in: bounds); ctx.restoreGState()
        } else { drawBg(img, in: bounds, dark: usesDarkAppearance) }
    }

    private func render(_ img: NSImage) -> CGImage? {
        let s = scale, w = Int((bounds.width * s).rounded()), h = Int((bounds.height * s).rounded())
        guard w > 0, h > 0 else { return nil }
        let dark = usesDarkAppearance, key = RenderKey(id: ObjectIdentifier(img), w: w, h: h, dark: dark, fraction: fraction)
        if cachedKey == key, let cachedRender { return cachedRender }
        let out: CGImage? = autoreleasepool {
            guard let sp = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sp,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            ctx.scaleBy(x: CGFloat(w) / bounds.width, y: CGFloat(h) / bounds.height)
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            drawBg(img, in: NSRect(origin: .zero, size: bounds.size), dark: dark)
            NSGraphicsContext.restoreGraphicsState()
            return ctx.makeImage()
        }
        (cachedKey, cachedRender) = (out == nil ? nil : key, out); return out
    }

    private func drawBg(_ img: NSImage, in r: NSRect, dark: Bool) {
        let c: CGFloat = dark ? 0.12 : 0.96
        NSColor(srgbRed: c, green: c, blue: c + 0.01, alpha: 1).setFill(); r.fill()
        let k = max(r.width / img.size.width, r.height / img.size.height), w = r.width / k, h = r.height / k
        img.draw(in: r, from: NSRect(x: (img.size.width - w) / 2, y: (img.size.height - h) / 2, width: w, height: h),
                 operation: .sourceOver, fraction: fraction, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }

    private func redrawBg() { if bg != nil { needsDisplay = true } }
    override func setFrameSize(_ size: NSSize) { let c = frame.size != size; super.setFrameSize(size); if c { redrawBg() } }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); redrawBg() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); redrawBg() }
}

extension NSVisualEffectView {
    // 拉伸遮罩同步裁切材质与阴影。
    func applyRoundedMask(radius: CGFloat) {
        let mask = NSImage(size: NSSize(width: radius * 2 + 1, height: radius * 2 + 1), flipped: false) { r in
            NSColor.black.setFill(); NSBezierPath(round: r, radius).fill(); return true
        }
        mask.capInsets = NSEdgeInsets(v: radius, h: radius); mask.resizingMode = .stretch; maskImage = mask
        roundLayer(radius: radius, curve: .circular)
    }
}

extension NSWindow {
    // 组合输入期间让编辑器处理候选窗按键。
    var isComposingText: Bool { (firstResponder as? NSTextView)?.hasMarkedText() == true }

    // 安装玻璃（macOS 26+）或磨砂（macOS 13–15）底材，内容视图独立叠放其上。
    @discardableResult
    func installMaterialSurface(cornerRadius: CGFloat, content: NSView) -> NSView {
        if #available(macOS 26.0, *) {
            let box = NSView(), glass = NSGlassEffectView()
            (glass.style, glass.cornerRadius) = (.regular, cornerRadius)
            box.embed(glass); box.embed(content); box.roundLayer(radius: cornerRadius)
            contentView = box; return box
        }
        let m = NSVisualEffectView()
        (m.material, m.blendingMode, m.state) = (.popover, .behindWindow, .active)
        contentView = m; m.applyRoundedMask(radius: cornerRadius); invalidateShadow(); m.embed(content)
        return m
    }
}

final class HistoryWindow: NSPanel {
    var keyAction: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    func applyAppearance(_ value: PanelAppearance) { appearance = value.nsAppearance }
    func installSurface() -> HistorySurface { let s = HistorySurface(); installMaterialSurface(cornerRadius: HistoryLayout.cornerRadius, content: s); return s }
    func applyRoundedCorners() { guard let m = contentView as? NSVisualEffectView else { return }; m.applyRoundedMask(radius: HistoryLayout.cornerRadius); invalidateShadow() }
    override func sendEvent(_ e: NSEvent) {
        if e.type == .keyDown, !isComposingText, keyAction?(e) == true { return }
        super.sendEvent(e)
    }
}
