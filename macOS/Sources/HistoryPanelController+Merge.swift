import AppKit

@MainActor
final class MergeBar {
    let count = NSTextField.makeLabel(size: 11, weight: .medium, lines: 1)
    let format = NSPopUpButton(frame: .zero, pullsDown: false)
    let reverse = NSButton.rounded("⇅"), edit = NSButton.rounded(L("编辑"))
    let submit = NSButton.rounded(L("合并粘贴")), cancel = NSButton.rounded("×")
    let row: NSStackView

    init() {
        format.addItems(withTitles: [L("换行"), L("逗号"), L("空格"), L("无分隔"), "SQL IN", L("JSON 数组"), L("自定义…")])
        format.setAccessibilityLabel(L("合并格式"))
        reverse.toolTip = L("反转顺序")
        cancel.toolTip = L("退出多选")
        reverse.setAccessibilityLabel(reverse.toolTip)
        cancel.setAccessibilityLabel(cancel.toolTip)
        count.compressLow()
        for button in [format, reverse, edit, submit, cancel] {
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11)
        }
        submit.bezelColor = .controlAccentColor
        row = .make(spacing: 3, views: [count, NSStackView.spacer(), format, reverse, edit, submit, cancel])
        row.fixSize(height: 26)
    }
}

extension HistoryPanelController {
    func bindMergeControls() {
        table.toggleMerge = { [weak self] in self?.toggleMerge(row: $0) }
        let bar = view.mergeBar
        for button in [bar.format, bar.reverse, bar.edit, bar.submit, bar.cancel] {
            button.target = self
            button.action = #selector(mergeAction(_:))
        }
    }

    func configureMergeRow(_ cell: SelectableRowCell, entry: Entry, row: Int) {
        let enabled: Bool = if case .text = entry.content { true } else { !table.mergeMode }
        cell.alphaValue = enabled ? 1 : 0.45
        cell.toolTip = enabled ? nil : L("仅支持合并文本。")
        let index = mergeSelection.ids.firstIndex(of: entry.id)
        cell.shortcut.stringValue = table.mergeMode ? index.map { String($0 + 1) } ?? "" : keyboard.number.label(for: row)
        cell.shortcut.font = table.mergeMode ? .monospacedDigitSystemFont(ofSize: 13, weight: .bold) : SelectableRowCell.shortcutFont
        cell.setAccessibilityValue(index.map { L("第 %ld 项", $0 + 1) } ?? "")
    }

    func updateMergeBar() {
        let bar = view.mergeBar, ids = mergeSelection.ids
        table.mergeMode = !ids.isEmpty
        view.footer.isHidden = table.mergeMode
        bar.row.isHidden = !table.mergeMode
        guard table.mergeMode else { return }
        let visible = Set(content.entries.map(\.id))
        let hidden = ids.filter { !visible.contains($0) }.count
        bar.count.stringValue = hidden == 0 ? L("已选 %ld 条", ids.count) : L("已选 %ld · 隐藏 %ld", ids.count, hidden)
        bar.count.toolTip = bar.count.stringValue
        bar.submit.title = settings.directPaste ? L("合并粘贴") : L("合并复制")
        if let index = MergeFormat.allCases.firstIndex(of: settings.mergeFormat) { bar.format.selectItem(at: index) }
        for button in [bar.reverse, bar.format, bar.edit, bar.submit] { button.isEnabled = isInteractive && !mergeRequest.isPending }
    }

    private func selectionChanged() {
        mergeRequest.invalidate()
        keyRouter.cancelPending()
        updateMergeBar()
        table.reloadData()
    }

    func endMerge() {
        guard table.mergeMode else { return }
        mergeSelection = MergeSelection()
        selectionChanged()
    }

    func reconcileMerge() {
        let count = mergeSelection.ids.count
        mergeSelection.retain(Set(currentList.map(\.id)))
        if count != mergeSelection.ids.count {
            selectionChanged()
            showNotice(L("已移除不可用的选中记录。"))
        }
    }

