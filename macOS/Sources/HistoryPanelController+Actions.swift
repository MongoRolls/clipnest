import AppKit
import Carbon

@MainActor
final class PanelActions {
    enum ReturnOutcome: Equatable { case none, activated, needsAccessibility, pasted }
    private let service: HistoryService
    var onFailure: ((Error) -> Void)?
    var isAccessibilityGranted: () -> Bool = { SystemAccess.accessibilityGranted }
    var onPromptAccessibility: () -> Void = { SystemAccess.promptAccessibility() }
    var onActivate: (NSRunningApplication) -> Void = { Paster.activate($0) }
    var onPaste: (NSRunningApplication, @escaping () -> Bool, @escaping () -> Bool, @escaping (Error) -> Void, @escaping () -> Void) -> Void = Paster.paste
    // 隔离剪贴板默认不触发系统粘贴，测试可覆写此闭包显式启用直接粘贴路径。
    lazy var canDirectPaste: () -> Bool = { [weak self] in self?.service.usesGeneralPasteboard ?? false }
    private var prompted = false
    init(service: HistoryService) { self.service = service }

    func promptAccessibilityOnce() { if !prompted { prompted = true; onPromptAccessibility() } }

    @discardableResult
    func returnToTarget(_ target: NSRunningApplication?, version: Int, directPaste: Bool, isCurrent: @escaping () -> Bool,
                        onNeedsAccessibility: () -> Void = {}, finished: @escaping () -> Void = {}, report: @escaping (Error) -> Void) -> ReturnOutcome {
        guard let target, !target.isTerminated else { finished(); return .none }
        guard directPaste, canDirectPaste() else { onActivate(target); finished(); return .activated }
        guard isAccessibilityGranted() else { onActivate(target); finished(); onNeedsAccessibility(); return .needsAccessibility }
        onPaste(target, isCurrent, { [service] in service.ownsClipboard(sequence: version) }, report, finished)
        return .pasted
    }

    func confirmClearHistory(in window: NSWindow? = nil, beforeClear: @escaping () -> Void = {}) {
        guard service.isIdle, !service.entries.isEmpty else { return }
        NSAlert.confirmDestructive(title: L("清空全部历史？"), message: L("收藏记录和当前系统剪贴板不会被清空。"),
                                   confirmTitle: L("清空历史"), in: window) { [weak self] in
            guard let self, service.isIdle, !service.entries.isEmpty else { return }
            beforeClear(); service.clearHistory(onFailure: onFailure)
        }
    }
}

extension HistoryPanelController: NSSearchFieldDelegate {
    func handleKey(_ event: NSEvent) -> Bool {
        preview.cancelHoverSchedule()
        if event.modifierFlags.intersection([.shift, .control, .command, .option]).isEmpty,
           [kVK_Tab, kVK_RightArrow].contains(Int(event.keyCode)), preview.enterManualPreview() { return true }
        let text = search.currentEditor()?.string ?? search.stringValue
        let state = PanelKeyState(commands: content.isActionList, searching: searcher.isPending, searchEmpty: text.isEmpty,
                                  previewOpen: preview.hasPreview, hasEntries: !content.entries.isEmpty, canUndoDelete: deletedUndo != nil && !undoSearchEdited)
        return keyRouter.route(event, keyboard: keyboard, state: state, perform: performKey)
    }

    func performKey(_ action: PanelKeyRouter.Action) {
        if table.mergeMode {
            switch action {
            case .confirm: submitMerge(edit: false); return
            case .shortcut(.close): endMerge(); return
            case .step, .shortcut(.search), .shortcut(.lists): break
            default: return
            }
        }
        switch action {
        case .numbered(let i): guard i < content.count else { return }; table.select(row: i); activate(row: i)
        case .step(let delta):
            guard content.count > 0 else { return }
            let next = clamp(table.selectedRow + delta, 0, content.count - 1), follow = preview.isManualPreview && content.commands == nil
            followPreview = follow; table.select(row: next); followPreview = false; table.scrollRowToVisible(next)
            if follow { presentPreview(toggle: false) }
        case .confirm: copy(row: table.selectedRow)
        case .confirmText: if case .image? = selected?.content { extractImageText() } else { copy(row: table.selectedRow, asPlainText: !settings.plainTextByDefault) }
        case .togglePreview: presentPreview(toggle: true)
        case .undoDelete: undoDelete()
        case .runCommand: activate(row: table.selectedRow)
        case .shortcut(.search): window.makeFirstResponder(search); search.selectText(nil)
        case .shortcut(.preview): presentPreview(toggle: false)
        case .shortcut(.pin): pinSelection()
        case .shortcut(.transform): openTransforms()
        case .shortcut(.favorite): toggleFavorite()
        case .shortcut(.lists): showList(favorites: !favorites)
        case .shortcut(.delete): deleteSelection()
        case .shortcut(.clear): confirmClear()
        case .shortcut(.close):
            keyRouter.cancelPending()
            if transformSelection != nil { closeTransforms() } else if preview.hasPreview { preview.close() } else { hide() }
        case .shortcut(.settings), .shortcut(.quit): break
        }
    }

