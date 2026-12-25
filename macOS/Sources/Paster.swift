import AppKit
import Carbon

@MainActor
enum Paster {
    /// 附带左 Command 设备位，兼容检查设备修饰位的 Electron 与跨平台应用。
    static let commandFlags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x000008)
    private static let focusSettleDelay: TimeInterval = 0.05

    static func pasteKeyCode() -> CGKeyCode { CGKeyCode(KeyboardLayout.keyCode(for: "v") ?? kVK_ANSI_V) }

    @discardableResult
    static func activate(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated, app.processIdentifier != getpid() else { return false }
        if #available(macOS 14.0, *) { NSApp.yieldActivation(to: app) }
        return app.activate(options: [])
    }

    static func makePasteSource() -> CGEventSource? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        // 焦点等待只发生在投递前。投递后保留用户紧接着输入的拼音和修饰键事件。
        source.localEventsSuppressionInterval = 0
        source.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalKeyboardEvents, .permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )
        return source
    }

    static func makePasteEvents() -> (down: CGEvent, up: CGEvent)? {
        guard let src = makePasteSource() else { return nil }
        let key = pasteKeyCode()
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false) else { return nil }
        (down.flags, up.flags) = (commandFlags, commandFlags)
        return (down, up)
    }

    static func paste(to app: NSRunningApplication, isCurrent: @escaping () -> Bool,
                      ownsClipboard: @escaping () -> Bool, onError: @escaping (Error) -> Void, finished: @escaping () -> Void) {
        func fail(_ msg: String) { onError(AppError(msg, code: .directPaste)); finished() }
        guard activate(app) else { return fail(L("无法激活原应用，内容已复制。")) }
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        func deliver(modifierDeadline: TimeInterval) {
            guard isCurrent() else { return finished() }
            guard !app.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
                return fail(L("原应用未回到前台，已取消直接粘贴。"))
            }
            guard SystemAccess.accessibilityGranted else { return fail(L("辅助功能权限已关闭，内容已复制。")) }
            let held = CGEventSource.flagsState(.hidSystemState).intersection([.maskAlternate, .maskShift, .maskControl])
            if !held.isEmpty {
                guard ProcessInfo.processInfo.systemUptime < modifierDeadline else {
                    return fail(L("修饰键尚未松开，内容已复制。"))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { deliver(modifierDeadline: modifierDeadline) }
                return
            }
            guard ownsClipboard() else { return fail(L("剪贴板已更新，已取消直接粘贴。")) }
            guard let events = makePasteEvents() else { return fail(L("无法创建粘贴按键事件，内容已复制。")) }
            // 通过会话事件流投递，避免 postToPid 在多进程应用被丢弃。
            events.down.post(tap: .cgSessionEventTap)
            events.up.post(tap: .cgSessionEventTap)
            finished()
        }
        func sendWhenActive() {
            guard isCurrent() else { return finished() }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if !app.isTerminated, front == app.processIdentifier {
                let modifierDeadline = ProcessInfo.processInfo.systemUptime + 0.18
                DispatchQueue.main.asyncAfter(deadline: .now() + focusSettleDelay) { deliver(modifierDeadline: modifierDeadline) }
            } else if !app.isTerminated, front == nil || front == getpid(), ProcessInfo.processInfo.systemUptime < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { sendWhenActive() }
            } else { fail(L("原应用未回到前台，已取消直接粘贴。")) }
        }
        sendWhenActive()
    }
}
