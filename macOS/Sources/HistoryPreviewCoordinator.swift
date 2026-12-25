import AppKit
import Carbon

final class ContentPreviewController: NSViewController {
    let entryID: String
    private let tagButton = NSButton.rounded("")
    private weak var focusTarget: NSView?
    private let textButton = NSButton.rounded("")
    private var contentBottom: NSLayoutConstraint!, imageView: NSImageView?, recognizing = false, displayedText: String?
    var onRecognize, onRequestClose: (() -> Void)?
    var onEditTags: (() -> Void)?
    var onCopyText: ((String) -> Void)?, onHoverChange: ((Bool) -> Void)?
    var actionsEnabled = true { didSet { syncTextButton(); tagButton.isEnabled = actionsEnabled } }

    init(entry: Entry, isFavorite: Bool = false, image: CGImage?) {
        entryID = entry.id; super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 360, height: image == nil ? 300 : 340)
        let root = PreviewHoverTrackingView(frame: NSRect(origin: .zero, size: preferredContentSize))
        root.onHoverChange = { [weak self] in self?.onHoverChange?($0) }; view = root
        let kind: String = if case let .image(w, h) = entry.content { L("图片 · %ld × %ld 像素", w, h) } else { entry.content.label }
        let date = DateFormatter.historyDate(entry.date)
        var title = isFavorite ? L("%@ · %@ · 已收藏", kind, date) : "\(kind) · \(date)"
        if let app = entry.sourceAppBundleID { title += " · \(AppMetadataCache.shared.displayName(for: app))" }
        let heading = NSTextField.makeLabel(title, size: 11, color: .secondaryLabelColor); heading.compressLow()
        let header = NSStackView(views: [heading]), content: NSView
        heading.lineBreakMode = .byTruncatingTail
        tagButton.controlSize = .small
        tagButton.target = self; tagButton.action = #selector(editTags)
        tagButton.widthAnchor.constraint(lessThanOrEqualToConstant: 110).isActive = true
        updateTags(entry.tags)
        header.addArrangedSubview(tagButton)
        if let image {
            (textButton.controlSize, textButton.target, textButton.action) = (.small, self, #selector(textAction))
            if entry.ocrText == "" { displayedText = "" }
            syncTextButton(entry.ocrText == "" ? L("未识别到文字") : (entry.ocrText == nil ? L("提取文字") : L("查看文字")))
            header.addArrangedSubview(NSStackView.spacer()); header.addArrangedSubview(textButton)
            let iv = NSImageView(image: NSImage(cgImage: image, size: .zero)); iv.imageScaling = .scaleProportionallyDown
            (imageView, content) = (iv, iv)
            focusTarget = textButton
        } else {
            let (scroll, text) = NSScrollView.readOnlyText(entry.content.detail, width: 328)
            content = scroll; focusTarget = text
        }
        contentBottom = root.pinColumn(header, content, insetX: 16, top: 14, gap: 10, bottom: 16)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func editTags() { onEditTags?() }
    func updateTags(_ tags: [String]) {
        tagButton.title = tags.isEmpty ? L("编辑标签") : tags.joined(separator: "、")
        tagButton.toolTip = tags.joined(separator: "、")
        tagButton.setAccessibilityLabel(L("编辑标签"))
        tagButton.setAccessibilityValue(tags.joined(separator: "、"))
        tagButton.lineBreakMode = .byTruncatingTail
    }
    func focusContent() {
        if let target = focusTarget, let window = view.window {
            window.makeKey()
            if !window.makeFirstResponder(target) { window.makeFirstResponder(tagButton) }
            if let focused = window.firstResponder { NSAccessibility.post(element: focused, notification: .focusedUIElementChanged) }
        }
    }

    func updateImage(_ image: CGImage) { imageView?.image = NSImage(cgImage: image, size: .zero) }
    override func cancelOperation(_ sender: Any?) { onRequestClose?() }
    @objc private func textAction() { if let text = displayedText { if !text.isEmpty { onCopyText?(text) } } else { onRecognize?() } }
    private func syncTextButton(_ title: String? = nil) {
        if let title { textButton.title = title }
        textButton.isEnabled = actionsEnabled && !recognizing && displayedText != ""
    }
    func setRecognizing(_ value: Bool) { recognizing = value; syncTextButton(value ? L("正在识别…") : L("提取文字")) }
    func showRecognizedText(_ value: String) {
        guard displayedText == nil else { return }
        recognizing = false; displayedText = value
        syncTextButton(value.isEmpty ? L("未识别到文字") : L("复制文字"))
        guard !value.isEmpty else { return }
        let scroll = NSScrollView.readOnlyText(value, width: 328).scroll
        focusTarget = scroll.documentView
        scroll.setAccessibilityLabel(L("图中文字"))
        view.add(scroll); scroll.pinX(to: view, inset: 16); scroll.fixSize(height: 128)
        contentBottom.constant -= 136
        scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16).isActive = true
        preferredContentSize.height += 136
    }
}

