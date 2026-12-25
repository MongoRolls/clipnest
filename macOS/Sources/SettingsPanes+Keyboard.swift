import AppKit

extension SettingsPanes {
    func buildKeyboard(_ page: SettingsPage) {
        let global = SettingsCardView()
        let errFooter = page.addSection(L("全局与选取"), content: global, footer: "")
        errFooter?.textColor = .systemRed
        let setError: (Error?) -> Void = { [actions, weak errFooter] error in
            if let error { actions.report(L("注册快捷键"), error) }
            guard let errFooter else { return }
            let msg = error?.localizedDescription ?? ""
            errFooter.stringValue = msg; errFooter.superview?.isHidden = msg.isEmpty
        }
        let save: (Set<HotKey.Slot>, (inout KeyboardSettings) -> Void) throws -> Void = { [settings] slots, edit in
            var kb = settings.keyboard; edit(&kb); try settings.setKeyboard(kb, retrying: slots); setError(nil)
        }
        let apply: (Set<HotKey.Slot>, (inout KeyboardSettings) -> Void) -> Void = { [weak self] slots, edit in
            do { try save(slots, edit) } catch { self?.refresh(.keyboard); setError(error) }
        }
        func addRec(_ label: String, _ sub: String, slot: HotKey.Slot, clear: Bool = false,
                    get: @escaping (KeyboardSettings) -> OpenShortcut?, set: @escaping (inout KeyboardSettings, OpenShortcut?) -> Void) -> ShortcutRecorder {
            let r = ShortcutRecorder(shortcut: get(settings.keyboard), label: label, allowsClear: clear)
            r.onBegin = { [actions] in setError(nil); try actions.suspendShortcut() }
            (r.onEnd, r.onError) = (actions.resumeShortcut, setError)
            r.onCommit = { s in try save([slot]) { set(&$0, s) } }
            onRefresh { [settings] in r.shortcut = get(settings.keyboard) }
            r.addRow(to: global, title: label, subtitle: sub); return r
        }
        let rec = addRec(L("打开历史面板"), L("点击后按下新快捷键，按 Esc 取消。"), slot: .open, get: \.open) { if let s = $1 { $0.open = s } }
        let pin = addRec(L("固定剪贴板到屏幕"), L("将剪贴板中的图片或文本置顶悬浮显示，按 Delete 清除。"), slot: .pin, clear: true, get: \.pin) { $0.pin = $1 }
        addChoice(global, L("确认复制"), \.keyboard.confirm, option: \.title) { v in apply([]) { $0.confirm = v } }
        addChoice(global, L("数字选取"), \.keyboard.number, option: { "\($0.title) + 1–9" }) { v in apply([]) { $0.number = v } }
        global.addRow(L("恢复默认快捷键"), button(L("恢复默认")) { _ in
            apply(Set(HotKey.Slot.allCases)) { kb in
                let clicker = kb.clicker
                kb = KeyboardSettings()
                kb.clicker = clicker
                kb.clicker.shortcut = nil
            }
        })
        let panelKeys = page.addCard(L("面板内快捷键"), footer: L("Shift + 确认复制键：切换纯文本/原格式复制，或提取图中文字。"))
        for (t, k) in PanelShortcut.helpRows { panelKeys.addRow(t, SettingsLayerView.keycap(k)) }
        let syntax = page.addCard(L("搜索语法"))
        for (prefix, detail) in [
            ("type:", L("按类型筛选（type:text、type:image、type:file）")), ("@", L("按来源应用筛选（如 @Safari、@访达）")),
            ("/", L("使用正则表达式搜索（支持 i / m / s 标志）")), (">", L("执行面板命令（如 >pause、>plain、>ocr）"))
        ] { syntax.addRow(detail, SettingsLayerView.keycap(prefix, monospaced: true)) }
        onCancelRecording = { [weak rec, weak pin] in rec?.cancelRecording(); pin?.cancelRecording(); setError(nil) }
    }
}