    func controlTextDidChange(_: Notification) {
        preview.cancelHoverAndCloseIfHover()
        undoSearchEdited = true
        pendingSelection = nil
        // 组词期间保留上一次结果，避免每个拼音字母都触发搜索、重排和窗口调整。
        if (search.currentEditor() as? NSTextView)?.hasMarkedText() == true {
            keyRouter.cancelPending()
            return
        }
        refresh(resetSelection: true)
    }
    @objc func copyClickedRow() { if table.clickMatchesEntry { activate(row: table.clickedRow) } }

    @objc func buttonAction(_ sender: NSButton) {
        let v = view
        switch sender {
        case v.listButton: showList(favorites: !favorites)
        case v.clearButton: confirmClear()
        case v.settingsButton: openSettings()
        case v.pausedBanner.actionButton: settings.paused = false
        case v.grantAccessibilityButton: openSystemSettings(SystemAccess.requestAccessibility)
        case v.blockingBanner.actionButton:
            if service.usesGeneralPasteboard && SystemAccess.clipboardStatus() == .denied { openSystemSettings(SystemAccess.openClipboardSettings) }
            else { onOpenKeyboardSettings?() }
        case v.retryButton: service.retryLoad()
        case v.logButton: onOpenErrorLog?()
        case v.archiveButton: confirmArchive()
        default: break
        }
    }

    @objc func menuAction(_ sender: NSMenuItem) {
        guard !table.mergeMode else { return }
        switch MenuTag(rawValue: sender.tag) {
        case .rename: editFavoriteName(remove: false)
        case .removeName: editFavoriteName(remove: true)
        case .copy: copy(row: table.selectedRow)
        case .editText: openPasteEditor()
        case .plainText: copy(row: table.selectedRow, asPlainText: !settings.plainTextByDefault)
        case .imageText: extractImageText()
        case .pin: pinSelection()
        case .favorite: toggleFavorite()
        case .delete: deleteSelection()
        case .ignoreApp: ignoreSourceApp()
        default: break
        }
    }

    func cancelOCR() { ocrEntryID = nil; ocrGuard.invalidate(); if currentNotice?.entryID != nil { clearNotice() } }

    private func extractImageText() {
        guard isInteractive, let e = selected, case .image = e.content else { return }
        let ticket = presentation.ticket, token = ocrGuard.begin(); ocrEntryID = e.id
        if e.ocrText == nil { showNotice(L("正在提取图中文字…"), duration: nil, entryID: e.id) }
        service.recognizeImageText(for: e.id) { [weak self] result in
            guard let self, ocrGuard.isCurrent(token), presentation.isCurrent(ticket), isActiveWindow, service.isIdle, selected?.id == e.id else { return }
            ocrEntryID = nil
            switch result {
            case .success(let t) where t.isEmpty: showNotice(L("图中未识别到文字。"), duration: 2, entryID: e.id)
            case .success(let t): clearNotice(); copy(e, payload: .text(t), promote: false)
            case .failure(let err):
                clearNotice(); if !(err is CancellationError) { onError?(L("提取图中文字"), err); showNotice(err.localizedDescription, isError: true) }
            }
        }
    }

