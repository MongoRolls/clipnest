import Carbon
import Foundation

// 本文件类型持久化为已发布的 `keyboardSettings` 偏好，属性名、原始值与键码掩码均不得改变。
package struct KeyModifiers: OptionSet, Hashable, Sendable {
    package let rawValue: Int
    package init(rawValue: Int) { self.rawValue = rawValue }
    package static let command = Self(rawValue: 1 << 0), option = Self(rawValue: 1 << 1)
    package static let control = Self(rawValue: 1 << 2), shift = Self(rawValue: 1 << 3), function = Self(rawValue: 1 << 4)
}

package enum HistoryShortcut: String, CaseIterable, Codable {
    case fn, command, option, control
    package static let numbers = 1...9
    private static let map: [Self: (KeyModifiers, String)] = [.fn: (.function, "fn"), .command: (.command, "⌘"), .option: (.option, "⌥"), .control: (.control, "⌃")]
    package var keyModifier: KeyModifiers { Self.map[self]!.0 }
    package var title: String { Self.map[self]!.1 }

    package func index(characters: String?, modifiers: KeyModifiers) -> Int? {
        guard modifiers == keyModifier, let characters, characters.count == 1,
              let n = Int(characters), Self.numbers.contains(n) else { return nil }
        return n - 1
    }

    package func label(for index: Int) -> String { Self.numbers.contains(index + 1) ? "\(title) \(index + 1)" : "" }
}

package enum ConfirmationKey: String, CaseIterable, Codable {
    case enter, commandEnter, optionEnter, tab

    package var title: String {
        switch self {
        case .enter: return L("回车")
        case .commandEnter: return L("⌘ 回车")
        case .optionEnter: return L("⌥ 回车")
        case .tab: return "Tab"
        }
    }
    package var keyModifiers: KeyModifiers { self == .commandEnter ? .command : (self == .optionEnter ? .option : []) }
    package var keyEquivalent: String { self == .tab ? "\t" : "\r" }

    package func matches(code: Int, modifiers: KeyModifiers) -> Bool {
        guard self == .tab ? code == kVK_Tab : (code == kVK_Return || code == kVK_ANSI_KeypadEnter) else { return false }
        let flags = code == kVK_ANSI_KeypadEnter ? modifiers.subtracting(.function) : modifiers
        return flags == keyModifiers || flags == keyModifiers.union(.shift)
    }
}

