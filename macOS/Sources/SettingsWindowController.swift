import AppKit
import QuartzCore

enum SettingsPane: String, CaseIterable {
    case general, keyboard, history, clicker, keepAwake, permissions, about

    var title: String { meta.0 }
    var symbol: String { meta.1 }
    var searchKeywords: String { meta.2 }
    private var meta: (String, String, String) {
        switch self {
        case .clicker: (L("连点器"), "cursorarrow.click", "连点器 鼠标 左键 频率 快捷键 auto clicker mouse hotkey")
        case .keepAwake: (L("屏幕常亮"), "sun.max", "屏幕 常亮 任务 防休眠 睡眠 定时 时长 倒计时 keep awake screen display tasks sleep timer duration")
        case .general: (L("通用"), "switch.2", "通用 基本 语言 中文 english 启动 登录 外观 深色 浅色 背景 图片 不透明度 粘贴 纯文本 general language login appearance dark light background opacity paste plain")
        case .keyboard: (L("快捷键"), "keyboard", "快捷键 热键 面板 贴图 固定 确认 回车 数字 正则 搜索 语法 shortcut hotkey pin confirm number regex search syntax")
        case .history: (L("历史"), "clipboard", "历史 保留 条数 暂停 图片 文字 识别 搜索 ocr 排除 忽略 密码 钥匙串 清空 数据库 存储 其他设备 通用剪贴板 history limit pause image text recognize search exclude ignore password keychain clear storage handoff universal clipboard")
        case .permissions: (L("权限"), "checkmark.shield", "权限 系统权限 剪贴板 辅助功能 登录项 隐私 permissions clipboard accessibility login privacy")
        case .about: (L("关于"), "info.circle", "关于 版本 诊断 错误 日志 目录 about version diagnostics error log folder")
        }
    }
    static var sidebarSections: [(title: String, panes: [SettingsPane])] {
        [(L("通用"), [.general, .permissions]), (L("功能"), [.history, .keyboard, .clicker, .keepAwake]), (L("其他"), [.about])]
    }
}

struct SettingsActions {
    let suspendShortcut, resumeShortcut: () throws -> Void
    let canClearHistory: () -> Bool
    let clearHistory: (NSWindow?) -> Void
    let ocrProgress: () -> (indexed: Int, total: Int)
    let keepAwake: KeepAwakeController
    let report: (String, Error) -> Void
    var backup: ((NSWindow, Bool) -> Void)?
}

private final class HistoryNavigationPill: SettingsLayerView {
    private var buttons: [NSButton] = []
    private let divider = CALayer()
    var onStep: ((Int) -> Void)?

    override func configure() {
        layer?.addSublayer(divider)
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        buttons = [("chevron.left", L("返回"), -1), ("chevron.right", L("前进"), 1)].map { sym, label, delta in
            let b = NSButton(image: .symbol(sym) ?? NSImage(), target: self, action: #selector(step(_:)))
            (b.isBordered, b.symbolConfiguration, b.tag) = (false, cfg, delta)
            b.setAccessibilityLabel(label); b.fixSize(height: 28); return b
        }
        let row = NSStackView.make(.horizontal, views: buttons); row.distribution = .fillEqually
        embed(row); fixSize(width: 60, height: 28); updateTints()
    }
    @objc private func step(_ sender: NSButton) { onStep?(sender.tag) }
    func setEnabled(back: Bool, forward: Bool) {
        let a = setIfChanged(&buttons[0].isEnabled, back), b = setIfChanged(&buttons[1].isEnabled, forward)
        if a || b { updateTints() }
    }
    private func updateTints() { for b in buttons { b.contentTintColor = b.isEnabled ? .labelColor : .tertiaryLabelColor } }
    override func layout() {
        super.layout()
        CATransaction.withoutActions { divider.frame = CGRect(x: floor(bounds.midX), y: 6, width: pixelWidth, height: max(0, bounds.height - 12)) }
    }
    override func updateLayer() {
        applyCardLayer(radius: 14, fill: tintAlpha(0.06, 0.03), stroke: (0.11, 0.08))
        CATransaction.withoutActions { divider.backgroundColor = tintAlpha(0.11, 0.08).cgColor }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateTints() }
}

/// 详情区底布视图：作为窗口默认第一响应者，避免打开设置时侧栏搜索框自带蓝色焦点框。
private final class SettingsDetailCanvasView: SettingsLayerView {
    override var acceptsFirstResponder: Bool { true }
    override var focusRingType: NSFocusRingType { get { .none } set {} }
    override func configure() { translatesAutoresizingMaskIntoConstraints = true }
    // 浅色模式用柔和的窗口底色托起亮色卡片，避免白底叠灰卡造成视觉层次倒置。
    override func updateLayer() { layer?.backgroundColor = cgColor(.windowBackgroundColor) }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let panes: SettingsPanes, sidebar: SettingsSidebarController
    private let navPill = HistoryNavigationPill(), titleLabel = NSTextField.makeLabel(size: 15, weight: .semibold), pageHost = NSView()
    private var currentPage: SettingsPage?, timer: Timer?, history: [SettingsPane], index = 0
    private(set) var selectedPane: SettingsPane
    var onClose: (() -> Void)?
    var currentPageView: NSView? { currentPage?.view }
    private var isActive: Bool { window?.isVisible == true && window?.isMiniaturized == false }