    private func activate(row: Int) {
        guard isInteractive else { return }
        if let transforms = content.transforms {
            guard transforms.indices.contains(row), let id = transformSelection?.entryID else { return }
            performTransform(transforms[row], id: id)
            return
        }
        guard let cmds = content.commands else { copy(row: row); return }
        guard cmds.indices.contains(row) else { return }
        let c = cmds[row], s = settings
        switch c {
        case .pin: hide(); onPinClipboard?()
        case .pause: s.paused.toggle()
        case .clear: confirmClear()
        case .settings: openSettings()
        case .favorites, .history: showList(favorites: c == .favorites)
        case .system: s.appearance = .system
        case .dark: s.appearance = .dark
        case .light: s.appearance = .light
        case .paste: s.directPaste.toggle()
        case .plainText: s.plainTextByDefault.toggle()
        case .imageOCR: s.imageOCR.toggle()
        case .privacy: onTogglePrivacy?()
        case .restorePins: onRestorePinInteraction?()
        case .quit: NSApp.terminate(nil)
        }
    }

    private func copy(row: Int, asPlainText: Bool? = nil) {
        guard !searcher.isPending, content.entries.indices.contains(row) else { return }
        let e = content.entries[row]
        let plain: Payload? = if asPlainText ?? settings.plainTextByDefault, case let .text(t) = e.content { .text(t) } else { nil }
        copy(e, payload: plain)
    }

    private func openPasteEditor() {
        guard isInteractive, window.attachedSheet == nil, let entry = selected, case let .text(original) = entry.content else { return }
        presentPasteEditor(original)
    }

    func presentPasteEditor(_ original: String) {
        preview.close()
        let ticket = presentation.ticket
        let editor = PasteEditorSheet(text: original, directPaste: settings.directPaste && previousApp != nil)
        editor.appearance = window.appearance
        editor.sharingType = window.sharingType
        editor.onSubmit = { [weak self, weak editor] draft in
            guard let self, let editor, presentation.isCurrent(ticket), isActiveWindow, window.attachedSheet === editor else { return }
            if !service.copyText(draft, onFailure: { [weak editor] in editor?.showError($0) }, completion: returnAfterCopy()) {
                editor.showError(AppError(L("历史记录尚未就绪，请稍后再试。")))
            }
        }
        window.beginSheet(editor)
        editor.makeFirstResponder(editor.textView)
    }

    func copy(_ entry: Entry, payload replacement: Payload?, promote: Bool = true) {
        service.copyEntry(entry, replacement: replacement, promote: promote, onFailure: showError, completion: returnAfterCopy())
    }

    func returnAfterCopy() -> (Int) -> Void {
        let ticket = presentation.ticket, target = previousApp
        return { [weak self] ver in
            guard let self, presentation.isCurrent(ticket), isActiveWindow else { return }
            hide(); let pt = presentation.ticket
            actions.returnToTarget(target, version: ver, directPaste: settings.directPaste, isCurrent: { [weak self] in
                guard let self else { return false }
                return presentation.isCurrent(pt) && !window.isVisible && settings.directPaste && !service.quitting
            }, onNeedsAccessibility: { [weak self] in
                self?.accessibilityHintNeeded = true; self?.actions.promptAccessibilityOnce()
            }, report: { [weak self] in self?.onError?(L("直接粘贴"), $0) })
        }
    }

    private func canPreview(_ id: String, interactive: Bool = false) -> Bool {
        selected?.id == id && isActiveWindow && !service.quitting && (!interactive || (isInteractive && content.commands == nil && window.attachedSheet == nil))
    }
    private func previewCheck(_ id: String, interactive: Bool = false) -> () -> Bool { { [weak self] in self?.canPreview(id, interactive: interactive) == true } }

    func bindPreviewHover() {
        table.onHoverRow = { [weak self] row in
            guard let self, !table.mergeMode, content.entries.indices.contains(row), case let e = content.entries[row], canPreview(e.id, interactive: true) else {
                self?.preview.cancelHoverSchedule(); return
            }
            preview.scheduleHover(entry: e, isFavorite: service.favoriteIDs.contains(e.id), in: table, canDisplay: previewCheck(e.id, interactive: true))
        }
        table.onHoverExit = { [weak self] in self?.preview.hoverExitedTable() }
        table.onInteraction = { [weak self] in self?.preview.cancelHoverAndCloseIfHover() }
    }

    private func presentPreview(toggle: Bool) {
        guard isInteractive, content.commands == nil, let e = selected else { return }
        preview.show(entry: e, isFavorite: service.favoriteIDs.contains(e.id), in: table, trigger: .manual, toggle: toggle, canDisplay: previewCheck(e.id))
    }

