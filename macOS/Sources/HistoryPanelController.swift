import AppKit

@MainActor
final class HistoryPanelController: NSObject, NSWindowDelegate {
    enum MenuTag: Int { case copy = 1, plainText, imageText, pin, favorite, delete, ignoreSep, ignoreApp, transform, editText, rename, removeName }
    var mergeSelection = MergeSelection(), mergeRequest = RequestGuard()
    var customSeparator = ""
    struct RestorationState {
        let wasVisible, favorites, accessibilityHintNeeded: Bool
        let query: String
        let selection: PanelRowID?
    }

    static let favoriteDragType = NSPasteboard.PasteboardType("com.clipnest.favorite-id")

    let service: HistoryService, settings: AppSettings, actions: PanelActions, preview: HistoryPreviewCoordinator
    let searcher = HistorySearch(), keyRouter = PanelKeyRouter()
    private(set) lazy var showError: (Error) -> Void = { [weak self] in self?.showNotice($0.localizedDescription, isError: true) }
    var onShowSettings, onOpenKeyboardSettings, onOpenErrorLog, onPinClipboard: (() -> Void)?
    var onTogglePrivacy, onRestorePinInteraction: (() -> Void)?
    var commandContext = PanelCommandContext()
    var transformRequest = RequestGuard()
    var transformSelection: (entryID: String, query: String)?
    var onError: ((String, Error) -> Void)?, onPinEntry: ((Entry) -> Void)?
    var unregisteredHotKeyTitle: String? { didSet { if unregisteredHotKeyTitle != oldValue { updateBlockingBanner() } } }

