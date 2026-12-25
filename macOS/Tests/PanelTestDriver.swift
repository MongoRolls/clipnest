import AppKit

extension PanelTests {
    static func require<T: NSView>(_ type: T.Type, in view: NSView, _ message: String,
                                   matching: (T) -> Bool = { _ in true }) throws -> T {
        guard let match = find(type, in: view, matching: matching) else { throw AppError(message) }
        return match
    }

    static func trigger(_ control: NSControl) { _ = control.sendAction(control.action, to: control.target) }

    static func select(_ popup: NSPopUpButton, title: String) {
        popup.selectItem(withTitle: title)
        trigger(popup)
    }

    static func clickMenu(_ menu: NSMenu, title: String, _ message: String? = nil) throws {
        let index = menu.indexOfItem(withTitle: title)
        try Tests.expect(index >= 0, message ?? "存在菜单项 \(title)")
        menu.performActionForItem(at: index)
    }

    static func openSettings(from delegate: AppDelegate, hiding panelWindow: NSWindow? = nil) throws -> (NSWindow, SettingsWindowController) {
        try clickMenu(delegate.statusMenu, title: "设置…", "菜单栏提供设置入口")
        try wait(for: "设置窗口获得焦点") {
            NSApp.keyWindow?.title == "ClipNest 设置" && (panelWindow == nil || panelWindow?.isVisible == false)
        }
        guard let settingsWindow = NSApp.keyWindow,
              let controller = settingsWindow.windowController as? SettingsWindowController else {
            throw AppError("无法取得设置窗口。")
        }
        return (settingsWindow, controller)
    }

    @MainActor
    struct Driver {
        let window: HistoryWindow
        let table: HistoryTableView
        let content: NSView
        let field: NSSearchField
        let delegate: AppDelegate
        let previousApp: NSRunningApplication?
        private static var launched = false

        static func launch() {
            guard !launched else { return }
            NSApp.setActivationPolicy(.accessory)
            NSApp.finishLaunching()
            launched = true
        }

        static func beginForeground(activate: Bool = true) throws -> NSRunningApplication? {
            let previous = NSWorkspace.shared.frontmostApplication
            launch()
            if activate { try Self.activate(after: previous) }
            return previous
        }

        static func endForeground(_ previous: NSRunningApplication?) {
            if NSApp.isActive, previous?.processIdentifier != getpid() { previous?.activate(options: []) }
        }

        init(delegate: AppDelegate, previousApp: NSRunningApplication?) throws {
            try wait(for: "当前原生历史面板获得焦点") { NSApp.isActive && NSApp.keyWindow is HistoryWindow }
            guard let window = NSApp.keyWindow as? HistoryWindow, let content = window.contentView,
                  let field = find(NSSearchField.self, in: content), let table = find(HistoryTableView.self, in: content)
            else { throw AppError("无法获取当前原生历史面板，前台应用：\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "无")。") }
            self.window = window
            self.content = content
            self.table = table
            self.field = field
            self.delegate = delegate
            self.previousApp = previousApp
        }

        static func activate(after previousApp: NSRunningApplication?) throws {
            // 两次独立唤起之间，等上一次关闭面板后的焦点切换完成。
            if let previousApp, previousApp.processIdentifier != getpid(), !previousApp.isTerminated {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != previousApp.processIdentifier {
                    previousApp.activate(options: [])
                }
                try wait(for: "原应用接回键盘焦点") {
                    !NSApp.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == previousApp.processIdentifier
                }
            }
            NSApp.activate(ignoringOtherApps: true)
            try wait(for: "测试进程获得前台键盘焦点") {
                NSApp.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
            }
        }

        func reopen() throws {
            try Self.activate(after: previousApp)
            delegate.showWindow(nil)
        }

        func query(_ value: String) throws {
            window.makeFirstResponder(field)
            guard let editor = field.currentEditor() as? NSTextView else { throw AppError("搜索框未获得编辑焦点。") }
            editor.insertText(value, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }

        func press(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = [], throughApp: Bool = false) throws {
            guard let target = throughApp ? NSApp.keyWindow : window, !throughApp || NSApp.isActive else {
                throw AppError("测试应用失去键盘焦点，前台应用：\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "无")。")
            }
            let event = try Tests.keyEvent(code, characters, flags: flags, window: target)
            if throughApp { NSApp.sendEvent(event) } else { window.sendEvent(event) }
        }

        func openForSearch() throws {
            if !NSApp.isActive || !window.isKeyWindow { try reopen() }
            try wait(for: "面板可搜索") { window.isKeyWindow && table.isEnabled }
        }

        func click(_ view: NSView, at point: NSPoint) throws {
            let location = view.convert(point, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(try Tests.mouseEvent(type, at: location, window: window, pressure: 1), atStart: false)
            }
        }

        func pointerEvent(_ type: NSEvent.EventType, row: Int) throws -> NSEvent {
            let rect = table.rect(ofRow: row)
            return try Tests.mouseEvent(type, at: table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), window: window)
        }
    }
}
