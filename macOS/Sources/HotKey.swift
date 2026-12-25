import Carbon

enum KeyboardLayout {
    private static let ansiHints = ["v": kVK_ANSI_V, "c": kVK_ANSI_C, "x": kVK_ANSI_X, "a": kVK_ANSI_A, "z": kVK_ANSI_Z]

    static func characters(for code: Int) -> String? { UInt16(exactly: code).flatMap { key in withLayout { translate(key, $0, $1) } } }

    static func keyCode(for character: String) -> Int? {
        let target = character.lowercased()
        return withLayout { layout, type in
            if let hint = ansiHints[target], translate(UInt16(hint), layout, type)?.lowercased() == target { return hint }
            return (0..<128).first { translate(UInt16($0), layout, type)?.lowercased() == target }
        }
    }

    private static func withLayout<T>(_ body: (UnsafePointer<UCKeyboardLayout>, UInt32) -> T?) -> T? {
        let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue()
        guard let prop = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData),
              let ptr = CFDataGetBytePtr(Unmanaged<CFData>.fromOpaque(prop).takeUnretainedValue()) else { return nil }
        return withExtendedLifetime(src) { body(UnsafeRawPointer(ptr).assumingMemoryBound(to: UCKeyboardLayout.self), UInt32(LMGetKbdType())) }
    }

    private static func translate(_ key: UInt16, _ layout: UnsafePointer<UCKeyboardLayout>, _ type: UInt32) -> String? {
        var dead: UInt32 = 0, len = 0, chars: (UniChar, UniChar, UniChar, UniChar, UniChar, UniChar, UniChar, UniChar) = (0, 0, 0, 0, 0, 0, 0, 0)
        return withUnsafeMutableBytes(of: &chars) { raw in
            let buf = raw.bindMemory(to: UniChar.self)
            let st = UCKeyTranslate(layout, key, UInt16(kUCKeyActionDisplay), 0, type, OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, buf.count, &len, buf.baseAddress)
            guard st == noErr, len > 0, let base = buf.baseAddress else { return nil }
            return String(utf16CodeUnits: base, count: len)
        }
    }
}

@MainActor
final class HotKey {
    enum Slot: UInt32, CaseIterable {
        case open = 1, pin = 2, clicker = 3
        func shortcut(in kb: KeyboardSettings) -> OpenShortcut? {
            switch self {
            case .open: kb.open
            case .pin: kb.pin
            case .clicker: kb.clicker.activeShortcut
            }
        }
    }

    private static let signature: OSType = 0x434E5354
    private var refs: [Slot: EventHotKeyRef] = [:], registered: [Slot: OpenShortcut] = [:], suspended = Set<Slot>(), eventHandler: EventHandlerRef?
    private let handlers: [Slot: () -> Void]
    private var clickerKey = ClickerKeyState()
    private var escapeRef: EventHotKeyRef?
    private var onEscape: (() -> Void)?

