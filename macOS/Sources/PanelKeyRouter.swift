import AppKit
import Carbon

@MainActor
final class PanelKeyRouter {
    typealias Action = PanelKeyAction
    private var pending: [Action] = [], requests = RequestGuard()

    func cancelPending() { pending.removeAll(); requests.invalidate() }
    func route(_ event: NSEvent, keyboard: KeyboardSettings, state: PanelKeyState, perform: (Action) -> Void) -> Bool {
        guard let action = PanelKeyRouting.action(for: KeyStroke(event), keyboard: keyboard, state: state) else { return false }
        if state.searching && action.needsResults { pending.append(action) } else { perform(action) }
        return true
    }
    func deliverPending(while canPerform: () -> Bool, perform: (Action) -> Void) {
        let ticket = requests.ticket, actions = pending; pending.removeAll()
        for a in actions { guard requests.isCurrent(ticket), canPerform() else { break }; perform(a) }
    }
}

extension KeyModifiers {
    private static let pairs: [(KeyModifiers, NSEvent.ModifierFlags)] = [
        (.command, .command), (.option, .option), (.control, .control), (.shift, .shift), (.function, .function)
    ]
    init(_ f: NSEvent.ModifierFlags) { self = Self.pairs.reduce(into: []) { if f.contains($1.1) { $0.insert($1.0) } } }
    var eventFlags: NSEvent.ModifierFlags { Self.pairs.reduce(into: []) { if contains($1.0) { $0.insert($1.1) } } }
}

extension KeyStroke { init(_ e: NSEvent) { self.init(code: Int(e.keyCode), characters: e.charactersIgnoringModifiers, modifiers: KeyModifiers(e.modifierFlags)) } }
extension ConfirmationKey { var flags: NSEvent.ModifierFlags { keyModifiers.eventFlags } }
extension KeyboardSettings {
    func validate(preserving old: KeyboardSettings? = nil) throws { try validate(layout: KeyboardLayout.characters(for:), preserving: old) }
}
extension PanelShortcut {
    var modifiers: NSEvent.ModifierFlags { keyModifiers.eventFlags }
    @MainActor func apply(to item: NSMenuItem) { item.keyEquivalent = equivalent; item.keyEquivalentModifierMask = modifiers }
}

extension OpenShortcut {
    private static let fKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]
    private static let scalars: [Int: Int] = [
        kVK_LeftArrow: NSLeftArrowFunctionKey, kVK_RightArrow: NSRightArrowFunctionKey, kVK_UpArrow: NSUpArrowFunctionKey,
        kVK_DownArrow: NSDownArrowFunctionKey, kVK_ForwardDelete: NSDeleteFunctionKey, kVK_Home: NSHomeFunctionKey, kVK_End: NSEndFunctionKey,
        kVK_PageUp: NSPageUpFunctionKey, kVK_PageDown: NSPageDownFunctionKey, kVK_Space: 0x20, kVK_Return: 0x0D,
        kVK_ANSI_KeypadEnter: 0x0D, kVK_Tab: 0x09, kVK_Delete: 0x08
    ]
    private static let carbonPairs: [(Int, NSEvent.ModifierFlags)] = [(controlKey, .control), (optionKey, .option), (shiftKey, .shift), (cmdKey, .command)]

    static func modifierMask(_ flags: NSEvent.ModifierFlags) -> Int { modifierMask(KeyModifiers(flags)) }
    static func keyTitle(_ code: Int) -> String { keyTitle(code, layout: KeyboardLayout.characters(for:)) }
    var title: String { displayTitle(layout: KeyboardLayout.characters(for:)) }

    private var menuKeyEquivalent: String? {
        if let i = Self.fKeys.firstIndex(of: code) { return UnicodeScalar(NSF1FunctionKey + i).map(String.init) }
        if let v = Self.scalars[code] { return UnicodeScalar(v).map(String.init) }
        return KeyboardLayout.characters(for: code)?.lowercased()
    }
    @MainActor @discardableResult
    func apply(to item: NSMenuItem) -> Bool {
        guard let eq = menuKeyEquivalent, !eq.isEmpty else { return false }
        item.keyEquivalent = eq
        item.keyEquivalentModifierMask = Self.carbonPairs.reduce(into: []) { if modifiers & $1.0 != 0 { $0.insert($1.1) } }
        return true
    }
}
