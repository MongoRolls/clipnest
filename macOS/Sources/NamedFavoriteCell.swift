import AppKit

final class NamedFavoriteCell: SelectableRowCell {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("named-favorite")
    private let name = NSTextField.makeLabel(size: 14, weight: .semibold, lines: 1)
    private let summary = NSTextField.makeLabel(size: 12, color: .secondaryLabelColor, lines: 1, lineBreak: .byTruncatingMiddle)
    private let image = NSImageView()

    override init(frame: NSRect, reuseIdentifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: frame, reuseIdentifier: reuseIdentifier)
        let labels = NSStackView.make(.vertical, spacing: 2)
        for field in [name, summary] {
            field.cell?.usesSingleLineMode = true
            field.compressLow()
            labels.addFullWidth(field)
        }
        image.imageScaling = .scaleProportionallyUpOrDown
        image.fixSize(width: 54, height: HistoryLayout.imageHeight)
        let row = NSStackView.make(spacing: 8, views: [image, labels])
        add(row)
        row.pinCenterY(to: self)
        row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: HistoryLayout.rowInset).isActive = true
        row.trailingAnchor.constraint(equalTo: shortcut.leadingAnchor, constant: -6).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(name: String, entry: Entry, summary: String) {
        self.name.stringValue = name
        self.summary.stringValue = summary
        image.image = entry.thumbnail.map { NSImage(cgImage: $0, size: .zero) }
        image.isHidden = image.image == nil
        setAccessibilityLabel([name, summary, entry.sourceAppBundleID.map(AppMetadataCache.shared.displayName(for:))].compactMap { $0 }.joined(separator: " · "))
        refreshSelectionColors()
    }

    override func refreshSelectionColors() {
        let selected = backgroundStyle == .emphasized
        name.textColor = selected ? SelectionPalette.foreground(in: effectiveAppearance) : .labelColor
        summary.textColor = selected ? SelectionPalette.secondaryForeground(in: effectiveAppearance) : .secondaryLabelColor
        shortcut.textColor = summary.textColor
    }
}
