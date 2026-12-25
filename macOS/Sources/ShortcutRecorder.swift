import AppKit
import Carbon

@MainActor
final class ShortcutRecorder: NSButton {
    private static let focusNotifications: [Notification.Name] = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification]
    var shortcut: OpenShortcut? { didSet { if !isRecording { resetTitle() } } }
    let allowsClear: Bool
    var onBegin: (() throws -> Void)?
    var onEnd: (() throws -> Void)?
    var onCommit: ((OpenShortcut?) throws -> Void)?
    var onError: ((Error?) -> Void)?
    private weak var row: SettingsRowView?
    private var idleHint = ""
    private var monitor: Any?
    var isRecording: Bool { monitor != nil }

    init(shortcut: OpenShortcut?, label: String, allowsClear: Bool = false) {
        self.shortcut = shortcut
        self.allowsClear = allowsClear
        super.init(frame: .zero)
        bezelStyle = .rounded
        font = .systemFont(ofSize: 12.5, weight: .medium)
        target = self
        action = #selector(toggleRecording)
        setAccessibilityLabel(label)
        setAccessibilityHelp(allowsClear ? L("点击后按下新快捷键，按 Esc 取消，按 Delete 清除。") : L("点击后按下新快捷键，按 Esc 取消。"))
        resetTitle()
    }
    required init?(coder: NSCoder) { fatalError() }

    // 常用组合与录制提示共用同一宽度，避免按键时带动左侧说明反复换行。
    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        size.width = max(150, size.width)
        return size
    }

    func addRow(to card: SettingsCardView, title: String, subtitle: String) {
        idleHint = subtitle
        row = card.addRow(title, subtitle: subtitle, self)
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        NotificationCenter.default.removeObserver(self)
    }

    private func resetTitle() {
        title = shortcut?.title ?? L("点击录制")
        bezelColor = nil
        row?.setSubtitle(idleHint)
        setAccessibilityValue(title)
    }

    private func preview(_ flags: NSEvent.ModifierFlags) {
        let mask = OpenShortcut.modifierMask(flags)
        title = OpenShortcut.recordingTitle(mask)
        bezelColor = .controlAccentColor
        row?.setSubtitle(OpenShortcut.recordingHint(mask, allowsClear: allowsClear), color: .labelColor)
        setAccessibilityValue(title)
    }

    @objc private func toggleRecording() {
        if isRecording { cancelRecording(); return }
        guard let window, window.isKeyWindow else { return }
        do { try onBegin?() } catch { onError?(error); return }
        preview(NSEvent.modifierFlags)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        guard isRecording else {
            onError?(AppError(L("无法开始录制快捷键。")))
            finish()
            return
        }
        for name in Self.focusNotifications {
            NotificationCenter.default.addObserver(self, selector: #selector(cancelRecording), name: name, object: window)
        }
    }

    private func commit(_ value: OpenShortcut?) {
        do { try onCommit?(value); shortcut = value } catch { onError?(error) }
        finish()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, window.isKeyWindow else { cancelRecording(); return event }
        switch event.type {
        case .flagsChanged:
            guard event.window == nil || event.window === window else { return event }
            preview(event.modifierFlags)
            if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty { onError?(nil) }
        case .keyDown:
            guard event.window == nil || event.window === window else { cancelRecording(); return event }
            guard !event.isARepeat else { return nil }
            let code = Int(event.keyCode), mask = OpenShortcut.modifierMask(event.modifierFlags)
            if code == kVK_Escape { cancelRecording(); return nil }
            if allowsClear && mask == 0 && (code == kVK_Delete || code == kVK_ForwardDelete) {
                commit(nil)
                return nil
            }
            let candidate = OpenShortcut(code: code, modifiers: mask)
            do { try candidate.validateCombination() } catch { onError?(error); return nil }
            commit(candidate)
        default:
            guard event.window === window else { cancelRecording(); return event }
            if !bounds.contains(convert(event.locationInWindow, from: nil)) { cancelRecording() }
            return event
        }
        return nil
    }

    @objc func cancelRecording() {
        guard isRecording else { return }
        onError?(nil)
        finish()
    }

    private func finish() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for name in Self.focusNotifications { NotificationCenter.default.removeObserver(self, name: name, object: window) }
        resetTitle()
        do { try onEnd?() } catch { onError?(error) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { cancelRecording() }
        super.viewWillMove(toWindow: newWindow)
    }
}