    init(settings: AppSettings, background: PanelBackgroundStore, directory: URL,
         actions: SettingsActions, selectedPane: SettingsPane = .general) {
        panes = SettingsPanes(settings: settings, background: background, directory: directory, actions: actions)
        (self.selectedPane, history, sidebar) = (selectedPane, [selectedPane], SettingsSidebarController(selected: selectedPane))

        let root = SettingsDetailCanvasView(frame: NSRect(x: 0, y: 0, width: 516, height: 560))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 730, height: 560),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init(window: w)
        (w.minSize, w.isReleasedWhenClosed, w.title) = (NSSize(width: 620, height: 440), false, L("ClipNest 设置"))
        (w.titlebarAppearsTransparent, w.titleVisibility, w.delegate) = (true, .hidden, self)

        let header = DragAreaView(); header.fixSize(height: 52); titleLabel.setPriority(compress: .defaultLow)
        header.embed(NSStackView.make(.horizontal, spacing: 14, insets: .init(h: 20), views: [navPill, titleLabel]))
        pageHost.setPriority(.vertical, hug: .defaultLow, compress: .defaultLow)
        NSStackView.fillColumn(in: root, [header, SettingsHairlineView(), pageHost])

        let detailVC = NSViewController(); detailVC.view = root
        let side = NSSplitViewItem(sidebarWithViewController: sidebar)
        (side.canCollapse, side.minimumThickness, side.maximumThickness, side.holdingPriority) = (false, 200, 240, .defaultHigh)
        let detail = NSSplitViewItem(viewController: detailVC); detail.minimumThickness = 420
        let split = NSSplitViewController(); split.splitViewItems = [side, detail]
        w.contentViewController = split

        sidebar.onSelect = { [weak self] pane, rec in self?.selectPane(pane, recordHistory: rec) }
        navPill.onStep = { [weak self] in self?.stepHistory($0) }
        actions.keepAwake.onChange = { [weak self] in
            guard let self, self.selectedPane == .keepAwake else { return }
            self.panes.refreshValues(.keepAwake)
            self.updateTimer()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(appDidActivate),
                                               name: NSApplication.didBecomeActiveNotification, object: NSApp)
        selectPane(selectedPane, recordHistory: false)
        w.initialFirstResponder = root; w.center()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self); timer?.invalidate() }

    override func showWindow(_ sender: Any?) {
        let wasVisible = window?.isVisible == true
        super.showWindow(sender)
        if !wasVisible { window?.makeFirstResponder(window?.initialFirstResponder) }
    }

    func selectPane(_ pane: SettingsPane, recordHistory: Bool = true) {
        if pane == selectedPane && currentPage != nil { sidebar.ensureVisible(pane); return }
        if recordHistory && pane != selectedPane { history = history.prefix(index + 1) + [pane]; index = history.count - 1 }
        selectedPane = pane; sidebar.ensureVisible(pane); sidebar.setSelected(pane)
        let page = panes.page(for: pane); titleLabel.stringValue = pane.title
        if currentPage !== page {
            currentPage?.view.removeFromSuperview(); pageHost.embed(page.view); currentPage = page; page.scrollToTop()
        }
        navPill.setEnabled(back: index > 0, forward: index + 1 < history.count)
        refresh()
    }

    func refresh() {
        panes.refresh(selectedPane); updateAttentionDot()
        updateTimer()
    }

    private func updateTimer() {
        let awake = panes.actions.keepAwake
        let countdown = selectedPane == .keepAwake && awake.errorCode == nil && awake.session.deadline != nil
        guard isActive, selectedPane == .permissions || countdown else { stopTimer(); return }
        guard timer == nil else { return }
        let next = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                self.panes.refreshValues(self.selectedPane)
                if self.selectedPane == .permissions { self.updateAttentionDot() }
            }
        }
        next.tolerance = 0.25; timer = next
    }

    func refreshHistoryState() { if window?.isVisible == true && selectedPane == .history { panes.refreshHistoryState() } }
    private func updateAttentionDot() {
        let clip = SystemAccess.clipboardStatus()
        sidebar.setAttentionDot(for: .permissions, visible: clip == .denied || clip == .ask
            || (panes.settings.directPaste && !SystemAccess.accessibilityGranted) || SystemAccess.loginStatus == .requiresApproval)
    }

    func windowDidBecomeKey(_ notification: Notification) { refresh() }
    @objc private func appDidActivate() { if window?.isVisible == true { refresh() } }
    func windowDidMiniaturize(_ notification: Notification) { stopTimer() }
    func windowDidDeminiaturize(_ notification: Notification) { refresh() }
    func windowWillClose(_ notification: Notification) {
        stopTimer()
        // 释放控制器前先结束快捷键录制，避免关窗后弱引用失效漏报热键恢复错误。
        panes.cancelRecording(); onClose?()
    }

    private func stepHistory(_ delta: Int) {
        let next = index + delta; guard history.indices.contains(next) else { return }
        index = next; selectPane(history[next], recordHistory: false)
    }
    private func stopTimer() { timer?.invalidate(); timer = nil }
}