    private(set) var keyboard: KeyboardSettings
    private(set) lazy var view = HistoryPanelView(
        listButton: FooterButton(.lists, target: self, action: #selector(buttonAction(_:))),
        clearButton: FooterButton(.clear, target: self, action: #selector(buttonAction(_:))))
    var window: HistoryWindow { view.window }
    var table: HistoryTableView { view.table }
    var search: NSSearchField { view.search }

    var favorites = false, accessibilityHintNeeded = false, followPreview = false, undoSearchEdited = false
    var pendingSelection: PanelRowID?, deletedUndo: HistoryStore.DeletedEntry?
    var noticeWork: DispatchWorkItem?, ocrGuard = RequestGuard(), ocrEntryID: String?
    var currentNotice: (message: String, isError: Bool, entryID: String?)?
    private(set) var content = PanelContent.entries([], highlights: [:]), presentation = RequestGuard(), syncing = false
    private(set) var previousApp: NSRunningApplication?
    private var pendingState: RestorationState?, hiddenSelection: PanelRowID?
    private var historyRev = 0, favoritesRev = 0, emptyRender: (Int, Bool, HistoryShortcut)?, resetOnResults = false
    private lazy var frames = PanelFrameController(window: window)
    lazy var contextMenu = makeContextMenu()

    var isInteractive: Bool { service.isIdle && !searcher.isPending }
    var isActiveWindow: Bool { window.isVisible && NSApp.isActive }
    var currentList: [Entry] { favorites ? service.favorites : service.entries }
    var selected: Entry? { content.entries.indices.contains(table.selectedRow) ? content.entries[table.selectedRow] : nil }
    private var trimmedQuery: String { search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var renderKey: (Int, Bool, HistoryShortcut) { (favorites ? favoritesRev : historyRev, favorites, keyboard.number) }
    private var isUnfiltered: Bool {
        service.ready && service.loadFailure == nil && content.commands == nil && content.emptyMessage == nil && content.entries.count == currentList.count
    }

    var restorationState: RestorationState {
        pendingState ?? RestorationState(wasVisible: isActiveWindow, favorites: favorites, accessibilityHintNeeded: accessibilityHintNeeded,
                                         query: search.stringValue, selection: pendingSelection ?? content.id(at: table.selectedRow) ?? hiddenSelection)
    }
    func restore(_ state: RestorationState) { pendingState = state; if state.wasVisible { showWindow(nil) } }

    init(service: HistoryService, settings: AppSettings) {
        (self.service, self.settings, keyboard) = (service, settings, settings.keyboard)
        actions = PanelActions(service: service); preview = HistoryPreviewCoordinator(service: service)
        super.init()
        let v = view, t = table, w = window
        w.applyAppearance(settings.appearance); w.delegate = self; w.keyAction = { [weak self] in self?.handleKey($0) ?? false }
        NotificationCenter.default.addObserver(self, selector: #selector(resignedActive), name: NSApplication.didResignActiveNotification, object: NSApp)
        applyPrivacy()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] {
            workspace.addObserver(self, selector: #selector(sessionLocked), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(sessionLocked), name: .init("com.apple.screenIsLocked"), object: nil)
        actions.onFailure = showError
        for b in [v.settingsButton, v.pausedBanner.actionButton, v.grantAccessibilityButton,
                  v.blockingBanner.actionButton, v.retryButton, v.logButton, v.archiveButton] {
            (b.target, b.action) = (self, #selector(buttonAction(_:)))
        }
        search.delegate = self
        (t.delegate, t.dataSource, t.target, t.action, t.menu) = (self, self, self, #selector(copyClickedRow), contextMenu)
        t.registerForDraggedTypes([Self.favoriteDragType])
        bindMergeControls()
        t.allowsHoverSelection = { [weak self] in self?.preview.locksHoverSelection == false }
        t.rowIDAtRow = { [weak self] in guard let self, !searcher.isPending else { return nil }; return content.id(at: $0) }
        bindPreviewHover()
        preview.onError = { [weak self] in self?.onError?($0, $1); self?.showNotice($1.localizedDescription, isError: true) }
        preview.onCopiedText = { [weak self] in self?.showNotice(L("已复制图中文字")) }
        updateKeyboard(keyboard); updateBanners(); updateControls()
        service.observeChanges(owner: self) { [weak self] in self?.serviceDidChange($0) }
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    func applyPrivacy() {
        window.sharingType = settings.windowPrivacy ? .none : .readOnly
        window.attachedSheet?.sharingType = window.sharingType
        preview.privacyEnabled = settings.windowPrivacy
    }
    @objc private func sessionLocked() {
        if window.isVisible { hide() } else { cancelPendingActions() }
    }
    func tearDown() {
        hide(); NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        (window.delegate, window.keyAction) = (nil, nil); window.close()
    }
    func updateAppearance() { window.applyAppearance(settings.appearance) }
    func refreshCommands() { if window.isVisible, content.commands != nil { refresh() } }
    func updatePausedState() { setBanner(view.pausedBanner, hidden: !settings.paused) }
    func updateBackground(_ image: NSImage?, intensity: Int) { view.surface.setBackground(image, intensity: intensity) }

    private func updateBanners() { updatePausedState(); updateAccessibilityBanner(); updateBlockingBanner() }
    private func setBanner(_ banner: NSView, hidden: Bool) {
        guard setIfChanged(&banner.isHidden, hidden) else { return }
        updateMinimumHeight(); if window.isVisible { resizeToFitHistory() }
    }
    func updateAccessibilityBanner() {
        // 仅在需要展示横幅时查 TCC，跳过正常唤起 IPC。
        if accessibilityHintNeeded, !settings.directPaste || actions.isAccessibilityGranted() { accessibilityHintNeeded = false }
        setBanner(view.accessibilityBanner, hidden: !accessibilityHintNeeded)
    }
    func updateBlockingBanner() {
        let b = view.blockingBanner; var shown = true
        if service.usesGeneralPasteboard && SystemAccess.clipboardStatus() == .denied {
            b.configure("hand.raised.slash.fill", L("剪贴板读取权限已被系统拒绝"), L("前往设置"), L("打开隐私与安全性"), tone: .critical)
        } else if let key = unregisteredHotKeyTitle {
            b.configure("keyboard.badge.exclamationmark", L("快捷键 %@ 注册失败，可能已被占用", key), L("打开设置"), L("打开快捷键设置"), tone: .warning)
        } else { shown = false }
        setBanner(b, hidden: !shown)
    }

    private func releaseHiddenContent() {
        guard content.count > 0 else { return }
        content = .entries([], highlights: [:]); emptyRender = nil; table.reloadData()
    }

    private func serviceDidChange(_ change: HistoryService.Change) {
        switch change {
        case .state:
            if service.busy { cancelOCR(); preview.closeIfLoading() }
            preview.updateAvailability(); updateControls()
        case .all:
            historyRev &+= 1; favoritesRev &+= 1; window.isVisible ? refresh() : releaseHiddenContent()
        case .history:
            historyRev &+= 1
            if !window.isVisible { releaseHiddenContent() } else if favorites { updateControls() } else { refresh() }
        case let .ocr(h, f):
            if h { historyRev &+= 1 }; if f { favoritesRev &+= 1 }
            guard favorites ? f : h else { return }
            guard window.isVisible else { releaseHiddenContent(); return }
            let q = trimmedQuery
            if q.isEmpty, content.commands == nil, content.entries.count == currentList.count {
                // 空搜索态不展示 OCR 文本，直接同步快照跳过整表重载。
                content = .entries(currentList, highlights: [:])
                if emptyRender != nil { emptyRender = renderKey }
            } else if !q.hasPrefix(">"), HistorySearch.includesImages(in: q) { refresh() }
        }
    }

    func updateKeyboard(_ next: KeyboardSettings) {
        let numChanged = keyboard.number != next.number
        keyboard = next; keyRouter.cancelPending()
        for tag in [MenuTag.plainText, .imageText] {
            guard let item = contextMenu.item(withTag: tag.rawValue) else { continue }
            item.keyEquivalent = keyboard.confirm.keyEquivalent; item.keyEquivalentModifierMask = keyboard.confirm.flags.union(.shift)
        }
        if window.isVisible && content.count > 0 && numChanged { table.reloadData(); if emptyRender != nil { emptyRender = renderKey } }
    }

    func cancelPendingActions(cancelSearch: Bool = true) {
        customSeparator = ""
        endMerge()
        transformRequest.invalidate()
        presentation.invalidate(); discardUndo(); cancelOCR(); clearNotice()
        if cancelSearch { searcher.cancel() }
        keyRouter.cancelPending(); preview.close()
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
    }

    func hide() {
        if let transformSelection { search.stringValue = transformSelection.query; self.transformSelection = nil }
        if window.isVisible || content.count > 0 { hiddenSelection = pendingSelection ?? content.id(at: table.selectedRow) }
        frames.endPresentation(); cancelPendingActions(); table.clearScrollPointer(); view.surface.clearRenderCache(); window.orderOut(nil)
    }

    @objc private func resignedActive() {
        // 失活主动 orderOut 防旧位置闪现；已隐藏时保留直接粘贴票据。
        if window.isVisible && NSApp.modalWindow == nil { hide() } else { frames.endPresentation() }
    }

    private func withoutSync(_ body: () -> Void) { syncing = true; body(); syncing = false }

    @objc func showWindow(_ sender: Any?) {
        let opening = frames.needsPosition, w = window
        if opening && w.isVisible { w.orderOut(nil) }
        // 单次读取前台应用供来源记录与返回目标复用。
        let front = NSWorkspace.shared.frontmostApplication
        service.observeClipboardSource(frontmostSystemBundleID: front?.bundleIdentifier)
        cancelPendingActions(cancelSearch: false); updateBanners()
        if let front, front.processIdentifier != getpid() { previousApp = front } else if opening { previousApp = nil }
        if opening {
            let cursor = NSEvent.mouseLocation; frames.endPresentation()
            let state = pendingState; (pendingState, hiddenSelection) = (nil, nil)
            favorites = state?.favorites ?? false; pendingSelection = state?.selection
            if let state { accessibilityHintNeeded = state.accessibilityHintNeeded; updateAccessibilityBanner() }
            let query = state?.query ?? ""; search.stringValue = query
            if query.isEmpty, pendingSelection == nil, isUnfiltered, let last = emptyRender, last == renderKey {
                searcher.cancel(); resetOnResults = false
                if content.count > 0 { withoutSync { table.select(row: 0); table.scrollRowToVisible(0) } }
                checkSelectedEntry(); updateControls()
            } else { refresh(resetSelection: true) }
            frames.begin(at: cursor, height: preferredHeight)
        }
        // 先让当前空间的面板成为关键窗口，激活时无需调出其他桌面上的设置窗口。
        w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); w.makeFirstResponder(search); search.selectText(nil)
    }

    func windowWillMove(_: Notification) { frames.willMove() }
    func windowShouldClose(_: NSWindow) -> Bool { hide(); return false }
    func windowDidResignKey(_: Notification) { keyRouter.cancelPending(); cancelOCR(); preview.closeIfLoading() }

    func refresh(resetSelection: Bool = false) {
        if table.mergeMode {
            if trimmedQuery.hasPrefix(">") { endMerge() }
            else { reconcileMerge() }
        }
        if resetSelection { transformRequest.invalidate() }
        if resetSelection { cancelOCR(); preview.close(); keyRouter.cancelPending(); resetOnResults = true }
        if let selection = transformSelection {
            if let entry = currentList.first(where: { $0.id == selection.entryID }) {
                searcher.cancel()
                let query = trimmedQuery
                let actions = EntryTransform.available(for: entry.content).filter {
                    query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.rawValue.localizedCaseInsensitiveContains(query)
                }
                render(.transforms(actions))
                return
            }
            transformSelection = nil
            search.stringValue = selection.query
        }
        searcher.filter(currentList, query: search.stringValue) { [weak self] in self?.applyResults($0) }
        table.isEnabled = isInteractive
        if searcher.isPending && content.count == 0 { view.emptyText.stringValue = L("正在搜索…") }
    }

    private func applyResults(_ result: HistorySearch.Result) {
        guard transformSelection == nil else { return }
        switch result {
        case let .entries(e, r, s): render(.entries(e, highlights: r, ocrSnippets: s))
        case let .commands(q):
            commandContext = makeCommandContext()
            render(.commands(PanelCommand.matching(q, context: commandContext)))
        case .invalidRegex: render(.message(L("正则表达式无效，请检查表达式和标志。")))
        case .regexTimedOut: render(.message(L("正则匹配时间过长，请缩小匹配范围。")))
        }
    }

    private func render(_ next: PanelContent) {
        let reset = resetOnResults, t = table; resetOnResults = false
        let selID = pendingSelection ?? (reset ? nil : content.id(at: t.selectedRow)); pendingSelection = nil
        let oldIdx = reset ? 0 : t.selectedRow, anchor = reset ? nil : t.scrollAnchor()
        content = next
        emptyRender = trimmedQuery.isEmpty && isUnfiltered ? renderKey : nil
        let n = content.count
        withoutSync {
            t.menu = content.isActionList ? nil : contextMenu; t.reloadData()
            guard n > 0 else { return }
            let rows = 0..<n, idx = selID.flatMap { id in rows.first { content.id(at: $0) == id } } ?? clamp(oldIdx, 0, n - 1)
            t.select(row: idx)
            if reset || selID != content.id(at: idx) { t.scrollRowToVisible(idx) }
            else if let anchor, let r = rows.first(where: { content.id(at: $0) == anchor.id }) {
                t.scroll(NSPoint(x: t.visibleRect.minX, y: t.rect(ofRow: r).minY + anchor.offset))
            }
        }
        checkSelectedEntry()
        t.setAccessibilityValue(content.isActionList ? L("%ld 个命令", n) : (favorites ? L("%ld 条收藏记录", n) : L("%ld 条历史记录", n)))
        updateControls(); resizeToFitHistory()
        let ticket = presentation.ticket
        keyRouter.deliverPending(while: { presentation.isCurrent(ticket) && window.isKeyWindow && service.isIdle }, perform: performKey)
    }

    private var preferredHeight: CGFloat { frames.height(for: content, extraHeight: extraChromeHeight, failed: service.loadFailure != nil) }
    func resizeToFitHistory() { frames.resize(to: preferredHeight) }

    private func updateControls() {
        updateMergeBar()
        let v = view, idle = service.isIdle, fav = favorites
        if setIfChanged(&table.isEnabled, isInteractive) { table.needsDisplay = true }
        updateOperation()
        let hideEmpty = content.count > 0; setIfChanged(&v.emptyText.isHidden, hideEmpty)
        if !hideEmpty {
            let msg = content.emptyMessage ?? (!service.ready ? (service.busy ? L("正在加载历史…") : "") :
                (currentList.isEmpty ? (fav ? L("右键历史记录或按 ⌘D 即可收藏，常用内容会显示在这里。") : L("还没有复制记录。复制文字、图片或文件后会显示在这里。")) : L("没有匹配的记录。")))
            setIfChanged(&v.emptyText.stringValue, msg)
        }
        setIfChanged(&search.placeholderString, content.transforms != nil ? L("搜索转换操作…") : (fav ? L("搜索收藏…") : L("搜索…")))
        search.setA11yLabel(fav ? L("搜索收藏记录") : L("搜索剪贴板历史"))
        table.setA11yLabel(content.isActionList ? L("面板命令") : (fav ? L("收藏记录") : L("剪贴板历史记录")))
        v.listButton.title = fav ? L("返回历史") : L("查看收藏")
        setIfChanged(&v.listButton.isEnabled, idle); setIfChanged(&v.clearButton.isEnabled, idle && !service.entries.isEmpty)
        setIfChanged(&v.settingsButton.isEnabled, idle)
        v.showFailure(service.loadFailure, canRetry: !service.busy && !service.quitting, canArchive: service.canArchiveAfterFailure)
    }

    private var extraChromeHeight: CGFloat {
        [view.pausedBanner, view.accessibilityBanner, view.blockingBanner].reduce(0) { $0 + ($1.isHidden ? 0 : 28) }
            + (view.operation.isHidden ? 0 : ceil(view.operation.intrinsicContentSize.height) + 4)
    }
    func updateMinimumHeight() { setIfChanged(&window.minSize.height, HistoryLayout.minimumHeight + extraChromeHeight) }
}
