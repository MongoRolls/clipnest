import AppKit
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
private final class ControlAction: NSObject {
    private let run: (NSControl) -> Void
    init(_ run: @escaping (NSControl) -> Void) { self.run = run }
    @objc func fire(_ sender: NSControl) { run(sender) }
}

@MainActor
final class SettingsPanes {
    static let digitFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
    let settings: AppSettings
    private let background: PanelBackgroundStore
    let paths: AppPaths
    let actions: SettingsActions
    private var pages: [SettingsPane: SettingsPage] = [:], refreshers: [SettingsPane: [() -> Void]] = [:]
    private var activePane: SettingsPane?, bindings: [ControlAction] = []
    var sizeRequest = RequestGuard()
    var onCancelRecording: (() -> Void)?
    private var cancelClickerRecording: (() -> Void)?
    var onRefreshHistory: (() -> Void)?

    init(settings: AppSettings, background: PanelBackgroundStore, directory: URL, actions: SettingsActions) {
        (self.settings, self.background, paths, self.actions) = (settings, background, AppPaths(directory: directory), actions)
    }

    func onRefresh(_ task: @escaping () -> Void) { if let p = activePane { refreshers[p, default: []].append(task) } }
    @discardableResult
    private func bind<C: NSControl>(_ c: C, _ onAction: @escaping (C) -> Void) -> C {
        let box = ControlAction { if let typed = $0 as? C { onAction(typed) } }
        bindings.append(box); (c.target, c.action) = (box, #selector(ControlAction.fire))
        return c
    }
    func button(_ title: String, label: String? = nil, _ onClick: @escaping (NSButton) -> Void) -> NSButton {
        bind(NSButton.rounded(title, accessibilityLabel: label ?? (title.isEmpty ? nil : title)), onClick)
    }
    private func openButton(_ title: String = L("前往设置…"), label: String? = nil, _ open: @escaping () throws -> Void) -> NSButton {
        button(title, label: label) { [actions] _ in do { try open() } catch { actions.report(L("无法打开系统设置"), error) } }
    }
    func revealButton() -> NSButton {
        button(L("在访达中显示")) { [paths] _ in NSWorkspace.shared.activateFileViewerSelecting([paths.directory]) }
    }
    func toggle(_ label: String, _ onChange: @escaping (Bool) -> Void) -> NSSwitch {
        let sw = NSSwitch(); sw.controlSize = .small; sw.setAccessibilityLabel(label)
        return bind(sw) { onChange($0.state == .on) }
    }
    func addToggle(_ card: SettingsCardView, _ title: String, icon: String? = nil, subtitle: String,
                           _ kp: ReferenceWritableKeyPath<AppSettings, Bool>, before: NSView? = nil) {
        let sw = toggle(title) { [settings] in settings[keyPath: kp] = $0 }
        onRefresh { [settings] in setIfChanged(&sw.state, settings[keyPath: kp] ? .on : .off) }
        card.addRow(SettingsRowView(title, icon: icon, subtitle: subtitle, trailing: before.map { [$0, sw] } ?? [sw]))
    }
    func popup(_ titles: [String], label: String, _ onSelect: @escaping (NSPopUpButton) -> Void) -> NSPopUpButton {
        let p = NSPopUpButton(); p.addItems(withTitles: titles); p.setAccessibilityLabel(label)
        return bind(p, onSelect)
    }
    func addChoice<V: CaseIterable & Equatable>(_ card: SettingsCardView, _ title: String, label: String? = nil,
                                                        subtitle: String? = nil, _ get: KeyPath<AppSettings, V>,
                                                        option: (V) -> String, set: @escaping (V) -> Void) {
        let cases = Array(V.allCases)
        let p = popup(cases.map(option), label: label ?? title) { if cases.indices.contains($0.indexOfSelectedItem) { set(cases[$0.indexOfSelectedItem]) } }
        onRefresh { [settings] in if let i = cases.firstIndex(of: settings[keyPath: get]), p.indexOfSelectedItem != i { p.selectItem(at: i) } }
        card.addRow(title, subtitle: subtitle, p)
    }

    func cancelRecording() { onCancelRecording?(); cancelClickerRecording?() }
    func refreshHistoryState() { onRefreshHistory?() }

    func page(for pane: SettingsPane) -> SettingsPage {
        if let p = pages[pane] { return p }
        let p = SettingsPage(); activePane = pane
        switch pane {
        case .general: buildGeneral(p)
        case .keyboard: buildKeyboard(p)
        case .clicker: buildClicker(p)
        case .keepAwake: buildKeepAwake(p)
        case .history: buildHistory(p)
        case .permissions: buildPermissions(p)
        case .about: buildAbout(p)
        }
        activePane = nil; pages[pane] = p; return p
    }
    func refresh(_ pane: SettingsPane) {
        sizeRequest.invalidate()
        if pane != .keyboard { onCancelRecording?() }
        if pane != .clicker { cancelClickerRecording?() }
        refreshValues(pane)
    }

    func refreshValues(_ pane: SettingsPane) { refreshers[pane]?.forEach { $0() } }

    private func buildClicker(_ page: SettingsPage) {
        let card = SettingsCardView()
        let footer = page.addSection(L("连点器"), content: card, footer: "")
        footer?.textColor = .systemRed
        let showError: (Error?) -> Void = { [actions, weak footer] error in
            if let error { actions.report(L("连点器"), error) }
            footer?.stringValue = error?.localizedDescription ?? ""
            footer?.superview?.isHidden = error == nil
        }
        let save: ((inout ClickerSettings) -> Void) -> Void = { [weak self, settings] edit in
            do { try settings.updateClicker(edit); showError(nil) }
            catch { self?.refresh(.clicker); showError(error) }
        }
        let masterTitle = L("连点器总开关")
        let master = toggle(masterTitle) { value in save { $0.unlocked = value } }
        card.addRow(masterTitle, subtitle: L("仅本次运行有效。开启后可从菜单栏启动，关闭立即停止。"), master)
        let title = L("启用连点快捷键")
        let enabled = toggle(title) { value in save { $0.enabled = value } }
        card.addRow(title, subtitle: L("跟随鼠标连续点击左键。切换应用时自动停止。"), enabled)
        let rate = NSTextField(labelWithString: "")
        rate.font = Self.digitFont
        let stepper = bind(NSStepper()) { sender in save { $0.rate = sender.integerValue } }
        stepper.minValue = Double(ClickerSettings.rates.lowerBound)
        stepper.maxValue = Double(ClickerSettings.rates.upperBound)
        stepper.valueWraps = false
        stepper.setAccessibilityLabel(L("点击频率"))
        card.addRow(L("点击频率"), rate, stepper)
        let label = L("启动 / 停止快捷键")
        let recorder = ShortcutRecorder(shortcut: settings.keyboard.clicker.shortcut, label: label, allowsClear: true)
        recorder.onBegin = { [actions] in showError(nil); try actions.suspendShortcut() }
        recorder.onEnd = actions.resumeShortcut
        recorder.onError = showError
        recorder.onCommit = { [settings] key in try settings.updateClicker { $0.shortcut = key }; showError(nil) }
        recorder.addRow(to: card, title: label, subtitle: L("例如 ⌃⌥A 或 F6。连点时按 Esc 停止。"))
        let help = page.addCard()
        help.addRow(L("辅助功能"), subtitle: L("连点需要辅助功能权限。"), openButton { try SystemAccess.requestAccessibility() })
        onRefresh { [settings] in
            let config = settings.keyboard.clicker
            master.state = config.unlocked ? .on : .off
            enabled.isEnabled = config.unlocked
            enabled.state = config.shortcutEnabled ? .on : .off
            rate.stringValue = L("%ld 次/秒", config.rate)
            stepper.integerValue = config.rate
            recorder.shortcut = config.shortcut
            help.isHidden = SystemAccess.accessibilityGranted
        }
        cancelClickerRecording = { [weak recorder] in recorder?.cancelRecording(); showError(nil) }
        showError(nil)
    }

    private func buildGeneral(_ page: SettingsPage) {
        let loginTitle = L("登录时自动启动 ClipNest")
        let login = toggle(loginTitle) { [weak self, actions] on in
            do { try SystemAccess.setLoginEnabled(on) } catch { actions.report(L("无法更改登录项"), error) }
            self?.refresh(.general)
        }
        let basic = page.addCard(L("基本"))
        addChoice(basic, L("语言"), label: L("界面语言"), subtitle: L("系统菜单等文字会在下次启动时更新。"),
                  \.language, option: \.title) { [settings] in settings.language = $0 }
        basic.addRow(loginTitle, subtitle: L("控制 ClipNest 是否随登录启动。"), login)
        let approval = basic.addRow(L("需要批准"), subtitle: L("需要在系统设置中批准此登录项。"),
                                    openButton(label: L("打开登录项设置"), SystemAccess.openLoginSettings))
        approval.isHidden = true
        let look = page.addCard(L("外观"))
        addChoice(look, L("面板外观"), subtitle: L("历史、收藏、详情预览与文本贴图均遵循此设置。"),
                  \.appearance, option: \.title) { [settings] in settings.appearance = $0 }
        addBackgroundRows(to: look)
        let grantPaste = openButton(L("前往授权…"), SystemAccess.requestAccessibility)
        let selection = page.addCard(L("选中记录"))
        addToggle(selection, L("直接粘贴到当前应用"), subtitle: L("直接粘贴需要辅助功能权限。"), \.directPaste, before: grantPaste)
        addToggle(selection, L("窗口隐私模式"), subtitle: L("限制支持窗口共享属性的捕捉工具读取面板和贴图。部分录屏工具仍可捕捉。"), \.windowPrivacy)
        addToggle(selection, L("默认复制为纯文本"), subtitle: L("开启后文本记录默认只保留纯文本；按 Shift + 确认复制键可保留原格式。"), \.plainTextByDefault)
        onRefresh {
            let st = SystemAccess.loginStatus
            setIfChanged(&login.state, st == .enabled || st == .requiresApproval ? .on : .off)
            setIfChanged(&approval.isHidden, st != .requiresApproval)
            setIfChanged(&grantPaste.isHidden, SystemAccess.accessibilityGranted)
        }
    }

    private func addBackgroundRows(to card: SettingsCardView) {
        let store = background, report = actions.report
        let fallback = L("使用系统材质"), alphaTitle = L("图片不透明度"), importTitle = L("导入面板背景")
        let percent = NSTextField.makeLabel(color: .secondaryLabelColor, alignment: .right)
        percent.font = Self.digitFont; percent.fixSize(width: 36)
        let r = AppSettings.backgroundIntensities
        let slider = NSSlider(value: 0, minValue: Double(r.lowerBound), maxValue: Double(r.upperBound), target: nil, action: nil)
        slider.isContinuous = true; slider.fixSize(width: 136); slider.setAccessibilityLabel(alphaTitle)
        let syncPercent = { [settings] in
            let text = "\(settings.backgroundIntensity)%"
            setIfChanged(&percent.stringValue, text)
            if slider.accessibilityValueDescription() != text { slider.setAccessibilityValueDescription(text) }
        }
        bind(slider) { [settings] in settings.backgroundIntensity = Int($0.doubleValue.rounded()); syncPercent() }
        func warn(_ title: String, _ error: Error, in window: NSWindow?) {
            report(title, error)
            let a = NSAlert(); a.alertStyle = .warning; a.messageText = title; a.informativeText = error.localizedDescription
            if let window, window.isVisible { a.beginSheetModal(for: window) } else { a.runModal() }
        }
        let choose = button("") { btn in
            guard let window = btn.window else { return }
            let picker = NSOpenPanel(); picker.allowedContentTypes = [.png, .jpeg, .heic]
            picker.beginSheetModal(for: window) { [weak btn] resp in
                guard resp == .OK, let url = picker.url else { return }
                // 仅弱引用控件并值捕获 store/report，关窗后不滞留设置视图树也不误弹模态框。
                Task { @MainActor [weak btn] in
                    do { try await store.replace(with: url) } catch {
                        if let w = btn?.window, w.isVisible { warn(importTitle, error, in: w) } else { report(importTitle, error) }
                    }
                }
            }
        }
        let remove = button(L("移除")) { do { try store.remove() } catch { warn(L("移除面板背景"), error, in: $0.window) } }
        let imageRow = card.addRow(L("面板背景"), subtitle: fallback, choose, remove)
        let alphaRow = card.addRow(alphaTitle, slider, percent)
        onRefresh { [settings] in
            let err = store.loadError?.localizedDescription
            imageRow.setSubtitle(err ?? store.name ?? fallback, color: err == nil ? .secondaryLabelColor : .systemRed)
            imageRow.toolTip = err ?? store.name
            setIfChanged(&choose.title, store.name == nil ? L("选择图片…") : L("更换图片…"))
            for b in [choose, remove] { setIfChanged(&b.isEnabled, !store.importing) }
            setIfChanged(&remove.isHidden, store.name == nil && store.loadError == nil)
            setIfChanged(&alphaRow.isHidden, store.image == nil)
            setIfChanged(&slider.integerValue, settings.backgroundIntensity)
            syncPercent()
        }
    }



    private func buildPermissions(_ page: SettingsPage) {
        let clipBase = L("用于记录复制的内容。"), card = page.addCard(L("系统权限"))
        func row(_ title: String, _ icon: String, _ state: String, _ sub: String,
                 _ btn: String, _ open: @escaping () throws -> Void) -> (SettingsRowView, SettingsStatusBadgeView) {
            let b = SettingsStatusBadgeView(label: state)
            return (card.addRow(title, icon: icon, badge: b, subtitle: sub, openButton(label: btn, open)), b)
        }
        let (clipRow, clipBadge) = row(L("读取剪贴板"), "clipboard", L("读取剪贴板状态"), clipBase, L("打开隐私与安全性"), SystemAccess.openClipboardSettings)
        let (_, accessBadge) = row(L("辅助功能"), "hand.raised", L("辅助功能状态"), L("直接粘贴到当前应用时需要此权限。"), L("打开辅助功能设置"), SystemAccess.requestAccessibility)
        let (_, loginBadge) = row(L("登录项"), "power.circle", L("登录项状态"), L("控制 ClipNest 是否随登录启动。"), L("打开登录项设置"), SystemAccess.openLoginSettings)
        onRefresh {
            let clip = SystemAccess.clipboardStatus(), muted = NSColor.secondaryLabelColor
            let clipState: (String, NSColor) = switch clip {
            case .allowed: (L("始终允许"), .systemGreen)
            case .denied: (L("始终拒绝"), .systemRed)
            case .ask: (L("每次询问"), .systemOrange)
            case .systemDefault: (L("系统默认"), muted)
            case .notRequired: (L("无需授权"), .systemGreen)
            case .unknown: (L("未知"), muted)
            }
            clipBadge.show(clipState)
            clipRow.setSubtitle(clip == .ask ? clipBase + "\n" + L("为方便自动记录，可在系统设置中选择“始终允许”。") : clipBase)
            accessBadge.show(SystemAccess.accessibilityGranted ? (L("已授权"), .systemGreen) : (L("未授权"), .systemOrange))
            let loginState: (String, NSColor) = switch SystemAccess.loginStatus {
            case .enabled: (L("已启用"), .systemGreen)
            case .notRegistered: (L("未启用"), muted)
            case .requiresApproval: (L("需要批准"), .systemOrange)
            case .notFound: (L("找不到应用"), .systemRed)
            @unknown default: (L("未知"), muted)
            }
            loginBadge.show(loginState)
        }
    }

    private func buildAbout(_ page: SettingsPage) {
        let logURL = paths.errorLog, info = Bundle.main.infoDictionary
        let icon = NSImageView.icon(NSApp.applicationIconImage, size: 64)
        let ver = info?["CFBundleShortVersionString"] as? String ?? L("未知")
        let verText = "\(L("版本")) \(ver)" + ((info?["CFBundleVersion"] as? String).map { " (\($0))" } ?? "")
        let hero = NSStackView.make(.vertical, alignment: .centerX, spacing: 4, insets: .init(top: 10, left: 0, bottom: 6, right: 0), views: [
            icon, NSTextField.makeLabel("ClipNest", size: 18, weight: .semibold),
            NSTextField.makeLabel(verText, size: 12.5, color: .secondaryLabelColor),
            NSTextField.makeLabel(L("本地加密的 macOS 剪贴板历史工具"), size: 12, color: .tertiaryLabelColor)
        ])
        hero.setCustomSpacing(10, after: icon); page.addSection(content: hero)
        let logTitle = L("打开错误日志"), logNote = L("仅记录时间、操作名与错误代码，不记录剪贴板内容。")
        let openLog = button(logTitle) { [actions] _ in
            guard FileManager.default.fileExists(atPath: logURL.path) else { return }
            if !NSWorkspace.shared.open(logURL) { actions.report(logTitle, AppError(L("无法打开错误日志"))) }
        }
        let diag = page.addCard(L("诊断"))
        let logRow = diag.addRow(L("错误日志"), subtitle: logNote, openLog)
        diag.addRow(L("数据目录"), revealButton())
        onRefresh {
            let hasLog = FileManager.default.fileExists(atPath: logURL.path)
            setIfChanged(&openLog.isEnabled, hasLog)
            logRow.setSubtitle(hasLog ? logNote : L("目前没有错误日志。"))
        }
    }
}
