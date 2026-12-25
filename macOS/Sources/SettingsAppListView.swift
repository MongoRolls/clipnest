import AppKit
import UniformTypeIdentifiers

@MainActor
class SettingsAppListView: NSView {
    let card = SettingsCardView(), settings: AppSettings
    private let report: (String, Error) -> Void
    private let icons = NSCache<NSString, NSImage>()
    private static let removeImage = NSImage.symbol("xmark.circle.fill")
    private static let removeConfig = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)

    init(settings: AppSettings, report: @escaping (String, Error) -> Void) {
        self.settings = settings
        self.report = report
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        icons.countLimit = 128
        embed(card)
    }
    required init?(coder: NSCoder) { fatalError() }

    func icon(for id: String) -> NSImage {
        if let image = icons.object(forKey: id as NSString) { return image }
        let ws = NSWorkspace.shared
        let image = ws.urlForApplication(withBundleIdentifier: id).map { ws.icon(forFile: $0.path) } ?? ws.icon(for: .applicationBundle)
        icons.setObject(image, forKey: id as NSString)
        return image
    }

    func row(_ height: CGFloat, spacing: CGFloat = 0, _ leading: [NSView], _ trailing: [NSView] = []) -> NSStackView {
        let stack = NSStackView.make(.horizontal, spacing: spacing, insets: .init(h: 14))
        leading.forEach { stack.addView($0, in: .leading) }
        trailing.forEach { stack.addView($0, in: .trailing) }
        stack.fixSize(height: height)
        return stack
    }

    func addAppRow(id: String, name: String, controls: [NSView] = [], remove: @escaping () -> Void) {
        let field = NSTextField.makeLabel(name)
        field.setPriority(compress: .defaultLow)
        let button = SettingsHoverButton(onHover: { $0.contentTintColor = $0.hovered ? .secondaryLabelColor : .tertiaryLabelColor }, onClick: remove)
        (button.image, button.imagePosition, button.symbolConfiguration, button.contentTintColor) = (Self.removeImage, .imageOnly, Self.removeConfig, .tertiaryLabelColor)
        button.setAccessibilityLabel(L("移除 %@", name))
        button.fixSize(width: 22, height: 22)
        let item = row(46, spacing: 10, [NSImageView.icon(icon(for: id), size: 24), field], controls + [button])
        item.toolTip = id
        card.addRow(item)
    }

    func selectApps(label: String, apply: @escaping ([String]) -> Void) {
        guard let window else { return }
        let picker = NSOpenPanel()
        (picker.allowedContentTypes, picker.allowsMultipleSelection, picker.prompt) = ([.applicationBundle], true, L("添加"))
        picker.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first
        picker.beginSheetModal(for: window) { [report] response in
            guard response == .OK else { return }
            let ids = picker.urls.compactMap { url -> String? in
                guard let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty else {
                    report(label, AppError(L("无法读取应用标识")))
                    return nil
                }
                return id
            }
            apply(ids)
        }
    }
}