package struct OpenShortcut: Codable, Equatable {
    package var code = kVK_ANSI_V, modifiers = cmdKey | shiftKey
    package init(code: Int = kVK_ANSI_V, modifiers: Int = cmdKey | shiftKey) { (self.code, self.modifiers) = (code, modifiers) }

    private static let modTable: [(KeyModifiers, Int, String)] = [(.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")]
    private static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]
    private static let modifierKeys: Set<Int> = [
        kVK_Command, kVK_RightCommand, kVK_Option, kVK_RightOption, kVK_Control,
        kVK_RightControl, kVK_Shift, kVK_RightShift, kVK_CapsLock, kVK_Function
    ]
    private static let keySymbols: [Int: String] = [
        kVK_ANSI_KeypadEnter: "⌤", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Tab: "Tab", kVK_Escape: "Esc", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_Help: "Help"
    ]

    package static func modifierMask(_ m: KeyModifiers) -> Int { modTable.reduce(0) { $0 | (m.contains($1.0) ? $1.1 : 0) } }
    package static func modifierTitle(_ mask: Int) -> String { modTable.compactMap { mask & $0.1 != 0 ? $0.2 : nil }.joined() }

    package static func recordingTitle(_ mask: Int) -> String {
        let keys = modifierTitle(mask)
        return keys.isEmpty ? L("按下快捷键…") : keys.map(String.init).joined(separator: " + ") + " + …"
    }

    package static func recordingHint(_ mask: Int, allowsClear: Bool) -> String {
        if mask & (cmdKey | optionKey | controlKey) != 0 { return L("保持按住，再按一个字母或其他键。Esc 取消。") }
        if mask & shiftKey != 0 { return L("再按住 ⌘、⌥ 或 ⌃，然后按一个普通键。") }
        return allowsClear ? L("按组合键或 F1–F20。Esc 取消，Delete 清除。") : L("按组合键或 F1–F20。Esc 取消。")
    }

    package func validateCombination() throws {
        guard UInt16(exactly: code) != nil, !Self.modifierKeys.contains(code), code != kVK_Escape,
              modifiers & ~(cmdKey | optionKey | controlKey | shiftKey) == 0 else { throw AppError(L("请选择有效的快捷键。")) }
        guard modifiers & (cmdKey | optionKey | controlKey) != 0 || (modifiers == 0 && Self.functionKeys.contains(code)) else {
            throw AppError(L("请同时按住 ⌘、⌥ 或 ⌃，也可以单独使用 F1–F20。"))
        }
    }

    package static func keyTitle(_ code: Int, layout: (Int) -> String?) -> String {
        if let i = functionKeys.firstIndex(of: code) { return "F\(i + 1)" }
        if code == kVK_Space { return L("空格") }
        if code == kVK_Return { return L("回车") }
        return keySymbols[code] ?? layout(code)?.uppercased() ?? L("键码 %ld", code)
    }

    package func displayTitle(layout: (Int) -> String?) -> String { Self.modifierTitle(modifiers) + Self.keyTitle(code, layout: layout) }
}

// 只响应从松开到按下的变化，自动停止后持续按住也不会重新启动。
package struct ClickerKeyState {
    private var held = false
    package init() {}

    package mutating func shouldToggle(pressed: Bool) -> Bool {
        defer { held = pressed }
        return pressed && !held
    }
}

package struct ClickerSettings: Codable, Equatable {
    package static let rates = 1...50
    // 总开关只在本次运行中有效，旧配置和备份都不能自动解锁。
    private enum CodingKeys: String, CodingKey { case enabled, shortcut, rate }
    package var unlocked = false
    package var enabled = false
    package var shortcut: OpenShortcut?
    package var rate = 10
    package var shortcutEnabled: Bool { unlocked && enabled }
    package var activeShortcut: OpenShortcut? { shortcutEnabled ? shortcut : nil }
    package enum Trigger { case menu, shortcut }
    package func allowsStart(from trigger: Trigger) -> Bool {
        trigger == .menu ? unlocked : activeShortcut != nil
    }
    package var interval: TimeInterval { 1 / Double(rate) }
}

package struct KeyboardSettings: Codable, Equatable {
    package var open = OpenShortcut(), pin: OpenShortcut?
    package var confirm = ConfirmationKey.enter, number = HistoryShortcut.fn
    package var clicker = ClickerSettings()
    private enum CodingKeys: String, CodingKey { case open, pin, pinDisabled, confirm, number, clicker }

    package init(open: OpenShortcut = OpenShortcut(), pin: OpenShortcut? = nil, confirm: ConfirmationKey = .enter, number: HistoryShortcut = .fn) {
        (self.open, self.pin, self.confirm, self.number) = (open, pin, confirm, number)
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        open = try c.decode(OpenShortcut.self, forKey: .open)
        confirm = try c.decode(ConfirmationKey.self, forKey: .confirm)
        number = try c.decode(HistoryShortcut.self, forKey: .number)
        clicker = try c.decodeIfPresent(ClickerSettings.self, forKey: .clicker) ?? ClickerSettings()
        // 旧版不含 pin 字段，并兼容读取历史开发版写入的 pinDisabled 标记。
        pin = (try c.decodeIfPresent(Bool.self, forKey: .pinDisabled) == true) ? nil : try c.decodeIfPresent(OpenShortcut.self, forKey: .pin)
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(open, forKey: .open); try c.encode(confirm, forKey: .confirm); try c.encode(number, forKey: .number)
        if let pin { try c.encode(pin, forKey: .pin) }
        if clicker != ClickerSettings() { try c.encode(clicker, forKey: .clicker) }
    }

    package func validate(layout: (Int) -> String?, preserving old: KeyboardSettings? = nil) throws {
        let numMask = OpenShortcut.modifierMask(number.keyModifier), confMask = OpenShortcut.modifierMask(confirm.keyModifiers)
        var globals: [(OpenShortcut, String)] = []
        func check(_ s: OpenShortcut, existing: OpenShortcut?, isOpen: Bool = false) throws {
            try s.validateCombination()
            let key = OpenShortcut.keyTitle(s.code, layout: layout)
            if number != .fn, numMask == s.modifiers, let d = Int(key), HistoryShortcut.numbers.contains(d) {
                throw AppError(isOpen ? L("打开面板和数字选取使用了同一组按键。请更换其中一项。") : L("全局快捷键与数字选取使用了同一组按键。请更换其中一项。"))
            }
            let edit = s.modifiers == cmdKey && ["A", "C", "V", "W", "X", "Z"].contains(key)
            let panel = PanelShortcut.allCases.contains {
                // 旧偏好可能将 ⌘K 分配给全局热键；用户仍可从右键菜单访问转换。
                if $0 == .transform, existing == s { return false }
                return $0 != .settings && $0 != .close && s.modifiers == OpenShortcut.modifierMask($0.keyModifiers) && $0.matches(code: s.code, key: key, modifiers: $0.keyModifiers)
            }
            let confCode = confirm == .tab ? s.code == kVK_Tab : [kVK_Return, kVK_ANSI_KeypadEnter].contains(s.code)
            if edit || panel || (confCode && (s.modifiers == confMask || s.modifiers == (confMask | shiftKey))) {
                throw AppError(L("%@ 已用于编辑或窗口操作，请选择其他组合。", s.displayTitle(layout: layout)))
            }
            if globals.contains(where: { $0.0 == s || ($0.0.modifiers == s.modifiers && $0.1 == key) }) {
                throw AppError(L("全局快捷键不能重复，请为各项选择不同的组合。"))
            }
            globals.append((s, key))
        }
        try check(open, existing: old?.open, isOpen: true)
        if let pin { try check(pin, existing: old?.pin) }
        if let shortcut = clicker.shortcut { try check(shortcut, existing: old?.clicker.shortcut) }
        guard ClickerSettings.rates.contains(clicker.rate) else { throw AppError(L("点击频率应为每秒 1 至 50 次。")) }
    }
}
