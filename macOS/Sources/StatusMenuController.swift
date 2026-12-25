import AppKit

/// 菜单复用应用已有的控制器，贴图管理器仅在首次贴图后可用。
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let settings: AppSettings, clicker: AutoClicker, keepAwake: KeepAwakeController
    private let pins: () -> PinWindowManager?
    private let showWindow: () -> Void, pinClipboard: () -> Void, showSettings: (SettingsPane) -> Void
    private let startClicker: () -> Void, report: ErrorReporter

    private(set) var menu: NSMenu?
    private weak var pauseItem, keepAwakeItem, clickerItem: NSMenuItem?

    init(settings: AppSettings, clicker: AutoClicker, keepAwake: KeepAwakeController, pins: @escaping () -> PinWindowManager?,
         showWindow: @escaping () -> Void, pinClipboard: @escaping () -> Void, showSettings: @escaping (SettingsPane) -> Void,
         startClicker: @escaping () -> Void, report: @escaping ErrorReporter) {
        (self.settings, self.clicker, self.keepAwake, self.pins) = (settings, clicker, keepAwake, pins)
        (self.showWindow, self.pinClipboard, self.showSettings) = (showWindow, pinClipboard, showSettings)
        (self.startClicker, self.report) = (startClicker, report)
    }

    /// 唯一创建菜单项的入口。子菜单内容留给 refreshDynamic，避免两处分别构建。
    func rebuild() -> NSMenu {
        let menu = NSMenu(), kb = settings.keyboard
        menu.delegate = self
        menu.addEntry(L("显示历史"), action: #selector(showHistory), open: kb.open, icon: "macwindow")
        menu.addEntry(L("设置…"), action: #selector(openGeneralSettings), shortcut: .settings, icon: "gearshape")
        menu.addItem(.separator())
        menu.addEntry(L("固定剪贴板到屏幕"), action: #selector(pinClipboardAction), open: kb.pin, icon: "pin")
        if let pins = pins(), pins.count > 0 {
            menu.addEntry(pins.allHidden ? L("显示全部贴图") : L("隐藏全部贴图"), action: #selector(toggleAllPinsAction),
                          icon: pins.allHidden ? "eye" : "eye.slash")
            if pins.hasClickThrough {
                menu.addEntry(L("取消贴图点击穿透（%ld）", pins.clickThroughCount), action: #selector(disableClickThroughAction), icon: "hand.raised")
            }
            menu.addEntry(L("关闭全部贴图"), action: #selector(closeAllPinsAction), icon: "xmark.square")
        }
        let pause = menu.addEntry(L("暂停记录"), action: #selector(togglePauseAction), icon: "pause.circle")
        pause.state = settings.paused ? .on : .off
        menu.addItem(.separator())
        keepAwakeItem = menu.addEntry(L("屏幕常亮"), icon: "cup.and.saucer")
        clickerItem = menu.addEntry(L("连点器"), icon: "cursorarrow.click")
        menu.addItem(.separator())
        menu.addEntry(L("退出 ClipNest"), action: #selector(quitAction), shortcut: .quit, icon: "rectangle.portrait.and.arrow.right")
        for item in menu.items where item.action != nil { item.target = self }
        pauseItem = pause
        self.menu = menu
        refreshDynamic()
        return menu
    }

    /// 仅刷新连点器与屏幕常亮两个子菜单。菜单打开时由 AppKit 再次调用。
    private func refreshDynamic() {
        if let item = keepAwakeItem { updateKeepAwakeMenu(item) }
        if let item = clickerItem { updateClickerMenu(item) }
    }

    /// 暂停状态只改勾选，不重建菜单。
    func setPaused(_ paused: Bool) { pauseItem?.state = paused ? .on : .off }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // 设置页也能启动常亮，计时还可能在菜单关闭期间结束。
        guard menu === self.menu else { return }
        refreshDynamic()
    }

    private func updateClickerMenu(_ parent: NSMenuItem) {
        let menu = NSMenu(title: parent.title), config = settings.keyboard.clicker
        menu.autoenablesItems = false
        parent.state = config.unlocked ? .on : .off
        if clicker.running {
            menu.addEntry(L("停止连点"), action: #selector(stopClicker)).target = self
        } else {
            let start = menu.addEntry(L("开始连点（3 秒后）"), action: #selector(startClickerAction))
            start.target = self
            start.isEnabled = config.allowsStart(from: .menu)
        }
        if !config.unlocked {
            menu.addEntry(L("前往设置打开总开关…"), action: #selector(openClickerSettings), icon: "lock").target = self
        } else {
            menu.addEntry(L("关闭连点器总开关"), action: #selector(lockClicker), icon: "lock").target = self
        }
        menu.addItem(.separator())
        let enabled = menu.addEntry(L("启用连点快捷键"), action: #selector(toggleClickerEnabled))
        enabled.target = self
        enabled.isEnabled = config.unlocked
        enabled.state = config.shortcutEnabled ? .on : .off
        _ = menu.addSubmenu(L("点击频率")) { rates in
            // 保留设置页选定的自定义频率，避免常用档位里没有当前值。
            for rate in Set([1, 5, 10, 15, 20, 30, 40, 50, config.rate]).sorted() {
                let item = rates.addEntry(L("%ld 次/秒", rate), action: #selector(selectClickRate(_:)))
                item.tag = rate
                item.state = rate == config.rate ? .on : .off
                item.target = self
            }
        }
        menu.addItem(.separator())
        if let shortcut = config.shortcut {
            let title = L("%@（%@）", L("启动 / 停止快捷键"), shortcut.title)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
        let title = config.shortcut == nil ? L("设置快捷键…") : L("设置…")
        menu.addEntry(title, action: #selector(openClickerSettings), icon: "gearshape").target = self
        parent.submenu = menu
    }

    private func updateKeepAwakeMenu(_ parent: NSMenuItem) {
        let menu = NSMenu(title: parent.title), session = keepAwake.session
        let active = keepAwake.canStop
        parent.state = session.running ? .on : .off
        menu.autoenablesItems = false
        if session.running {
            let title = session.remainingSeconds().map {
                L("剩余 %@", Duration.seconds($0).formatted(.time(pattern: .hourMinuteSecond)))
            } ?? L("不限时")
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
            menu.addItem(.separator())
        }
        for limit in KeepAwakeSession.Limit.allCases {
            let item = menu.addEntry(limit.title, action: #selector(startKeepAwake(_:)))
            item.target = self
            item.representedObject = limit
            item.state = session.limit == limit ? .on : .off
            item.isEnabled = !active
        }
        menu.addItem(.separator())
        _ = menu.addSubmenu(L("常亮模式")) { modes in
            modes.autoenablesItems = false
            for mode in KeepAwakeSession.Mode.allCases {
                let item = modes.addEntry(mode.title, action: #selector(selectKeepAwakeMode(_:)))
                item.target = self
                item.representedObject = mode
                item.state = session.mode == mode ? .on : .off
                item.isEnabled = !active
            }
        }
        menu.addItem(.separator())
        if active { menu.addEntry(L("停止常亮"), action: #selector(stopKeepAwake)).target = self }
        menu.addEntry(L("设置…"), action: #selector(openKeepAwakeSettings), icon: "gearshape").target = self
        parent.submenu = menu
    }

    private func changeClicker(_ edit: (inout ClickerSettings) -> Void) {
        do {
            if let error = settings.keyboardLoadError { throw error }
            try settings.updateClicker(edit)
        } catch {
            report(L("连点器"), error)
            NSAlert(error: error).runModal()
        }
    }

    @objc private func showHistory() { showWindow() }
    @objc private func openGeneralSettings() { showSettings(.general) }
    @objc private func pinClipboardAction() { pinClipboard() }
    @objc private func toggleAllPinsAction() { pins()?.toggleAllVisibility() }
    @objc private func disableClickThroughAction() { pins()?.disableAllClickThrough() }
    @objc private func closeAllPinsAction() { pins()?.closeAll() }
    @objc private func togglePauseAction() { settings.paused.toggle() }
    @objc private func quitAction() { NSApp.terminate(nil) }
    @objc private func stopClicker() { clicker.stop() }
    @objc private func startClickerAction() { startClicker() }
    @objc private func lockClicker() {
        clicker.stop()
        changeClicker { $0.unlocked = false }
    }
    @objc private func toggleClickerEnabled() {
        guard settings.keyboard.clicker.unlocked else { return }
        changeClicker { $0.enabled.toggle() }
        if settings.keyboard.clicker.enabled && settings.keyboard.clicker.shortcut == nil { showSettings(.clicker) }
    }
    @objc private func selectClickRate(_ sender: NSMenuItem) { changeClicker { $0.rate = sender.tag } }
    @objc private func openClickerSettings() { showSettings(.clicker) }
    @objc private func openKeepAwakeSettings() { showSettings(.keepAwake) }
    @objc private func selectKeepAwakeMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? KeepAwakeSession.Mode else { return }
        keepAwake.select(mode: mode, limit: keepAwake.session.limit)
    }
    @objc private func startKeepAwake(_ sender: NSMenuItem) {
        guard let limit = sender.representedObject as? KeepAwakeSession.Limit else { return }
        keepAwake.select(mode: keepAwake.session.mode, limit: limit)
        keepAwake.start()
        if keepAwake.errorCode != nil { showSettings(.keepAwake) }
    }
    @objc private func stopKeepAwake() {
        keepAwake.stop()
        if keepAwake.errorCode != nil { showSettings(.keepAwake) }
    }
}
