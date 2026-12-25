import AppKit

@MainActor
final class AutoClicker: NSObject {
    private let hotKey: HotKey
    private let changed: () -> Void
    private let report: ErrorReporter
    private var timer: Timer?
    private var notice: NSPanel?
    private var target: NSRunningApplication?
    var running: Bool { timer != nil }

    init(hotKey: HotKey, changed: @escaping () -> Void, report: @escaping ErrorReporter) {
        self.hotKey = hotKey
        self.changed = changed
        self.report = report
    }

    func toggle(_ config: ClickerSettings, from trigger: ClickerSettings.Trigger) {
        if running { stop(); return }
        guard config.allowsStart(from: trigger), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid() else { return }
        guard SystemAccess.accessibilityGranted else { show(L("请先在系统设置中授予辅助功能权限。")); return }
        // 无法保证紧急停止时，不发出任何点击。
        do { try hotKey.captureEscape { [weak self] in self?.stop() } }
        catch { report(L("连点器"), error); show(error.localizedDescription); return }
        target = app
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            workspace.addObserver(self, selector: #selector(interrupted), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(interrupted),
                                                            name: .init("com.apple.screenIsLocked"), object: nil)
        let clock = Timer(timeInterval: config.interval, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        // 从菜单启动时先让用户定位指针，等待期间同样可以按 Esc 取消。
        if trigger == .menu {
            menuOrigin = NSEvent.mouseLocation
            clock.fireDate = Date(timeIntervalSinceNow: 3)
        }
        timer = clock
        RunLoop.main.add(clock, forMode: .default)
        changed()
        show(trigger == .menu ? L("3 秒内移到目标位置 · Esc 取消") : L("连点中 · 每秒 %ld 次 · Esc 停止", config.rate))
    }

    private var menuOrigin: NSPoint?

    @objc private func interrupted(_ notification: Notification) { stop() }

    @objc private func tick(_ sender: Timer) {
        guard sender === timer else { return }
        if let origin = menuOrigin {
            menuOrigin = nil
            let point = NSEvent.mouseLocation
            guard hypot(point.x - origin.x, point.y - origin.y) >= 8 else { stop(); return }
        }
        // 应用激活通知可能晚于计时器，每次点击前再次确认前台进程。
        guard let target, !target.isTerminated, target.isActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else { stop(); return }
        guard SystemAccess.accessibilityGranted else { stop(); show(L("请先在系统设置中授予辅助功能权限。")); return }
        guard let point = CGEvent(source: nil)?.location,
              let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            stop()
            let message = L("无法创建鼠标事件，已停止连点。")
            report(L("连点器"), AppError(message)); show(message)
            return
        }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cgSessionEventTap)
        }
    }

    func stop() {
        guard running else { return }
        timer?.invalidate(); timer = nil; target = nil; menuOrigin = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        changed()
        do { try hotKey.releaseEscape(); show(L("已停止连点")) }
        catch { report(L("连点器"), error); show(error.localizedDescription) }
    }

    private func show(_ message: String) {
        notice?.orderOut(nil)
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main else { return }
        let label = NSTextField.makeLabel(message, size: 13, weight: .medium)
        let frame = screen.visibleFrame
        let width = ceil(label.intrinsicContentSize.width) + 32
        let rect = NSRect(x: frame.midX - width / 2, y: frame.maxY - 60, width: width, height: 38)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        let box = NSVisualEffectView()
        box.material = .popover
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 12
        box.layer?.masksToBounds = true
        panel.contentView = box
        box.embed(label, insets: .init(top: 10, left: 16, bottom: 10, right: 16))
        notice = panel
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self, weak panel] in
            guard let self, let panel, self.notice === panel else { return }
            panel.orderOut(nil); self.notice = nil
        }
    }
}