private final class PreviewHoverTrackingView: NSView {
    private var tracker: NSTrackingArea?
    var onHoverChange: ((Bool) -> Void)?
    override func updateTrackingAreas() { super.updateTrackingAreas(); installTrackingArea(&tracker, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect]) }
    override func mouseEntered(with _: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with _: NSEvent) { onHoverChange?(false) }
}

@MainActor
final class HistoryPreviewCoordinator: NSObject, NSPopoverDelegate {
    enum Trigger { case hover, manual }
    static let hoverDelay: TimeInterval = 1.2, dismissGrace: TimeInterval = 0.22

    private let service: HistoryService, popover = NSPopover()
    private(set) var entryID: String?
    private var trigger: Trigger?, imageReq = RequestGuard(), textReq = RequestGuard(), hoverEntryID: String?
    // hoverEntryID != nil 表示悬停展开定时器，为 nil 表示离表/离弹窗收起宽限定时器，两者互斥。
    private var hoverWork: DispatchWorkItem?, insidePopover = false, presenting = false
    private weak var anchorWindow: NSWindow?
    private var keyboardMonitor: Any?
    var privacyEnabled = false { didSet { applyWindowSharing() } }
    private func applyWindowSharing() { popoverWindow?.sharingType = privacyEnabled ? .none : .readOnly }

