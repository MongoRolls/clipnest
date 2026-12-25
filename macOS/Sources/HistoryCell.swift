import AppKit

final class ColorSwatchView: PassthroughView {
    static let side: CGFloat = 14
    private static let checkerDark = NSColor(white: 0.72, alpha: 1)
    var color: NSColor? { didSet { if color != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        guard let color else { return }
        let px = pixelWidth, r = bounds.insetBy(dx: px / 2, dy: px / 2)
        guard !r.isEmpty else { return }
        let p = NSBezierPath(round: r, 4)
        NSGraphicsContext.saveGraphicsState(); p.addClip()
        if color.alphaComponent < 1 {
            NSColor.white.setFill(); r.fill(); Self.checkerDark.setFill()
            for y in 0..<4 { for x in 0..<4 where (x + y).isMultiple(of: 2) { NSRect(x: x * 4, y: y * 4, width: 4, height: 4).fill() } }
        }
        color.setFill(); p.fill(); NSGraphicsContext.restoreGraphicsState()
        NSColor.labelColor.withAlphaComponent(0.34).setStroke(); p.lineWidth = px; p.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); if color != nil { needsDisplay = true } }
}

final class HistoryCell: SelectableRowCell {
    private typealias Attrs = [NSAttributedString.Key: Any]
    static let textReuseIdentifier = NSUserInterfaceItemIdentifier("history-text-cell")
    static let imageReuseIdentifier = NSUserInterfaceItemIdentifier("history-image-cell")
    static let reuseIdentifier = textReuseIdentifier
    private static let ul = NSUnderlineStyle.single.rawValue
    private static let lf = NSFont.systemFont(ofSize: 14), lb = NSFont.systemFont(ofSize: 14, weight: .semibold)
    private static let of = NSFont.systemFont(ofSize: 12), ob = NSFont.systemFont(ofSize: 12, weight: .semibold)
    // 启动期预分配 4 态属性表，消除滚动期字典构造。
    private static let hlColors = [0.20, 0.30, 0.36, 0.46].map { a in NSColor(name: nil) { _ in NSColor.controlAccentColor.withAlphaComponent(a) } }
    private static let lBase: Attrs = [.font: lf, .foregroundColor: NSColor.labelColor]
    private static let oBase: Attrs = [.font: of, .foregroundColor: NSColor.secondaryLabelColor]
    private static let lMatch = makeTables(lb), oMatch = makeTables(ob, fg: .labelColor)

    private static func makeTables(_ font: NSFont, fg: NSColor? = nil) -> [Attrs] {
        hlColors.enumerated().map { i, c in
            var a: Attrs = [.backgroundColor: c, .font: font]
            if let fg { a[.foregroundColor] = fg }; if i >= 2 { a[.underlineStyle] = ul }
            return a
        }
    }

    private let label = NSTextField.makeLabel(size: 14, lines: 1, lineBreak: .byTruncatingMiddle)
    private let ocrLabel = NSTextField.makeLabel(size: 12, lines: 2, wrapping: true)
    private let thumb = NSImageView(), swatch = ColorSwatchView(), star = NSImageView.symbol("star.fill", pointSize: 11)
    private var labelLead, thumbW, starW, starGap, labelTrail: NSLayoutConstraint!
    private var previewText = "", highlights: [NSRange] = [], hasHighlights = false
    private var ocrSnippet: EntryPresentation.OCRSnippet?, currentThumb: CGImage?, currentColor: ClipboardColor?
    private var info: (kind: String, preview: String, app: String?, fav: Bool)?

    convenience init(frame: NSRect) { self.init(frame: frame, reuseIdentifier: Self.textReuseIdentifier) }