    func toggleMerge(row: Int) {
        guard isInteractive, content.entries.indices.contains(row) else { return }
        let entry = content.entries[row]
        guard case .text = entry.content else { showNotice(L("仅支持合并文本。")); return }
        preview.close()
        cancelOCR()
        transformRequest.invalidate()
        mergeSelection.toggle(entry.id)
        selectionChanged()
        table.select(row: row)
    }

    @objc private func mergeAction(_ sender: NSButton) {
        let bar = view.mergeBar
        switch sender {
        case bar.cancel: endMerge()
        case bar.reverse: mergeSelection.reverse(); selectionChanged()
        case bar.submit, bar.edit: submitMerge(edit: sender === bar.edit)
        case bar.format:
            guard MergeFormat.allCases.indices.contains(bar.format.indexOfSelectedItem) else { return }
            let selected = MergeFormat.allCases[bar.format.indexOfSelectedItem]
            if selected == .custom {
                updateMergeBar()
                promptText(title: L("自定义分隔符"), value: customSeparator) { [weak self] text in
                    self?.customSeparator = text
                    self?.settings.mergeFormat = .custom
                    self?.updateMergeBar()
                }
            } else { settings.mergeFormat = selected }
        default: break
        }
    }

    func submitMerge(edit: Bool) {
        guard table.mergeMode, isInteractive, !mergeRequest.isPending, window.attachedSheet == nil else { return }
        let format = settings.mergeFormat, separator = customSeparator
        if format == .custom && separator.isEmpty {
            promptText(title: L("自定义分隔符"), value: "") { [weak self] value in
                guard let self, !value.isEmpty else { return }
                customSeparator = value
                submitMerge(edit: edit)
            }
            return
        }
        let entries = Dictionary(uniqueKeysWithValues: currentList.map { ($0.id, $0.content) })
        let texts = mergeSelection.ids.compactMap { id -> String? in
            if case let .text(value)? = entries[id] { return value }
            return nil
        }
        guard texts.count == mergeSelection.ids.count else { reconcileMerge(); return }
        let ticket = mergeRequest.begin()
        updateMergeBar()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try format.combine(texts, custom: separator) }
            DispatchQueue.main.async { [weak self] in
                guard let self, mergeRequest.isCurrent(ticket) else { return }
                mergeRequest.invalidate()
                updateMergeBar()
                guard isActiveWindow, window.attachedSheet == nil else { return }
                switch result {
                case .failure(let error): showError(error)
                case .success(let text):
                    if edit { presentPasteEditor(text) }
                    else if !service.copyText(text, onFailure: showError, completion: returnAfterCopy()) {
                        showNotice(L("历史记录尚未就绪，请稍后再试。"), isError: true)
                    }
                }
            }
        }
    }

    func editFavoriteName(remove: Bool) {
        guard favorites, isInteractive, let entry = selected else { return }
        let save: (String) -> Void = { [weak self] name in
            guard let self else { return }
            if !service.perform(L("重命名…"), action: { store, _ in
                try store.setFavoriteName(name, for: entry.id)
            }, onFailure: showError) {
                showNotice(L("历史记录尚未就绪，请稍后再试。"), isError: true)
            }
        }
        if remove { save("") }
        else { promptText(title: entry.favoriteName == nil ? L("设置名称…") : L("重命名…"), value: entry.favoriteName ?? "", submit: save) }
    }

    private func promptText(title: String, value: String, submit: @escaping (String) -> Void) {
        guard window.attachedSheet == nil else { return }
        preview.close()
        let alert = NSAlert(), input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.messageText = title
        input.usesSingleLineMode = true
        input.stringValue = value
        input.setAccessibilityLabel(title)
        alert.accessoryView = input
        alert.addButton(withTitle: L("确定"))
        alert.addButton(withTitle: L("取消"))
        alert.window.initialFirstResponder = input
        alert.window.sharingType = window.sharingType
        let ticket = presentation.ticket
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, presentation.isCurrent(ticket), response == .alertFirstButtonReturn else { return }
            submit(input.stringValue)
        }
    }
}