    private func showList(favorites: Bool) {
        guard service.isIdle else { return }
        endMerge()
        transformSelection = nil
        discardUndo(); clearNotice(); pendingSelection = nil; self.favorites = favorites; search.stringValue = ""
        refresh(resetSelection: true); window.makeFirstResponder(search)
    }

    private func toggleFavorite() {
        if favorites { deleteSelection() }
        else if !searcher.isPending, let e = selected { service.toggleFavorite(e.id, onFailure: showError) }
    }
    private func pinSelection() {
        guard isInteractive, let e = selected else { return }
        guard PinWindowManager.canPin(e) else { return }
        hide(); onPinEntry?(e)
    }
    private func ignoreSourceApp() {
        guard !searcher.isPending, let app = selected?.sourceAppBundleID, !settings.ignoredBundleIDs.contains(app) else { return }
        settings.ignoredBundleIDs.insert(app); showNotice(L("已忽略来自「%@」的记录", AppMetadataCache.shared.displayName(for: app)))
    }

    func discardUndo() { guard let d = deletedUndo else { return }; deletedUndo = nil; service.discardDeleted(d) }
    private func undoDelete() {
        guard isInteractive, let d = deletedUndo else { return }
        deletedUndo = nil; pendingSelection = .entry(d.id)
        service.restoreDeleted(d, onFailure: showError) { [weak self] in if $0 { self?.showNotice(L("已恢复记录")) } else { self?.pendingSelection = nil } }
    }
    private func deleteSelection() {
        guard isInteractive, content.commands == nil, let e = selected else { return }
        discardUndo(); let fav = favorites
        service.deleteForUndo(e.id, fromFavorites: fav, onFailure: showError) { [weak self] deleted in
            guard let self else { return }
            guard window.isVisible else { service.discardDeleted(deleted); return }
            deletedUndo = deleted; undoSearchEdited = false
            showNotice(fav ? L("已取消收藏，按 ⌘Z 撤销") : L("已删除，按 ⌘Z 撤销"), duration: 6)
        }
    }

    private func confirmClear() { confirmClearHistory(in: window.isVisible ? window : nil) }
    func confirmClearHistory(in hostWindow: NSWindow?) {
        preview.close(); actions.confirmClearHistory(in: hostWindow) { [weak self] in self?.discardUndo(); self?.clearNotice() }
    }
    private func openSettings() { guard service.isIdle else { return }; preview.close(); onShowSettings?() }
    private func openSystemSettings(_ action: () throws -> Void) { hide(); do { try action() } catch { onError?(L("无法打开系统设置"), error) } }
    private func confirmArchive() {
        guard service.canArchiveAfterFailure else { return }
        let ticket = presentation.ticket
        NSAlert.confirmDestructive(title: L("归档旧数据库并重新开始？"),
                                   message: L("原数据库将保留在归档文件中。重新开始后，历史记录和收藏将显示为空。"),
                                   confirmTitle: L("归档并重新开始"), in: window) { [weak self] in
            if let self, presentation.isCurrent(ticket) { service.archiveAndRestart() }
        }
    }

    func clearNotice() { noticeWork?.cancel(); noticeWork = nil; guard currentNotice != nil else { return }; currentNotice = nil; updateOperation() }
    func showNotice(_ message: String, isError: Bool = false, duration: TimeInterval? = 2.5, entryID: String? = nil) {
        guard window.isVisible, !message.isEmpty else { return }
        noticeWork?.cancel(); noticeWork = nil; currentNotice = (message, isError, entryID); updateOperation()
        if let duration { afterMain(duration, work: &noticeWork) { [weak self] in self?.clearNotice() } }
    }
    func updateOperation() {
        let op = view.operation, msg = service.busy ? L("正在处理…") : (currentNotice?.message ?? "")
        let color: NSColor = !service.busy && currentNotice?.isError == true ? .systemRed : .secondaryLabelColor
        if op.textColor != color { op.textColor = color }
        setIfChanged(&op.stringValue, msg)
        let hidden = msg.isEmpty, changed = setIfChanged(&op.isHidden, hidden)
        if changed || !hidden { updateMinimumHeight() }
        if changed && window.isVisible { resizeToFitHistory() }
    }
}