    private var controller: ContentPreviewController? { popover.contentViewController as? ContentPreviewController }
    private var popoverWindow: NSWindow? { popover.contentViewController?.view.window }
    private var canAutoDismiss: Bool { trigger == .hover && hasPreview && !insidePopover && !textReq.isPending }
    var hasPreview: Bool { imageReq.isPending || popover.isShown }
    var isManualPreview: Bool { hasPreview && trigger == .manual }
    func enterManualPreview() -> Bool {
        guard isManualPreview, popover.isShown, let controller else { return false }
        if keyboardMonitor == nil {
            // 仅处理当前预览窗口内的 Esc，其他事件继续沿 AppKit 响应链分发。
            keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.popoverWindow, event.window === window,
                      Int(event.keyCode) == kVK_Escape, !window.isComposingText else { return event }
                self.controller?.onRequestClose?()
                return nil
            }
        }
        controller.focusContent()
        return true
    }
    var locksHoverSelection: Bool { isManualPreview || insidePopover || textReq.isPending }
    var onError: ((String, Error) -> Void)?, onCopiedText: (() -> Void)?

    init(service: HistoryService) {
        self.service = service; super.init()
        // 显式管理收起时机，避免显示后归还主面板焦点时被 .transient 自动关闭。
        popover.behavior = .applicationDefined; popover.delegate = self
    }

    private func clearWork() { hoverWork?.cancel(); hoverWork = nil; hoverEntryID = nil }
    private func cancelDismiss() { if hoverEntryID == nil { clearWork() } }
    private func schedule(_ delay: TimeInterval, entryID: String? = nil, _ body: @escaping @MainActor () -> Void) {
        hoverEntryID = entryID; afterMain(delay, work: &hoverWork, body)
    }

    func scheduleHover(entry: Entry, isFavorite: Bool, in table: NSTableView, canDisplay: @escaping () -> Bool) {
        guard !locksHoverSelection else { return }
        if hasPreview && entryID == entry.id { cancelDismiss(); return }
        if hoverEntryID == entry.id && hoverWork != nil { return }
        if hasPreview && trigger == .hover && entryID != entry.id { close() }
        schedule(Self.hoverDelay, entryID: entry.id) { [weak self, weak table] in
            guard let self, let table, hoverEntryID == entry.id, !locksHoverSelection, canDisplay() else { return }
            clearWork(); show(entry: entry, isFavorite: isFavorite, in: table, trigger: .hover, toggle: false, canDisplay: canDisplay)
        }
    }
    func cancelHoverSchedule() { if hoverEntryID != nil { clearWork() } }
    func cancelHoverAndCloseIfHover() { clearWork(); if trigger == .hover { close() } }
    func hoverExitedTable() { cancelHoverSchedule(); if canAutoDismiss { scheduleDismiss() } }

    private func scheduleDismiss() {
        schedule(Self.dismissGrace) { [weak self] in
            guard let self, canAutoDismiss, popoverWindow?.frame.contains(NSEvent.mouseLocation) != true else { return }
            close()
        }
    }

    func show(entry: Entry, isFavorite: Bool = false, in table: NSTableView,
              trigger: Trigger = .manual, toggle: Bool = false, canDisplay: @escaping () -> Bool) {
        clearWork()
        if hasPreview && entryID == entry.id {
            if toggle { close(); return }
            if trigger == .manual && self.trigger == .hover { self.trigger = .manual }
            return
        }
        imageReq.invalidate(); textReq.invalidate(); entryID = entry.id; self.trigger = trigger
        guard case .image = entry.content else { display(entry, isFavorite: isFavorite, image: nil, in: table); return }
        if let thumb = entry.thumbnail, canDisplay() { display(entry, isFavorite: isFavorite, image: thumb, in: table) }
        let req = imageReq.begin()
        service.previewImage(for: entry.id) { [weak self, weak table] result in
            guard let self, imageReq.isCurrent(req), entryID == entry.id else { return }
            imageReq.invalidate()
            guard let table, canDisplay() else { close(); return }
            switch result {
            case .success(let img):
                if popover.isShown, let vc = controller, vc.entryID == entry.id { vc.updateImage(img) }
                else { display(entry, isFavorite: isFavorite, image: img, in: table) }
            case .failure(let e): close(); onError?(L("预览图片"), e)
            }
        }
    }

    private func clearState(clearContent: Bool) {
        if let monitor = keyboardMonitor { NSEvent.removeMonitor(monitor); keyboardMonitor = nil }
        imageReq.invalidate(); textReq.invalidate()
        (entryID, trigger, insidePopover, anchorWindow) = (nil, nil, false, nil)
        if clearContent { popover.contentViewController = nil }
    }
    func close() { clearWork(); let shown = popover.isShown; clearState(clearContent: !shown); if shown { popover.performClose(nil) } }
    func closeIfLoading() { cancelHoverSchedule(); if !presenting && !(popover.isShown && popoverWindow?.isKeyWindow == true) && imageReq.isPending { close() } }
    func updateAvailability() { controller?.actionsEnabled = service.isIdle }
    func closeIfMismatch(selectedID: String?) {
        if let hoverEntryID, hoverEntryID != selectedID { cancelHoverSchedule() }
        if hasPreview && entryID != selectedID { close() }
    }
    private func restoreKeyFocus(to w: NSWindow?) { if let w, w.isVisible, NSApp.isActive, !w.isKeyWindow { w.makeKey() } }
    func popoverDidShow(_: Notification) { applyWindowSharing(); if !insidePopover && keyboardMonitor == nil { restoreKeyFocus(to: anchorWindow) } }
    func popoverDidClose(_: Notification) { guard !popover.isShown else { return }; cancelDismiss(); clearState(clearContent: true) }

    private func preferredEdge(for table: NSTableView) -> NSRectEdge {
        guard let w = table.window, let v = w.screen?.visibleFrame else { return .maxX }
        let right = v.maxX - w.frame.maxX
        return right < 380 && (w.frame.minX - v.minX) > right ? .minX : .maxX
    }
    private func isActive(_ vc: ContentPreviewController, for id: String) -> Bool { service.isIdle && entryID == id && popover.isShown && controller === vc }

    private func display(_ entry: Entry, isFavorite: Bool, image: CGImage?, in table: NSTableView) {
        let row = table.selectedRow
        guard (0..<table.numberOfRows).contains(row) else { close(); return }
        table.scrollRowToVisible(row)
        let rect = table.rect(ofRow: row)
        guard !rect.isEmpty else { close(); return }
        popover.appearance = table.window?.appearance
        let vc = ContentPreviewController(entry: entry, isFavorite: isFavorite, image: image)
        vc.onHoverChange = { [weak self] inside in
            guard let self else { return }
            insidePopover = inside
            if inside { cancelDismiss() } else if canAutoDismiss { scheduleDismiss() }
        }
        vc.onRequestClose = { [weak self, weak table] in
            let parent = self?.anchorWindow
            self?.close(); self?.restoreKeyFocus(to: parent)
            if let table { parent?.makeFirstResponder(table) }
        }
        vc.onEditTags = { [weak self, weak vc] in
            guard let self, let vc, let parent = anchorWindow, isActive(vc, for: entry.id),
                  parent.attachedSheet == nil else { return }
            trigger = .manual
            let current = service.entries.first { $0.id == entry.id } ?? service.favorites.first { $0.id == entry.id }
            let alert = NSAlert()
            alert.messageText = L("编辑标签")
            alert.informativeText = L("每行输入一个标签，可用 tag: 或 标签: 搜索。")
            alert.addButton(withTitle: L("保存")); alert.addButton(withTitle: L("取消"))
            let (scroll, text) = NSScrollView.readOnlyText((current?.tags ?? []).joined(separator: "\n"), width: 300)
            text.isEditable = true; text.isRichText = false
            scroll.frame.size = NSSize(width: 300, height: 100)
            alert.accessoryView = scroll; alert.window.initialFirstResponder = text
            alert.window.sharingType = privacyEnabled ? .none : .readOnly
            alert.beginSheetModal(for: parent) { [weak self, weak vc, weak parent] response in
                guard response == .alertFirstButtonReturn, let self, service.isIdle else { return }
                let tags = text.string.components(separatedBy: .newlines)
                service.setTags(tags, for: entry.id, onFailure: { [weak parent] error in
                    if let parent, parent.isVisible { NSAlert(error: error).beginSheetModal(for: parent) }
                }, completion: { vc?.updateTags($0) })
            }
        }
        if image != nil { bindImageActions(vc, id: entry.id) }
        let parent = table.window, wasKey = parent?.isKeyWindow == true
        anchorWindow = parent; presenting = true; defer { presenting = false }
        popover.contentViewController = vc; popover.contentSize = vc.preferredContentSize; updateAvailability()
        if popover.isShown { popover.positioningRect = rect }
        else { popover.show(relativeTo: rect, of: table, preferredEdge: preferredEdge(for: table)) }
        applyWindowSharing()
        // 弹窗展开后立即归还主面板键盘焦点，保留搜索输入与列表悬停跟踪。
        if wasKey { restoreKeyFocus(to: parent) }
    }

    private func bindImageActions(_ vc: ContentPreviewController, id: String) {
        vc.onRecognize = { [weak self, weak vc] in
            guard let self, let vc, isActive(vc, for: id) else { return }
            trigger = .manual; cancelDismiss(); let req = textReq.begin(); vc.setRecognizing(true)
            service.recognizeImageText(for: id) { [weak self, weak vc] result in
                guard let self, let vc, textReq.isCurrent(req), popover.isShown else { return }
                textReq.invalidate()
                switch result {
                case .success(let text): vc.showRecognizedText(text); popover.contentSize = vc.preferredContentSize
                case .failure(let e): vc.setRecognizing(false); if !(e is CancellationError) { onError?(L("提取图中文字"), e) }
                }
            }
        }
        vc.onCopyText = { [weak self, weak vc] text in
            guard let self, let vc, isActive(vc, for: id) else { return }
            service.copyText(text, onFailure: { [weak self] in self?.onError?(L("复制文字"), $0) }, completion: { [weak self] _ in self?.onCopiedText?() })
        }
    }
}
