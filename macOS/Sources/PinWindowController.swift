import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

@MainActor
final class PinWindowController: NSWindowController, NSWindowDelegate, NSMenuDelegate {
    enum Content { case image(CGImage), text(String, color: ClipboardColor?) }
    private static let filenameDate: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"; return f
    }()
    fileprivate static func darkPill(_ alpha: CGFloat) -> CGColor { NSColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: alpha).cgColor }

    let id = UUID(), isImagePin: Bool
    var sourceEntryID: String?
    private var savingFavorite = false
    var onPinText: ((String) -> Void)?
    private let imageIsOpaque: Bool, service: HistoryService, settings: AppSettings, baseSize: NSSize
    // 关闭贴图时置空以立刻释放大图 CGImage 与长文本引用。
    private(set) var content: Content?, currentZoom: CGFloat = 1, isClickThrough = false
    private var textFontSize: CGFloat = 13.5, closed = false, toastWork: DispatchWorkItem?, ocrToken: CancellationToken?
    private weak var toastBox: NSView?, toastLabel: NSTextField?, textView: NSTextView?, imageView: PinImageCanvasView?
    private weak var textSurface: PinTextSurfaceView?, overlay: PinClickThroughOverlayView?
    private(set) weak var textTitleLabel: NSTextField?, textCloseButton: NSButton?

    var onClose: ((UUID) -> Void)?, onCloseAll, onStateChange: (() -> Void)?, onError: ((String, Error) -> Void)?
    var currentOpacity: CGFloat { window?.alphaValue ?? 1 }

    init(content: Content, initialFrame: NSRect, service: HistoryService, settings: AppSettings) {
        (self.content, self.service, self.settings, baseSize) = (content, service, settings, initialFrame.size)
        let img: CGImage? = if case .image(let i) = content { i } else { nil }
        isImagePin = img != nil
        imageIsOpaque = img.map { [.none, .noneSkipLast, .noneSkipFirst].contains($0.alphaInfo) } ?? false
        let style: NSWindow.StyleMask = isImagePin ? [.borderless, .nonactivatingPanel] : [.borderless, .resizable, .nonactivatingPanel]
        let p = PinPanel(contentRect: initialFrame, styleMask: style, backing: .buffered, defer: false)
        (p.level, p.backgroundColor, p.appearance) = (.floating, imageIsOpaque ? .black : .clear, settings.appearance.nsAppearance)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.sharingType = settings.windowPrivacy ? .none : .readOnly
        (p.hidesOnDeactivate, p.isReleasedWhenClosed, p.isOpaque, p.hasShadow) = (false, false, imageIsOpaque, true)
        super.init(window: p)
        p.delegate = self; p.onKeyDown = { [weak self] in self?.handleKey($0) ?? false }
        buildContent(in: p, content: content); p.setFrame(initialFrame, display: true)
    }
    required init?(coder: NSCoder) { fatalError() }

    func applyAppearance(_ appearance: PanelAppearance) { window?.appearance = appearance.nsAppearance; textSurface?.updateBorder() }

    func relocalize() {
        updateTextHeader()
        let menu = makeContextMenu()
        imageView?.menu = menu; textView?.menu = menu; window?.contentView?.menu = menu
    }
    private func updateTextHeader() {
        textTitleLabel?.stringValue = L("置顶文本")
        guard let btn = textCloseButton else { return }
        let label = L("关闭贴图")
        btn.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: label)
        btn.setAccessibilityLabel(label)
    }

    func setZoom(_ value: CGFloat, showToast: Bool = true) {
        guard isImagePin, !closed, let w = window else { return }
        let minShort = min(baseSize.width, baseSize.height)
        let nextZoom = clamp(value, max(0.2, minShort > 0 ? min(1, 32 / minShort) : 0.2), 5)
        guard abs(nextZoom - currentZoom) > 0.001 else { return }
        currentZoom = nextZoom
        let nw = max(1, round(baseSize.width * nextZoom)), nh = max(1, round(baseSize.height * nextZoom))
        let frame = NSRect(x: round(w.frame.midX - nw / 2), y: round(w.frame.midY - nh / 2), width: nw, height: nh)
        CATransaction.withoutActions { w.setFrame(frame, display: true) }
        if showToast { self.showToast("\(Int(round(nextZoom * 100)))%") }
    }

    func setOpacity(_ value: CGFloat, showToast: Bool = true) {
        guard !closed, let w = window else { return }
        let next = clamp(value, 0.2, 1)
        guard abs(next - w.alphaValue) > 0.001 else { return }
        w.alphaValue = next
        if imageIsOpaque, setIfChanged(&w.isOpaque, next >= 0.999) {
            w.backgroundColor = w.isOpaque ? .black : .clear; w.invalidateShadow()
        }
        if showToast { self.showToast(L("不透明度 %d%%", Int(round(next * 100)))) }
    }

    func setClickThrough(_ enabled: Bool) {
        guard !closed, isClickThrough != enabled else { return }
        isClickThrough = enabled; window?.ignoresMouseEvents = enabled
        imageView?.isClickThrough = enabled; overlay?.isHidden = !enabled; onStateChange?()
        if enabled { showToast(L("已开启点击穿透，可在菜单栏恢复"), duration: 2.8) }
    }

    func closePin() { finishClose(closeWindow: true) }
    func windowWillClose(_: Notification) { finishClose(closeWindow: false) }

    private func finishClose(closeWindow: Bool) {
        guard !closed else { return }
        closed = true; let closeHandler = onClose
        onPinText = nil
        toastWork?.cancel(); toastWork = nil; ocrToken?.cancel()
        (ocrToken, content, onClose, onCloseAll, onStateChange, onError) = (nil, nil, nil, nil, nil, nil)
        imageView?.releaseContent()
        (window as? PinPanel)?.onKeyDown = nil; window?.delegate = nil; window?.contentView = nil
        if closeWindow { window?.orderOut(nil); window?.close() }
        closeHandler?(id)
    }

    private func buildContent(in panel: PinPanel, content: Content) {
        let menu = makeContextMenu()
        switch content {
        case .image(let cgImage):
            let canvas = PinImageCanvasView(image: cgImage, opaque: imageIsOpaque)
            canvas.onDoubleClick = { [weak self] in self?.closePin() }
            canvas.onScroll = { [weak self] in self?.handleScroll(deltaY: $0, precise: $1, flags: $2) }
            canvas.menu = menu; panel.contentView = canvas; panel.isMovableByWindowBackground = true; imageView = canvas
            installOverlay(in: canvas, radius: 0, trailing: 6, top: 6)
        case let .text(text, color):
            let surface = buildTextSurface(text: text, color: color, menu: menu)
            let root = panel.installMaterialSurface(cornerRadius: 12, content: surface)
            root.layer?.borderWidth = 1; root.menu = menu; textSurface = surface; surface.updateBorder()
            panel.minSize = NSSize(width: 220, height: 96); panel.isMovableByWindowBackground = false
            installOverlay(in: root, radius: 12, trailing: 30, top: 4)
        }
    }

    private func installOverlay(in host: NSView, radius: CGFloat, trailing: CGFloat, top: CGFloat) {
        let v = PinClickThroughOverlayView(radius: radius, trailing: trailing, top: top)
        v.isHidden = true; host.embed(v); overlay = v
    }

    private func buildTextSurface(text: String, color: ClipboardColor?, menu: NSMenu) -> PinTextSurfaceView {
        let box = PinTextSurfaceView(frame: NSRect(origin: .zero, size: baseSize)), header = PinDragHeaderView()
        header.onDoubleClick = { [weak self] in self?.closePin() }
        let title = NSTextField.makeLabel(size: 11, weight: .medium, color: .secondaryLabelColor), close = NSButton()
        close.isBordered = false; close.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        close.contentTintColor = .secondaryLabelColor; (close.target, close.action) = (self, #selector(closeAction))
        (textTitleLabel, textCloseButton) = (title, close); updateTextHeader()
        var items: [NSView] = [title, NSStackView.spacer(), close]
        if let color { let sw = ColorSwatchView(); sw.color = color.nsColor; sw.fixSize(width: ColorSwatchView.side, height: ColorSwatchView.side); items.insert(sw, at: 0) }
        header.embed(NSStackView.make(spacing: 8, insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8), views: items))
        header.fixSize(height: 28)
        // 传入初始容器宽度，避免大文本先按 0 宽折行排版后被 Auto Layout 撑开重排。
        let (scroll, tv) = NSScrollView.readOnlyText(text, width: max(180, baseSize.width - 20), autohidesScrollers: true)
        scroll.borderType = .noBorder; tv.font = .systemFont(ofSize: textFontSize)
        tv.textContainerInset = NSSize(width: 10, height: 6); tv.menu = menu; textView = tv
        box.pinColumn(header, scroll, bottom: 6)
        return box
    }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu(); menu.delegate = self
        func add(_ title: String, _ action: Selector, key: String = "", mods: NSEvent.ModifierFlags = [], tag: Int = 0) {
            menu.add(title, target: self, action: action, key: key, modifiers: mods, tag: tag)
        }
        if isImagePin {
            add(L("复制图片"), #selector(copyAction), key: "c", mods: .command)
            add(L("提取图中文字"), #selector(ocrAction))
            add(L("将图中文字固定到屏幕"), #selector(pinOCRTextAction))
            add(L("另存为 PNG…"), #selector(savePNGAction), key: "s", mods: .command)
            menu.addItem(.separator())
            add(L("恢复原始大小"), #selector(resetZoomAction), key: "1")
        } else { add(L("复制文字"), #selector(copyAction), key: "c", mods: .command) }
        add(L("收藏到 ClipNest"), #selector(favoriteAction))
        let opacityItem = NSMenuItem(title: L("不透明度"), action: nil, keyEquivalent: ""), sub = NSMenu()
        opacityItem.tag = 2
        for p in [100, 80, 60, 40] { sub.add("\(p)%", target: self, action: #selector(opacityPresetAction(_:)), tag: p) }
        opacityItem.submenu = sub; menu.addItem(opacityItem)
        add(L("点击穿透"), #selector(toggleClickThroughAction), tag: 1)
        menu.addItem(.separator())
        add(L("关闭贴图"), #selector(closeAction)); add(L("关闭全部贴图"), #selector(closeAllAction))
        menuNeedsUpdate(menu)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.item(withTag: 1)?.state = isClickThrough ? .on : .off
        let opacity = currentOpacity
        for opt in menu.item(withTag: 2)?.submenu?.items ?? [] { opt.state = abs(opacity - CGFloat(opt.tag) / 100) < 0.06 ? .on : .off }
    }

    private func handleScroll(deltaY: CGFloat, precise: Bool, flags: NSEvent.ModifierFlags) {
        guard abs(deltaY) > (precise ? 0.05 : 0.1) else { return }
        if flags.contains(.command) || flags.contains(.option) {
            setOpacity(currentOpacity + (precise ? clamp(deltaY, -30, 30) * 0.004 : (deltaY > 0 ? 0.05 : -0.05)))
        } else {
            setZoom(currentZoom * (precise ? exp(clamp(deltaY, -40, 40) * 0.006) : (deltaY > 0 ? 1.06 : 0.94)))
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if Int(event.keyCode) == kVK_Escape || (flags == .command && key == "w") { closePin(); return true }
        if flags == .command && key == "c" {
            if let tv = textView, tv.selectedRange().length > 0 { return false }
            copyAction(); return true
        }
        if isImagePin {
            if flags == .command && key == "s" { savePNGAction(); return true }
            guard flags.isEmpty, let zoom: CGFloat = switch key {
                case "1": 1; case "+", "=": currentZoom * 1.15; case "-": currentZoom / 1.15; default: nil
            } else { return false }
            setZoom(zoom); return true
        }
        guard flags == .command, let next: CGFloat = switch key {
            case "+", "=": textFontSize + 1.5; case "-": textFontSize - 1.5; case "0": 13.5; default: nil
        } else { return false }
        let size = clamp(next, 10, 28)
        if abs(size - textFontSize) > 0.01 { textFontSize = size; textView?.font = .systemFont(ofSize: size) }
        return true
    }

    private static func savePayload(_ prepare: @escaping @Sendable () throws -> Payload, label: String, toast: String, service: HistoryService,
                                    save: Bool, report: ((String, Error) -> Void)?, pin: PinWindowController?) {
        service.copyAndSavePayload(prepare, label: label, saveToHistory: save,
                                   onFailure: { report?(label, $0) }, completion: { [weak pin] in pin?.showToast(toast) })
    }

    @objc func copyAction() {
        guard !closed, let content else { return }
        // 提前捕获 service/onError，确保复制后立刻按 Esc 关窗仍完成写入。
        let service = service, report = onError, save = !settings.paused
        switch content {
        case .image(let img):
            let label = L("复制图片")
            Self.savePayload({ .image(png: try ClipImage.png(img), width: img.width, height: img.height) },
                             label: label, toast: L("已复制图片"), service: service, save: save, report: report, pin: self)
        case let .text(text, _):
            Self.savePayload({ .text(text) }, label: L("复制文字"), toast: L("已复制文字"), service: service, save: save, report: report, pin: self)
        }
    }

    @objc private func favoriteAction() {
        guard !closed, !savingFavorite, let content, service.isIdle else { return }
        savingFavorite = true
        let sourceID = sourceEntryID
        service.favoritePin(sourceID: sourceID, prepare: {
            switch content {
            case .text(let text, _): return .text(text)
            case .image(let image): return .image(png: try ClipImage.png(image), width: image.width, height: image.height)
            }
        }, onFailure: { [weak self] error in
            self?.savingFavorite = false
            self?.showToast(error.localizedDescription)
        }, completion: { [weak self] id in
            self?.savingFavorite = false
            self?.sourceEntryID = id
            self?.showToast(L("已收藏"))
        })
    }

    @objc private func ocrAction() { recognizeText(asPin: false) }
    @objc private func pinOCRTextAction() { recognizeText(asPin: true) }
    private func recognizeText(asPin: Bool) {
        guard !closed, case let .image(img)? = content else { return }
        let busy = L("正在识别…")
        if ocrToken != nil { showToast(busy, duration: nil); return }
        let token = CancellationToken(), label = L("提取图中文字")
        ocrToken = token; showToast(busy, duration: nil)
        let receive: (Result<String, Error>) -> Void = { [weak self] result in
            guard let self, !closed, ocrToken === token else { return }
            ocrToken = nil
            switch result {
            case .success(let text) where text.isEmpty: showToast(L("图中未识别到文字。"))
            case .success(let text) where asPin: onPinText?(text); showToast(L("已生成文本贴图"))
            case .success(let text):
                Self.savePayload({ .text(text) }, label: label, toast: L("已复制图中文字"), service: service, save: !settings.paused,
                                 report: { [weak self] in if let self, !closed { onError?($0, $1) } }, pin: self)
            case .failure(is CancellationError): break
            case .failure(let error): onError?(label, error); showToast(error.localizedDescription)
            }
        }
        if let id = sourceEntryID, service.entries.contains(where: { $0.id == id }) || service.favoriteIDs.contains(id) {
            service.recognizeImageText(for: id, completion: receive)
        } else {
            service.recognizeStandaloneImage(img, cancellation: token, completion: receive)
        }
    }

    @objc private func savePNGAction() {
        guard !closed, case let .image(img)? = content else { return }
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]; panel.canCreateDirectories = true
        panel.nameFieldStringValue = "ClipNest-Pin-\(Self.filenameDate.string(from: Date())).png"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !closed, let url = panel.url else { return }
        let report = onError
        BackgroundWork.run(on: .global(qos: .userInitiated), { try ClipImage.png(img).write(to: url, options: .atomic) }) { [weak self] result in
            switch result {
            case .success: self?.showToast(L("已保存图片"))
            case .failure(let error): report?(L("保存图片"), error)
            }
        }
    }

    @objc private func resetZoomAction() { setZoom(1) }
    @objc private func opacityPresetAction(_ s: NSMenuItem) { setOpacity(CGFloat(s.tag) / 100) }
    @objc private func toggleClickThroughAction() { setClickThrough(!isClickThrough) }
    @objc private func closeAction() { closePin() }
    @objc private func closeAllAction() { onCloseAll?() }

    private func showToast(_ text: String, duration: TimeInterval? = 1.2) {
        guard !closed, let host = window?.contentView else { return }
        toastWork?.cancel(); toastWork = nil
        let pill = toastBox ?? {
            let p = PassthroughView(); p.roundLayer(radius: 7, background: Self.darkPill(0.86))
            let f = NSTextField.makeLabel(size: 11.5, weight: .medium, color: .white, alignment: .center, lines: 2, wrapping: true)
            f.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            p.embed(f, insets: NSEdgeInsets(v: 4, h: 8)); host.add(p)
            NSLayoutConstraint.activate([p.centerXAnchor.constraint(equalTo: host.centerXAnchor),
                                         p.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -10),
                                         p.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -16)])
            (toastBox, toastLabel) = (p, f); return p
        }()
        if let label = toastLabel { setIfChanged(&label.stringValue, text) }
        setIfChanged(&pill.isHidden, false)
        if let duration { afterMain(duration, work: &toastWork) { [weak self] in if let self, !closed { toastBox?.isHidden = true } } }
    }
}

private final class PinPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func sendEvent(_ e: NSEvent) { if e.type == .keyDown, onKeyDown?(e) == true { return }; super.sendEvent(e) }
}

private final class PinImageCanvasView: NSView {
    private var image: CGImage?
    var isClickThrough = false { didSet { if isClickThrough != oldValue { needsDisplay = true } } }
    var onDoubleClick: (() -> Void)?, onScroll: ((CGFloat, Bool, NSEvent.ModifierFlags) -> Void)?
    override var wantsUpdateLayer: Bool { true }

    init(image: CGImage, opaque: Bool) {
        self.image = image; super.init(frame: .zero); wantsLayer = true
        // 滚轮缩放窗口时由 GPU 直接硬件缩放既有纹理，零 CPU 重采样。
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        if let l = layer { l.contentsGravity = .resizeAspect; l.minificationFilter = .trilinear; l.magnificationFilter = .linear; l.isOpaque = opaque }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        guard let l = layer else { return }
        l.contents = image; l.borderWidth = isClickThrough ? 0 : 1.5
        l.borderColor = cgColor(NSColor.controlAccentColor.withAlphaComponent(0.65))
    }
    func releaseContent() { (onDoubleClick, onScroll, image) = (nil, nil, nil); layer?.contents = nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { onDoubleClick?(); return }; window?.makeKeyAndOrderFront(nil); super.mouseDown(with: e) }
    override func scrollWheel(with e: NSEvent) {
        // 忽略触控板惯性滑行阶段，避免缩放或透明度过冲。
        if e.momentumPhase.isEmpty { onScroll?(e.scrollingDeltaY, e.hasPreciseScrollingDeltas, e.modifierFlags) }
    }
}

private final class PinTextSurfaceView: NSView {
    override var allowsVibrancy: Bool { false }
    func updateBorder() { superview?.layer?.borderColor = cgColor(.separatorColor) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateBorder() }
}

private final class PinDragHeaderView: NSView {
    var onDoubleClick: (() -> Void)?
    override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { onDoubleClick?(); return }; window?.performDrag(with: e) }
}

private final class PinClickThroughOverlayView: PassthroughView {
    private let radius: CGFloat

    init(radius: CGFloat, trailing: CGFloat, top: CGFloat) {
        self.radius = radius; super.init(frame: .zero)
        let badge = NSImageView.symbol("hand.raised.slash.fill", pointSize: 10, weight: .semibold, tint: .systemOrange)
        badge.imageScaling = .scaleNone; badge.roundLayer(radius: 5, background: PinWindowController.darkPill(0.78))
        add(badge); badge.fixSize(width: 20, height: 20)
        NSLayoutConstraint.activate([badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -trailing),
                                     badge.topAnchor.constraint(equalTo: topAnchor, constant: top)])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1); guard !r.isEmpty else { return }
        let p = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        p.lineWidth = 1.5; p.setLineDash([5, 4], count: 2, phase: 0)
        NSColor.systemOrange.withAlphaComponent(0.9).setStroke(); p.stroke()
    }
}
