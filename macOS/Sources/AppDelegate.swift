import AppKit
import Darwin
#if SWIFT_PACKAGE
@_exported import ClipNestCore
private var defaultLanguageResources: URL? { Bundle.module.resourceURL }
#else
private var defaultLanguageResources: URL? { Bundle.main.resourceURL }
#endif

typealias ErrorReporter = @MainActor (String, Error) -> Void

struct ErrorLog {
    let directory: URL

    func report(_ action: String, _ error: Error) {
        do { try append(action, error) } catch let logErr {
            let o = error as NSError, f = logErr as NSError
            NSLog("%@ %@ %ld; errors.log: %@ %ld", action, o.domain, o.code, f.domain, f.code)
        }
    }

    func append(_ action: String, _ error: Error) throws {
        let fs = FileManager.default, paths = AppPaths(directory: directory), url = paths.errorLog
        var info = stat()
        // 使用 lstat 检查常规文件大小，避免轮转时误跟随符号链接。
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 1024 * 1024 {
            if lstat(paths.previousErrorLog.path, &info) == 0 { try fs.removeItem(at: paths.previousErrorLog) }
            try fs.moveItem(at: url, to: paths.previousErrorLog)
        }
        // 原子以 0o600 + O_NOFOLLOW + O_APPEND 打开，消除 TOCTOU 并拒绝符号链接。
        let fd = open(url.path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            // 只记录时间、操作、错误 domain 和 code，绝不写入正文、路径或错误描述。
            let ns = error as NSError
            try handle.write(contentsOf: Data("\(Date()) \(action) \(ns.domain) \(ns.code)\n".utf8))
        } catch let writeErr {
            do { try handle.close() } catch { throw AppError(writeErr.localizedDescription + "\n" + L("关闭错误日志失败：%@", error.localizedDescription)) }
            throw writeErr
        }
        try handle.close()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let service: HistoryService, paths: AppPaths, languageResources: URL?, settings: AppSettings, errorLog: ErrorLog
    private var lockFD: Int32 = -1, statusItem: NSStatusItem?, panel: HistoryPanelController?
    private var settingsController: SettingsWindowController?, _pinManager: PinWindowManager?
    private lazy var backupController = BackupController(settings: settings, service: service)

    private lazy var statusMenuController = StatusMenuController(
        settings: settings, clicker: clicker, keepAwake: keepAwake, pins: { [weak self] in self?._pinManager },
        showWindow: { [weak self] in self?.showWindow(nil) }, pinClipboard: { [weak self] in self?.pinClipboard(nil) },
        showSettings: { [weak self] in self?.showSettings(pane: $0) },
        startClicker: { [weak self] in self?.toggleClicker(from: .menu) },
        report: errorLog.report)
    var statusMenu: NSMenu { statusMenuController.menu ?? statusMenuController.rebuild() }

    private lazy var background: PanelBackgroundStore = {
        let s = PanelBackgroundStore(directory: paths.directory)
        s.onChange = { [weak self] in
            guard let self else { return }
            panel?.updateBackground(background.image, intensity: settings.backgroundIntensity)
            settingsController?.refresh()
        }
        return s
    }()

    private var pinManager: PinWindowManager {
        if let existing = _pinManager { return existing }
        let m = PinWindowManager(service: service, settings: settings)
        m.onChange = { [weak self] in self?.refreshStatusMenu() }
        m.onError = errorLog.report
        _pinManager = m
        return m
    }

    private lazy var hotKey: HotKey = HotKey(handlers: [
        .open: { [weak self] in self?.showWindow(nil) },
        .pin: { [weak self] in self?.pinClipboard(nil) },
        .clicker: { [weak self] in self?.toggleClicker(from: .shortcut) }
    ])
    private lazy var clicker = AutoClicker(hotKey: hotKey, changed: { [weak self] in self?.updateStatusButton() }, report: errorLog.report)
    private lazy var keepAwake = KeepAwakeController(report: errorLog.report)

    private func toggleClicker(from trigger: ClickerSettings.Trigger) {
        guard !service.quitting, trigger == .shortcut || !clicker.running else { return }
        clicker.toggle(settings.keyboard.clicker, from: trigger)
    }

    init(clipboard: ClipboardAccess = ClipboardAccess(), directory: URL = AppPaths.defaultDirectory,
         defaults: UserDefaults = .standard, languageResources: URL? = defaultLanguageResources) {
        self.languageResources = languageResources
        L10n.select(AppSettings.language(in: defaults), resources: languageResources)
        let paths = AppPaths(directory: directory), log = ErrorLog(directory: directory)
        (self.paths, errorLog) = (paths, log)
        service = HistoryService(clipboard: clipboard, recoveryURL: paths.historyDatabase, report: log.report)
        settings = AppSettings(defaults: defaults)
        super.init()
        settings.beforeKeyboardChange = { [weak self] value, retrying in
            guard let self else { return }
            try hotKey.apply(value, replacing: settings.keyboard, forceSlots: retrying.intersection(hotKey.unregisteredSlots(for: value)))
        }
        settings.applyHistoryLimit = service.setHistoryLimit
        settings.onChange = { [weak self] in self?.settingsChanged($0) }
        service.observeChanges(owner: self) { [weak self] _ in self?.settingsController?.refreshHistoryState() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let backgroundLaunch = CommandLine.arguments.dropFirst().contains("--background")
        do {
            try paths.preparePrivateDirectory()
            // O_CLOEXEC 与 O_NOFOLLOW 防止子进程继承锁或经符号链接篡改任意文件。
            lockFD = open(paths.instanceLock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard lockFD >= 0 else { throw AppError(L("无法创建单实例锁（%d）。", errno)) }
            if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK else { throw AppError(L("无法锁定应用实例（%d）。", errno)) }
                releaseLock()
                if !backgroundLaunch {
                    for app in NSRunningApplication.runningApplications(withBundleIdentifier: AppPaths.bundleIdentifier) where app.processIdentifier != getpid() {
                        app.activate(options: [])
                    }
                }
                return NSApp.terminate(nil)
            }
            do { try HistoryBackup.cleanInterrupted(in: paths.directory) }
            catch { errorLog.report(L("清理备份工作目录"), error) }
            createMenu()
            let limit = settings.historyLimit, dbURL = paths.historyDatabase
            let open: (Bool) throws -> HistoryStore = { allowInteraction in
                try HistoryStore(url: dbURL, key: KeyProvider.historyKey(allowInteraction: allowInteraction), historyLimit: limit)
            }
            if backgroundLaunch { service.skipCurrentClipboardOnLaunch() }
            startPanel(showOnLaunch: !backgroundLaunch && !SystemAccess.isLoginLaunch,
                       initialOpen: backgroundLaunch ? { try open(false) } : nil) { try open(true) }
            registerHotKey()
        } catch {
            releaseLock()
            errorLog.report(L("ClipNest 无法启动"), error)
            guard !backgroundLaunch else { return NSApp.terminate(nil) }
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = L("ClipNest 无法启动")
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    private func releaseLock() { if lockFD >= 0 { close(lockFD); lockFD = -1 } }

    private func registerHotKey(slots: Set<HotKey.Slot> = Set(HotKey.Slot.allCases)) {
        let kb = settings.keyboard
        for slot in HotKey.Slot.allCases where slots.contains(slot) {
            do { try hotKey.register(slot.shortcut(in: kb), for: slot) } catch { errorLog.report(L("注册快捷键"), error) }
        }
        syncHotKeyBannerState()
    }

    private func syncHotKeyBannerState() {
        let kb = settings.keyboard, missing = hotKey.unregisteredSlots(for: kb)
        panel?.unregisteredHotKeyTitle = HotKey.Slot.allCases.first { missing.contains($0) }.flatMap { $0.shortcut(in: kb)?.title }
    }

    func startPanel(showOnLaunch: Bool = true, initialOpen: (() throws -> HistoryStore)? = nil, openStore: @escaping () throws -> HistoryStore) {
        configurePanel()
        service.updateCapturePolicy(paused: settings.paused, ignoredBundleIDs: settings.ignoredBundleIDs, ignoreRemote: settings.ignoreRemoteClipboard)
        service.setAutoOCREnabled(settings.imageOCR)
        if let err = settings.keyboardLoadError { errorLog.report(L("读取按键设置"), err) }
        if let err = background.loadError { errorLog.report(L("读取面板背景"), err) }
        updateStatusButton()
        if showOnLaunch { showWindow(nil) }
        service.start(initialOpen: initialOpen, openStore: openStore)
    }

    private func configurePanel() {
        if let panel { service.removeObserver(panel); panel.tearDown() }
        let p = HistoryPanelController(service: service, settings: settings)
        panel = p
        p.updateBackground(background.image, intensity: settings.backgroundIntensity)
        p.onShowSettings = { [weak self] in self?.showSettings(pane: .general) }
        p.onOpenKeyboardSettings = { [weak self] in
            guard let self else { return }
            let missing = hotKey.unregisteredSlots(for: settings.keyboard)
            showSettings(pane: missing == [.clicker] ? .clicker : .keyboard)
        }
        p.onPinEntry = { [weak self] in self?.pinManager.pin(entry: $0) }
        p.onPinClipboard = { [weak self] in self?.pinClipboard(nil) }
        p.onTogglePrivacy = { [weak self] in self?.settings.windowPrivacy.toggle() }
        p.onRestorePinInteraction = { [weak self] in self?._pinManager?.disableAllClickThrough() }
        p.onError = errorLog.report
        p.onOpenErrorLog = { [url = paths.errorLog, errorLog] in
            if !NSWorkspace.shared.open(url) { errorLog.report(L("打开错误日志"), AppError(L("无法打开错误日志"))) }
        }
        syncHotKeyBannerState()
    }

    private func createMenu() {
        let menu = NSMenu()
        _ = menu.addSubmenu { app in
            app.addEntry(L("显示 ClipNest"), action: #selector(showWindow(_:)))
            app.addEntry(L("设置…"), action: #selector(showSettings(_:)), shortcut: .settings)
            app.addEntry(L("退出 ClipNest"), action: #selector(quit), shortcut: .quit)
            app.items.forEach { $0.target = self }
        }
        _ = menu.addSubmenu(L("编辑")) { edit in
            edit.addEntry(L("撤销"), action: Selector(("undo:")), key: "z")
            edit.addEntry(L("重做"), action: Selector(("redo:")), key: "z").keyEquivalentModifierMask = [.command, .shift]
            edit.addItem(.separator())
            for (t, sel, k) in [(L("剪切"), "cut:", "x"), (L("复制"), "copy:", "c"), (L("粘贴"), "paste:", "v"), (L("全选"), "selectAll:", "a")] {
                edit.addEntry(t, action: Selector(sel), key: k)
            }
        }
        NSApp.windowsMenu = menu.addSubmenu(L("窗口")) { win in
            win.addEntry(L("关闭"), action: #selector(NSWindow.performClose(_:)), key: "w")
            win.addEntry(L("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), key: "m")
        }
        NSApp.mainMenu = menu
        if statusItem == nil { statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) }
        statusItem?.menu = statusMenuController.rebuild()
    }

    private func refreshStatusMenu() {
        statusItem?.menu = statusMenuController.rebuild()
        updateStatusButton()
    }

    @objc func showWindow(_ sender: Any?) { clicker.stop(); panel?.showWindow(sender) }
    @objc func pinClipboard(_ sender: Any?) { pinManager.pinFromClipboard() }
    @objc private func showSettings(_ sender: Any?) { showSettings(pane: .general) }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(nil); return true }

    private func showSettings(pane: SettingsPane) {
        clicker.stop()
        panel?.hide()
        let ctrl = settingsController ?? makeSettingsWindow(selectedPane: pane)
        if settingsController != nil { ctrl.selectPane(pane) } else { settingsController = ctrl }
        NSApp.activate(ignoringOtherApps: true)
        if ctrl.window?.isMiniaturized == true { ctrl.window?.deminiaturize(nil) }
        ctrl.showWindow(nil); ctrl.window?.makeKeyAndOrderFront(nil)
    }

    private func makeSettingsWindow(selectedPane: SettingsPane) -> SettingsWindowController {
        let actions = SettingsActions(
            suspendShortcut: hotKey.suspend, resumeShortcut: hotKey.resume,
            canClearHistory: { [weak self] in self?.service.canClearHistory ?? false },
            clearHistory: { [weak self] in self?.panel?.confirmClearHistory(in: $0) },
            ocrProgress: { [weak self] in self?.service.ocrImageProgress ?? (0, 0) },
            keepAwake: keepAwake,
            report: errorLog.report,
            backup: { [weak self] in self?.backupController.present(in: $0, exporting: $1) }
        )
        let ctrl = SettingsWindowController(settings: settings, background: background, directory: paths.directory, actions: actions, selectedPane: selectedPane)
        ctrl.onClose = { [weak self, weak ctrl] in if self?.settingsController === ctrl { self?.settingsController = nil } }
        return ctrl
    }

    private func changeLanguage() {
        L10n.select(settings.language, resources: languageResources)
        if statusItem != nil { createMenu() }
        let state = panel?.restorationState
        panel?.hide(); configurePanel(); _pinManager?.relocalize()
        let missing = hotKey.unregisteredSlots(for: settings.keyboard)
        if !missing.isEmpty { registerHotKey(slots: missing) }
        if let state { panel?.restore(state) }
        if let prev = settingsController, let win = prev.window, win.isVisible {
            let origin = NSPoint(x: win.frame.minX, y: win.frame.maxY), pane = prev.selectedPane
            prev.close()
            let next = makeSettingsWindow(selectedPane: pane)
            settingsController = next
            next.window?.setFrameTopLeftPoint(origin)
            next.showWindow(nil); next.window?.makeKeyAndOrderFront(nil)
        }
        updateStatusButton()
        service.reloadLocalizedSnapshot()
    }

    private func settingsChanged(_ key: AppSettings.Key) {
        switch key {
        case .language: return changeLanguage()
        case .backgroundIntensity: return panel?.updateBackground(background.image, intensity: settings.backgroundIntensity) ?? ()
        case .appearance: panel?.updateAppearance(); _pinManager?.updateAppearance(settings.appearance)
        case .keyboard: clicker.stop(); panel?.updateKeyboard(settings.keyboard); syncHotKeyBannerState(); refreshStatusMenu()
        case .windowPrivacy:
            panel?.applyPrivacy()
            _pinManager?.controllers.forEach { $0.window?.sharingType = settings.windowPrivacy ? .none : .readOnly }
            panel?.refreshCommands()
        case .directPaste: panel?.updateAccessibilityBanner()
        case .imageOCR: service.setAutoOCREnabled(settings.imageOCR)
        case .paused, .ignoredBundleIDs, .ignoreRemoteClipboard:
            service.updateCapturePolicy(paused: settings.paused, ignoredBundleIDs: settings.ignoredBundleIDs, ignoreRemote: settings.ignoreRemoteClipboard)
            statusMenuController.setPaused(settings.paused)
            updateStatusButton(); panel?.updatePausedState()
        case .plainTextByDefault, .historyLimit: break
        }
        if [.directPaste, .plainTextByDefault, .imageOCR, .paused, .ignoredBundleIDs].contains(key) { panel?.refreshCommands() }
        settingsController?.refresh()
    }

    private func updateStatusButton() {
        if clicker.running {
            let tip = L("连点中 · 每秒 %ld 次 · Esc 停止", settings.keyboard.clicker.rate)
            statusItem?.button?.image = NSImage(systemSymbolName: "cursorarrow.click", accessibilityDescription: tip)
            statusItem?.button?.toolTip = tip
            return
        }
        let count = _pinManager?.clickThroughCount ?? 0, pausedTip = L("ClipNest 已暂停记录")
        let symbol = settings.paused ? "pause.circle" : (count > 0 ? "hand.raised.slash" : "clipboard")
        let desc = settings.paused ? pausedTip : (count > 0 ? L("ClipNest · %ld 个贴图处于点击穿透", count) : L("ClipNest 剪贴板历史"))
        let baseTip = settings.paused ? pausedTip : "ClipNest · \(settings.keyboard.open.title)"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: desc)
        statusItem?.button?.toolTip = count > 0 ? L("%@ · %ld 个贴图处于点击穿透", baseTip, count) : baseTip
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        clicker.stop()
        keepAwake.stop()
        guard !service.quitting else { return .terminateLater }
        backupController.cancel()
        _pinManager?.closeAll(); panel?.cancelPendingActions()
        service.stop { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        keepAwake.stop()
        _pinManager?.closeAll(); service.invalidatePolling(); hotKey.invalidate(); releaseLock()
    }
}
