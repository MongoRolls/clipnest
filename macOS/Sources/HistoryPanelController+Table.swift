import AppKit

extension HistoryPanelController: NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation, NSMenuDelegate {
    func numberOfRows(in _: NSTableView) -> Int { content.count }
    func tableView(_: NSTableView, heightOfRow row: Int) -> CGFloat { content.rowHeight(at: row) }

    func tableView(_ t: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        if let cmds = content.commands {
            let c = cmds[row], cell = t.reuse(PanelCommandCell.reuseIdentifier) { PanelCommandCell(frame: .zero) }
            cell.configure(command: c, title: c.title(in: commandContext), shortcut: keyboard.number.label(for: row))
            return cell
        }
        if let transforms = content.transforms {
            let cell = t.reuse(PanelCommandCell.reuseIdentifier) { PanelCommandCell(frame: .zero) }
            cell.configure(title: transforms[row].title, alias: "", shortcut: keyboard.number.label(for: row))
            return cell
        }
        let e = content.entries[row]
        if let name = e.favoriteName, favorites {
            let cell = t.reuse(NamedFavoriteCell.reuseIdentifier) { NamedFavoriteCell(frame: .zero, reuseIdentifier: NamedFavoriteCell.reuseIdentifier) }
            cell.configure(name: name, entry: e, summary: content.ocrSnippet(for: e.id)?.text ?? e.preview)
            configureMergeRow(cell, entry: e, row: row)
            return cell
        }
        // 文本与图片行分池复用，避免跨类型切换缩略图约束。
        let id = e.thumbnail != nil ? HistoryCell.imageReuseIdentifier : HistoryCell.textReuseIdentifier
        let cell = t.reuse(id) { HistoryCell(frame: .zero, reuseIdentifier: id) }
        cell.configure(entry: e, row: row, isFavorite: service.favoriteIDs.contains(e.id), inFavoritesList: favorites,
                       numberShortcut: keyboard.number, highlightRanges: content.highlights(for: e.id), ocrSnippet: content.ocrSnippet(for: e.id))
        configureMergeRow(cell, entry: e, row: row)
        return cell
    }
    func tableView(_ t: NSTableView, rowViewForRow _: Int) -> NSTableRowView? { t.reuse(HistoryRowView.reuseIdentifier) { HistoryRowView() } }

    private var canReorder: Bool { favorites && !table.mergeMode && content.commands == nil && isInteractive }
    private func validDrop(_ info: NSDraggingInfo, in t: NSTableView, row: Int) -> Bool {
        canReorder && (info.draggingSource as? NSTableView) === t && (0...content.entries.count).contains(row)
    }

    func tableView(_: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard canReorder, content.entries.indices.contains(row) else { return nil }
        let item = NSPasteboardItem()
        return item.setString(content.entries[row].id, forType: Self.favoriteDragType) ? item : nil
    }
    func tableView(_: NSTableView, draggingSession _: NSDraggingSession, willBeginAt _: NSPoint, forRowIndexes _: IndexSet) {
        table.draggedSinceMouseDown = true; preview.cancelHoverAndCloseIfHover()
    }
    func tableView(_ t: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation _: NSTableView.DropOperation) -> NSDragOperation {
        guard validDrop(info, in: t, row: row) else { return [] }
        t.setDropRow(row, dropOperation: .above); return .move
    }
    func tableView(_ t: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
        let entries = content.entries
        guard validDrop(info, in: t, row: row), op == .above,
              let id = info.draggingPasteboard.string(forType: Self.favoriteDragType),
              let src = entries.firstIndex(where: { $0.id == id }) else { return false }
        if row == src || row == src + 1 { return true }
        let atEnd = row == entries.count
        service.moveFavorite(id, relativeTo: entries[atEnd ? row - 1 : row].id, insertAfter: atEnd, onFailure: showError)
        return true
    }
    func tableViewSelectionDidChange(_: Notification) {
        transformRequest.invalidate()
        if !syncing { checkSelectedEntry() }
    }
    func checkSelectedEntry() {
        let id = selected?.id
        if !followPreview { preview.closeIfMismatch(selectedID: id) }
        if (ocrEntryID != nil && ocrEntryID != id) || (currentNotice?.entryID != nil && currentNotice?.entryID != id) { cancelOCR() }
    }

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu(), act = #selector(menuAction(_:))
        menu.delegate = self
        func add(_ t: String, _ tag: MenuTag, _ s: PanelShortcut? = nil) { menu.add(t, target: self, action: act, shortcut: s, tag: tag.rawValue) }
        add(L("复制"), .copy); add(L("按纯文本粘贴吧"), .plainText); add(L("提取图中文字"), .imageText)
        add(L("编辑后粘贴…"), .editText)
        add(L("设置名称…"), .rename)
        add(L("移除名称"), .removeName)
        add(L("转换操作"), .transform)
        for (s, tag) in [(PanelShortcut.pin, MenuTag.pin), (.favorite, .favorite), (.delete, .delete)] { add(s.menuTitle, tag, s) }
        let sep = NSMenuItem.separator(); sep.tag = MenuTag.ignoreSep.rawValue; menu.addItem(sep); add("", .ignoreApp)
        return menu
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool { item.menu === contextMenu ? (isInteractive && selected != nil) : true }
    func menuWillOpen(_ menu: NSMenu) { if menu === table.menu { preview.cancelHoverAndCloseIfHover() } }
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === table.menu else { return }
        func item(_ tag: MenuTag) -> NSMenuItem? { menu.item(withTag: tag.rawValue) }
        let e = selected
        item(.rename)?.isHidden = !favorites || e == nil
        item(.rename)?.title = e?.favoriteName == nil ? L("设置名称…") : L("重命名…")
        item(.removeName)?.isHidden = !favorites || e?.favoriteName == nil
        if let parent = item(.transform) {
            parent.isHidden = e == nil
            parent.submenu = e.map(transformMenu(for:))
        }
        let isText: Bool = if case .text? = e?.content { true } else { false }
        let isImg: Bool = if case .image? = e?.content { true } else { false }
        item(.plainText)?.isHidden = !isText
        item(.editText)?.isHidden = !isText
        item(.editText)?.title = settings.directPaste ? L("编辑后粘贴…") : L("编辑后复制…")
        if isText { item(.plainText)?.title = settings.plainTextByDefault ? L("保留格式复制") : L("按纯文本粘贴吧") }
        item(.imageText)?.isHidden = !isImg; item(.pin)?.isHidden = e.map(PinWindowManager.canPin) != true; item(.delete)?.isHidden = favorites
        item(.favorite)?.title = e.map { service.favoriteIDs.contains($0.id) } == true ? L("取消收藏") : L("收藏")
        let app = e?.sourceAppBundleID.flatMap { settings.ignoredBundleIDs.contains($0) ? nil : $0 }
        item(.ignoreSep)?.isHidden = app == nil; item(.ignoreApp)?.isHidden = app == nil
        if let app { item(.ignoreApp)?.title = L("忽略来自「%@」的记录", AppMetadataCache.shared.displayName(for: app)) }
    }
}
