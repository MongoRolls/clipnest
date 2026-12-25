import Carbon
import Foundation

package enum PanelShortcut: CaseIterable {
    case search, preview, pin, favorite, lists, delete, clear, close, settings, quit, transform

    private static let equivalents: [Self: String] = [
        .search: "f", .preview: "i", .pin: "p", .favorite: "d", .lists: "l", .transform: "k",
        .delete: "\u{8}", .clear: "\u{8}", .close: "\u{1b}", .settings: ",", .quit: "q"
    ]
    package var equivalent: String { Self.equivalents[self]! }
    package var keyModifiers: KeyModifiers { self == .clear ? [.command, .option] : (self == .close ? [] : .command) }

    package var hint: String {
        if self == .close { return "Esc" }
        return OpenShortcut.modifierTitle(OpenShortcut.modifierMask(keyModifiers)) + ((self == .delete || self == .clear) ? "⌫" : equivalent.uppercased())
    }

    package var menuTitle: String {
        switch self {
        case .search: return L("搜索")
        case .transform: return L("转换操作")
        case .preview: return L("查看内容")
        case .pin: return L("固定到屏幕")
        case .favorite: return L("收藏")
        case .lists: return L("查看收藏")
        case .delete: return L("删除此条")
        case .clear: return L("清空历史")
        case .close: return L("关闭")
        case .settings: return L("打开设置")
        case .quit: return L("退出")
        }
    }

    package func matches(code: Int, key: String?, modifiers: KeyModifiers) -> Bool {
        if self == .close { return code == kVK_Escape }
        if self == .delete || self == .clear { return code == kVK_Delete && modifiers == keyModifiers }
        return key?.lowercased() == equivalent && modifiers == keyModifiers
    }

    package static var helpRows: [(title: String, key: String)] {
        [Self.search, .preview, .transform, .pin, .favorite, .lists, .delete, .clear, .close].map { s in
            let title = s == .favorite ? L("收藏/取消") : s == .lists ? L("切换收藏") : s == .delete ? L("删除所选") : s.menuTitle
            return (title, s == .preview ? "\(L("空格")) / \(s.hint)" : s.hint)
        }
    }
}

package struct KeyStroke: Equatable {
    package var code: Int, characters: String?, modifiers: KeyModifiers
    package init(code: Int, characters: String?, modifiers: KeyModifiers) { (self.code, self.characters, self.modifiers) = (code, characters, modifiers) }
}

package struct PanelKeyState: Equatable {
    package var commands, searching, searchEmpty, previewOpen, hasEntries, canUndoDelete: Bool
    package init(commands: Bool = false, searching: Bool = false, searchEmpty: Bool = true,
                 previewOpen: Bool = false, hasEntries: Bool = true, canUndoDelete: Bool = false) {
        (self.commands, self.searching, self.searchEmpty, self.previewOpen, self.hasEntries, self.canUndoDelete) =
            (commands, searching, searchEmpty, previewOpen, hasEntries, canUndoDelete)
    }
}

package enum PanelKeyAction: Equatable {
    case shortcut(PanelShortcut), togglePreview, undoDelete, numbered(Int), step(Int), confirm, confirmText, runCommand

    package var needsResults: Bool {
        switch self {
        case .numbered, .step, .confirm, .confirmText, .togglePreview, .shortcut(.favorite), .shortcut(.pin), .shortcut(.transform): return true
        default: return false
        }
    }
}

package enum PanelKeyRouting {
    package static func action(for stroke: KeyStroke, keyboard: KeyboardSettings, state: PanelKeyState) -> PanelKeyAction? {
        let flags = stroke.modifiers, code = stroke.code
        if let index = keyboard.number.index(characters: stroke.characters, modifiers: flags) { return .numbered(index) }
        if code == kVK_Space && flags.subtracting(.function).isEmpty && !state.commands && (state.previewOpen || (state.searchEmpty && state.hasEntries)) {
            return .togglePreview
        }
        if code == kVK_Delete && flags == [.command, .shift] && !state.commands { return .shortcut(.delete) }
        if state.canUndoDelete && flags == .command && stroke.characters?.lowercased() == "z" { return .undoDelete }
        if let s = PanelShortcut.allCases.first(where: { $0.matches(code: code, key: stroke.characters, modifiers: flags) }) {
            if s == .settings || s == .quit || (s == .delete && !state.searchEmpty) { return nil }
            return s == .preview ? .togglePreview : .shortcut(s)
        }
        if code == kVK_DownArrow || code == kVK_UpArrow { return .step(code == kVK_DownArrow ? 1 : -1) }
        if state.commands && !state.searching {
            return ((code == kVK_Return || code == kVK_ANSI_KeypadEnter) && flags.subtracting(.function).isEmpty) ? .runCommand : nil
        }
        return keyboard.confirm.matches(code: code, modifiers: flags) ? (flags.contains(.shift) ? .confirmText : .confirm) : nil
    }
}
