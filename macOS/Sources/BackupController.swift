import AppKit
import UniformTypeIdentifiers

enum BackupOperation {
    case export(BackupPreferences, includeHistory: Bool)
    case `import`
}

/// 只迁移可在另一台 Mac 上直接应用的偏好。新增字段保留可选语义，旧包缺失时沿用本机值。
struct BackupPreferences: Codable {
    var appearance: String?, language: String?, directPaste: Bool?, plainText: Bool?, imageOCR: Bool?
    var paused: Bool?, ignoreRemote: Bool?, ignoredApps: Set<String>?, intensity: Int?, windowPrivacy: Bool?

    @MainActor init(_ settings: AppSettings) {
        appearance = settings.appearance.rawValue
        language = settings.language.rawValue
        directPaste = settings.directPaste
        plainText = settings.plainTextByDefault
        imageOCR = settings.imageOCR
        paused = settings.paused
        ignoreRemote = settings.ignoreRemoteClipboard
        ignoredApps = settings.ignoredBundleIDs
        intensity = settings.backgroundIntensity
        windowPrivacy = settings.windowPrivacy
    }

    static func decode(_ data: Data) throws -> Self {
        let value = try PropertyListDecoder().decode(Self.self, from: data)
        guard value.appearance.map({ PanelAppearance(rawValue: $0) != nil }) != false,
              value.language.map({ AppLanguage(rawValue: $0) != nil }) != false,
              value.intensity.map({ (5...30).contains($0) }) != false else {
            throw AppError(L("备份中的偏好无效。"), code: .validation)
        }
        return value
    }

    @MainActor func apply(to settings: AppSettings) {
        if let appearance, let value = PanelAppearance(rawValue: appearance) { settings.appearance = value }
        if let directPaste { settings.directPaste = directPaste }
        if let plainText { settings.plainTextByDefault = plainText }
        if let imageOCR { settings.imageOCR = imageOCR }
        if let ignoreRemote { settings.ignoreRemoteClipboard = ignoreRemote }
        if let ignoredApps { settings.ignoredBundleIDs = ignoredApps }
        if let intensity { settings.backgroundIntensity = intensity }
        if let windowPrivacy { settings.windowPrivacy = windowPrivacy }
        if let paused { settings.paused = paused }
        if let language, let value = AppLanguage(rawValue: language) { settings.language = value }
    }
}

@MainActor
final class BackupController {
    private let settings: AppSettings, service: HistoryService
    private var cancellation: CancellationToken?

    init(settings: AppSettings, service: HistoryService) { (self.settings, self.service) = (settings, service) }
    func cancel() { cancellation?.cancel() }

    func present(in window: NSWindow, exporting: Bool) {
        let panel: NSSavePanel
        if exporting {
            panel = NSSavePanel()
            panel.nameFieldStringValue = "ClipNest.clipnestbackup"
        } else {
            let open = NSOpenPanel()
            open.canChooseDirectories = false
            open.allowsMultipleSelection = false
            panel = open
        }
        panel.allowedContentTypes = [UTType(filenameExtension: "clipnestbackup") ?? .data]
        panel.beginSheetModal(for: window) { [weak self, weak window] response in
            guard response == .OK, let self, let window, let url = panel.url else { return }
            self.askPassword(in: window, url: url, exporting: exporting)
        }
    }

    private func askPassword(in window: NSWindow, url: URL, exporting: Bool) {
        let alert = NSAlert()
        alert.messageText = exporting ? L("导出加密备份") : L("导入加密备份")
        alert.informativeText = exporting ? L("请妥善保存口令，丢失后无法恢复备份。") : L("已有收藏会保留，普通历史只补入剩余容量。")
        let password = NSSecureTextField(), confirmation = NSSecureTextField()
        password.placeholderString = L("备份口令")
        password.setAccessibilityLabel(L("备份口令"))
        confirmation.placeholderString = L("再次输入口令")
        confirmation.setAccessibilityLabel(L("再次输入口令"))
        let option = NSButton(checkboxWithTitle: exporting ? L("包含普通历史") : L("同时恢复可迁移偏好"), target: nil, action: nil)
        let views: [NSView] = exporting ? [password, confirmation, option] : [password, option]
        let fields = NSStackView.make(.vertical, alignment: .leading, spacing: 8, views: views)
        fields.frame.size = NSSize(width: 300, height: exporting ? 88 : 60)
        password.fixSize(width: 300)
        if exporting { confirmation.fixSize(width: 300) }
        alert.accessoryView = fields
        alert.addButton(withTitle: exporting ? L("导出") : L("导入"))
        alert.addButton(withTitle: L("取消"))
        alert.window.initialFirstResponder = password
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let secret = password.stringValue
            guard !secret.isEmpty, secret.utf8.count <= 1024, !exporting || secret == confirmation.stringValue else {
                return self.show(L("请输入有效且一致的备份口令。"), in: window)
            }
            self.transfer(url: url, password: secret, exporting: exporting, option: option.state == .on, in: window)
        }
    }

    private func transfer(url: URL, password: String, exporting: Bool, option: Bool, in window: NSWindow) {
        let progress = NSAlert(), token = CancellationToken(), prefs = BackupPreferences(settings)
        progress.messageText = exporting ? L("正在导出备份…") : L("正在导入备份…")
        progress.addButton(withTitle: L("取消"))
        func finish(_ message: String?) {
            cancellation = nil
            if window.attachedSheet === progress.window { window.endSheet(progress.window, returnCode: .abort) }
            if let message, window.isVisible { show(message, in: window) }
        }
        let operation: BackupOperation = exporting ? .export(prefs, includeHistory: option) : .import
        let accepted = service.transferBackup(operation, at: url, password: password, token: token) { [settings] result in
            switch result {
            case .success(let imported):
                finish(exporting ? L("备份已导出。") : L("备份已导入。"))
                if option { imported?.apply(to: settings) }
            case .failure(let error):
                finish(error is CancellationError ? nil : error.localizedDescription)
            }
        }
        guard accepted else { return show(L("历史记录尚未就绪，请稍后再试。"), in: window) }
        cancellation = token
        progress.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { token.cancel() }
        }
    }

    private func show(_ message: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window)
    }
}