    func captureEscape(_ stop: @escaping () -> Void) throws {
        if escapeRef == nil {
            try ensureHandler()
            let status = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: Self.signature, id: 0),
                                            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &escapeRef)
            guard status == noErr, escapeRef != nil else {
                throw AppError(L("无法注册 Esc，连点器未启动（%d）。", status))
            }
        }
        onEscape = stop
    }

    func releaseEscape() throws {
        onEscape = nil
        guard let escapeRef else { return }
        let status = UnregisterEventHotKey(escapeRef)
        guard status == noErr else { throw AppError(L("释放 Esc 失败（%d）。", status)) }
        self.escapeRef = nil
    }

    init(handlers: [Slot: () -> Void]) { self.handlers = handlers }

    func register(_ shortcut: OpenShortcut?, for slot: Slot) throws {
        guard let shortcut else { try unregister(slot); registered.removeValue(forKey: slot); suspended.remove(slot); return }
        try shortcut.validateCombination()
        if refs[slot] != nil && registered[slot] == shortcut { return }
        try ensureHandler()
        // 新组合注册成功后再释放旧组合，失败时保留原热键。
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(UInt32(shortcut.code), UInt32(shortcut.modifiers),
            EventHotKeyID(signature: Self.signature, id: slot.rawValue), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard st == noErr, let ref else {
            throw AppError(L("%@ 注册失败，可能已被占用（%d）。请在设置中选择其他组合。", shortcut.title, st), code: .shortcut)
        }
        if let old = refs[slot] {
            let res = UnregisterEventHotKey(old)
            if res != noErr { throw AppError(L("释放原快捷键失败（%d），撤销新快捷键注册的状态码为 %d。", res, UnregisterEventHotKey(ref)), code: .shortcut) }
        }
        refs[slot] = ref; registered[slot] = shortcut; suspended.remove(slot)
    }

    func unregisteredSlots(for kb: KeyboardSettings) -> Set<Slot> {
        Set(Slot.allCases.filter { $0.shortcut(in: kb) != nil && refs[$0] == nil && !suspended.contains($0) })
    }

    /// 两阶段更新变化槽位：先释放全部待更新槽位避免互换自冲突，失败时完整回滚。
    func apply(_ next: KeyboardSettings, replacing prev: KeyboardSettings, forceSlots: Set<Slot> = []) throws {
        let updates = Slot.allCases.compactMap { s -> (Slot, OpenShortcut?)? in
            let v = s.shortcut(in: next)
            return (s.shortcut(in: prev) != v || forceSlots.contains(s)) ? (s, v) : nil
        }
        guard !updates.isEmpty else { return }
        let oldReg = registered, oldSusp = suspended, active = Set(refs.keys)
        do {
            for (s, _) in updates { try unregister(s) }
            for (s, v) in updates { try register(v, for: s) }
        } catch {
            for (s, _) in updates { try? unregister(s) }
            (registered, suspended) = (oldReg, oldSusp)
            for (s, _) in updates where active.contains(s) { if let p = oldReg[s] { try? register(p, for: s) } }
            throw error
        }
    }

    func suspend() throws {
        var done: [Slot] = []
        do {
            for s in Slot.allCases where refs[s] != nil { try unregister(s); suspended.insert(s); done.append(s) }
        } catch {
            for s in done.reversed() { suspended.remove(s); if let sc = registered[s] { try? register(sc, for: s) } }
            throw error
        }
    }

    func resume() throws {
        let pending = suspended; suspended.removeAll()
        var firstErr: Error?
        for s in Slot.allCases where pending.contains(s) && refs[s] == nil {
            guard let sc = registered[s] else { continue }
            do { try register(sc, for: s) } catch { firstErr = firstErr ?? error }
        }
        if let firstErr { throw firstErr }
    }

    func invalidate() {
        if let escapeRef { UnregisterEventHotKey(escapeRef); self.escapeRef = nil }
        onEscape = nil
        refs.values.forEach { UnregisterEventHotKey($0) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        refs.removeAll(); registered.removeAll(); suspended.removeAll(); eventHandler = nil
    }

    private func unregister(_ slot: Slot) throws {
        guard let ref = refs[slot] else { return }
        let st = UnregisterEventHotKey(ref)
        guard st == noErr else { throw AppError(L("暂停面板快捷键失败（%d）。", st)) }
        refs.removeValue(forKey: slot)
        if slot == .clicker { clickerKey = ClickerKeyState() }
    }

    private func ensureHandler() throws {
        guard eventHandler == nil else { return }
        var specs = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let st = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                let ctrl = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
                var id = EventHotKeyID()
                let r = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard r == noErr, id.signature == HotKey.signature else { return OSStatus(eventNotHandledErr) }
                let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                if id.id == 0 {
                    if pressed { ctrl.onEscape?() }
                    return noErr
                }
                guard let slot = Slot(rawValue: id.id),
                      ctrl.refs[slot] != nil, let handler = ctrl.handlers[slot] else { return OSStatus(eventNotHandledErr) }
                if slot == .clicker && !ctrl.clickerKey.shouldToggle(pressed: pressed) { return noErr }
                guard pressed else { return noErr }
                handler(); return noErr
            }
        }, 2, &specs, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        guard st == noErr else { throw AppError(L("安装快捷键事件失败（%d）。", st), code: .shortcut) }
    }

    deinit {
        if let escapeRef { UnregisterEventHotKey(escapeRef) }
        refs.values.forEach { UnregisterEventHotKey($0) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }
}