    override init(frame: NSRect, reuseIdentifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: frame, reuseIdentifier: reuseIdentifier)
        let l = label, o = ocrLabel, t = thumb, sw = swatch, st = star, ins = HistoryLayout.rowInset
        l.cell?.usesSingleLineMode = true; l.compressLow(); o.cell?.truncatesLastVisibleLine = true; o.compressLow()
        (t.imageScaling, t.imageAlignment, st.toolTip) = (.scaleProportionallyDown, .alignLeft, L("已收藏"))
        for v in [o, st, sw] { v.isHidden = true }
        add(l, o, t, sw, st); t.fixSize(height: HistoryLayout.imageHeight); sw.fixSize(width: ColorSwatchView.side, height: ColorSwatchView.side); st.fixSize(height: 12)
        for v in [l, t, o, sw, st] { v.pinCenterY(to: self) }
        labelLead = l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ins)
        thumbW = t.widthAnchor.constraint(equalToConstant: 180); thumbW.priority = .defaultHigh
        labelTrail = l.trailingAnchor.constraint(equalTo: st.leadingAnchor)
        starW = st.widthAnchor.constraint(equalToConstant: 0); starGap = st.trailingAnchor.constraint(equalTo: shortcut.leadingAnchor)
        NSLayoutConstraint.activate([
            labelLead, labelTrail, thumbW, starW, starGap, sw.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ins),
            t.leadingAnchor.constraint(equalTo: l.leadingAnchor), t.trailingAnchor.constraint(lessThanOrEqualTo: l.trailingAnchor),
            o.leadingAnchor.constraint(equalTo: t.trailingAnchor, constant: 10), o.trailingAnchor.constraint(equalTo: l.trailingAnchor, constant: -8),
            o.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 4), o.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -4)
        ])
        textField = l
    }
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityLabel() -> String? {
        guard let i = info else { return super.accessibilityLabel() }
        let s = i.fav ? L("%@：%@，已收藏", i.kind, i.preview) : L("%@：%@", i.kind, i.preview)
        return [s, i.app.map(AppMetadataCache.shared.displayName(for:))].compactMap { $0 }.joined(separator: " · ")
    }
    override func refreshSelectionColors() { updateColors() }

    private func updateColors(forceLabel: Bool = false, forceOCR: Bool = false) {
        let s = pollSelectionState(), pal = SelectionPalette.self
        let changed = s.selectionChanged || s.appearanceChanged || s.paletteChanged
        guard changed || forceLabel || forceOCR else { return }
        let app = effectiveAppearance, fg = pal.foreground(in: app)
        if s.selectionChanged || (s.selected && (s.appearanceChanged || s.paletteChanged)) {
            label.textColor = s.selected ? fg : .labelColor
            shortcut.textColor = s.selected ? pal.secondaryForeground(in: app) : .secondaryLabelColor
            star.contentTintColor = s.selected ? pal.tertiaryForeground(in: app) : .systemOrange
        }
        let doL = !highlights.isEmpty && !label.isHidden && (changed || forceLabel)
        let doO = ocrSnippet != nil && !ocrLabel.isHidden && (changed || forceOCR)
        guard doL || doO else { return }
        let idx = (pal.increaseContrast ? 2 : 0) + (s.dark ? 1 : 0)
        let selBg = s.selected ? pal.selectedHighlightBackground(in: app) : nil
        func apply(_ f: NSTextField, _ text: String, _ ranges: [NSRange], ocr: Bool) {
            let base: Attrs = selBg != nil ? [.font: ocr ? Self.of : Self.lf, .foregroundColor: ocr ? pal.tertiaryForeground(in: app) : fg] : (ocr ? Self.oBase : Self.lBase)
            let match: Attrs = selBg.map { [.backgroundColor: $0, .font: ocr ? Self.ob : Self.lb, .foregroundColor: fg, .underlineStyle: Self.ul] } ?? (ocr ? Self.oMatch[idx] : Self.lMatch[idx])
            let attr = NSMutableAttributedString(string: text, attributes: base), n = attr.length
            for r in ranges where r.location >= 0 && NSMaxRange(r) <= n { attr.addAttributes(match, range: r) }
            f.attributedStringValue = attr
        }
        if doL { apply(label, previewText, highlights, ocr: false); hasHighlights = true }
        if let sn = ocrSnippet, doO { apply(ocrLabel, sn.text, sn.highlights, ocr: true) }
    }

    func configure(entry: Entry, row: Int, isFavorite: Bool, inFavoritesList: Bool = false,
                   numberShortcut: HistoryShortcut, highlightRanges: [NSRange] = [], ocrSnippet: EntryPresentation.OCRSnippet? = nil) {
        let l = label, o = ocrLabel, pv = entry.preview, nextThumb = entry.thumbnail, hasImg = nextThumb != nil
        if currentThumb !== nextThumb { currentThumb = nextThumb; thumb.image = nextThumb.map { NSImage(cgImage: $0, size: .zero) } }
        let pvChanged = previewText != pv, hlChanged = highlights != highlightRanges
        (previewText, highlights) = (pv, highlightRanges)
        let nextSn = hasImg ? ocrSnippet : nil, snChanged = self.ocrSnippet != nextSn
        self.ocrSnippet = nextSn

        setIfChanged(&l.isHidden, hasImg)
        if (highlightRanges.isEmpty || hasImg) && (hasHighlights || l.stringValue != pv) { l.stringValue = pv; hasHighlights = false }
        setIfChanged(&thumb.isHidden, !hasImg)
        let hideOCR = nextSn == nil; setIfChanged(&o.isHidden, hideOCR)
        if hideOCR && !o.stringValue.isEmpty { o.stringValue = "" }
        setIfChanged(&thumbW.constant, nextThumb.map { min(hideOCR ? 200 : 108, max(1, HistoryLayout.imageHeight * CGFloat($0.width) / max(1, CGFloat($0.height)))) } ?? 0)

        if currentColor != entry.colorPreview { currentColor = entry.colorPreview; swatch.color = entry.colorPreview?.nsColor }
        if setIfChanged(&swatch.isHidden, currentColor == nil) { labelLead.constant = HistoryLayout.rowInset + (swatch.isHidden ? 0 : ColorSwatchView.side + 6) }
        let hideStar = !(isFavorite && !inFavoritesList)
        if setIfChanged(&star.isHidden, hideStar) { (starW.constant, labelTrail.constant, starGap.constant) = hideStar ? (0, 0, 0) : (12, -6, -3) }
        setIfChanged(&shortcut.stringValue, numberShortcut.label(for: row))
        updateColors(forceLabel: !highlights.isEmpty && !hasImg && (pvChanged || hlChanged || !hasHighlights), forceOCR: !hideOCR && snChanged)
        info = (entry.content.label, pv, entry.sourceAppBundleID, isFavorite)
    }
}
