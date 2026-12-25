import AppKit
import CryptoKit

@MainActor
enum PinTests {
    static func run(_ directory: URL) throws {
        // 1. 验证贴图复制经 HistoryService 写入隔离剪贴板并同步入库，暂停时跳过入库
        let board = Tests.board()
        defer { board.releaseGlobally() }
        let url = directory.appendingPathComponent("history.db"), key = SymmetricKey(size: .bits256)
        let service = HistoryService(clipboard: ClipboardAccess(board)) { _, _ in }
        defer { service.invalidatePolling() }
        service.start { try HistoryStore(url: url, key: key) }
        try PanelTests.wait(for: "加载贴图测试库") { service.isIdle }

        func copyAndWait(_ payload: Payload, label: String, saveToHistory: Bool, expectedCount: Int? = nil, description: String) throws {
            var done = false
            service.copyAndSavePayload({ payload }, label: label, saveToHistory: saveToHistory, completion: { done = true })
            try PanelTests.wait(for: description) { done && (expectedCount == nil || service.entries.count == expectedCount) }
        }

        try copyAndWait(.text("#2E86DE"), label: L("复制文字"), saveToHistory: true, expectedCount: 1, description: "保存色值文本记录")
        try Tests.expect(board.string(forType: .string) == "#2E86DE" && service.entries.first?.colorPreview != nil,
                         "复制色值写入剪贴板、进入历史并自动生成色块预览")

        let png = try ClipImage.png(try Tests.solidImage(width: 80, height: 60))
        try copyAndWait(.image(png: png, width: 80, height: 60), label: L("复制图片"), saveToHistory: true, expectedCount: 2, description: "保存贴图图片记录")
        try Tests.expect(service.entries.first?.content == .image(width: 80, height: 60), "贴图复制后立即出现在历史顶部")

        // 暂停记录模式下仅写入剪贴板不入库
        try copyAndWait(.text("rgb(12, 34, 56)"), label: L("复制文字"), saveToHistory: false, description: "暂停态复制色值")
        try Tests.expect(board.string(forType: .string) == "rgb(12, 34, 56)" && service.entries.count == 2,
                         "暂停记录时贴图复制仍写入剪贴板但不新增历史")

        // 2. 验证 PinWindowManager 与 PinWindowController（图片贴图、文本色块贴图、缩放/不透明度/点击穿透/关闭）
        let (defaults, suite) = try Tests.makeDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
            L10n.select(.system)
        }
        let manager = PinWindowManager(service: service, settings: AppSettings(defaults: defaults))
        defer { manager.closeAll() }

        let imagePin = manager.pin(image: try Tests.solidImage(width: 200, height: 120),
                                   screenRect: NSRect(x: 200, y: 200, width: 100, height: 60), scale: 2)
        try Tests.expect(manager.count == 1 && imagePin.window?.isVisible == true && imagePin.window?.level == .floating,
                         "图片贴图创建并置顶显示")
        imagePin.setZoom(1.5, showToast: false)
        try Tests.expect(abs(imagePin.currentZoom - 1.5) < 0.01 && abs((imagePin.window?.frame.width ?? 0) - 150) <= 1,
                         "图片贴图按比例缩放窗口尺寸")
        imagePin.setOpacity(0.6, showToast: false)
        try Tests.expect(abs(imagePin.currentOpacity - 0.6) < 0.02, "调节贴图不透明度")
        imagePin.setClickThrough(true)
        try Tests.expect(manager.hasClickThrough && imagePin.window?.ignoresMouseEvents == true, "开启贴图点击穿透")
        manager.disableAllClickThrough()
        try Tests.expect(!manager.hasClickThrough && imagePin.window?.ignoresMouseEvents == false, "统一取消贴图点击穿透")

        // 从当前隔离剪贴板贴出文本（此时剪贴板上是上面刚写入的 rgb(12, 34, 56)，含本实例 origin 标记）
        manager.pinFromClipboard()
        try Tests.expect(manager.count == 2, "readForPin 允许贴出本实例刚写入的剪贴板文本")

        manager.toggleAllVisibility()
        try Tests.expect(manager.allHidden && manager.controllers.allSatisfy { $0.window?.isVisible == false }, "隐藏全部贴图")
        manager.toggleAllVisibility()
        try Tests.expect(!manager.allHidden && manager.controllers.allSatisfy { $0.window?.isVisible == true }, "恢复显示全部贴图")

        imagePin.closePin()
        try Tests.expect(manager.count == 1, "关闭单个贴图更新计数")
        manager.closeAll()
        try Tests.expect(manager.count == 0, "关闭全部贴图清空管理器")

        // 3. 验证复制后立刻关窗仍完成后台 PNG 编码与剪贴板写入
        let copyPin = manager.pin(image: try Tests.solidImage(width: 40, height: 30),
                                  screenRect: NSRect(x: 200, y: 200, width: 40, height: 30), scale: 1)
        copyPin.copyAction()
        copyPin.closePin()
        try PanelTests.wait(for: "复制后立刻关窗仍完成写入剪贴板") { board.data(forType: .png) != nil && service.isIdle }
        try Tests.expect(manager.count == 0, "关窗后不残留贴图控制器")

        // 4. 验证 closeAll() 递增代次拦截在途异步图片贴图（历史原图解密 + 剪贴板图片后台解码）
        guard let imageEntry = service.entries.first(where: { if case .image = $0.content { return true }; return false }) else {
            throw AppError("未找到用于代次拦截校验的图片历史记录。")
        }
        manager.pin(entry: imageEntry)
        manager.closeAll()
        var workerDrained = false
        service.readPayload(for: imageEntry.id) { _ in workerDrained = true }
        try PanelTests.wait(for: "排空历史图片读取队列") { workerDrained }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        try Tests.expect(manager.count == 0, "closeAll() 递增代次后在途历史图片贴图不会迟到弹出")
        manager.pinFromClipboard()
        manager.closeAll()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        try Tests.expect(manager.count == 0, "closeAll() 递增代次后在途剪贴板图片解码不会迟到弹出")

        // 5. 验证文本贴图 relocalize() 同步更新标题与关闭按钮无障碍标签
        L10n.select(.simplifiedChinese, resources: TestProject.resources)
        let localizedPin = manager.pin(text: "localized pin")
        try Tests.expect(localizedPin.textTitleLabel?.stringValue == "置顶文本" &&
                         localizedPin.textCloseButton?.accessibilityLabel() == "关闭贴图",
                         "中文状态下文本贴图显示中文标题与关闭按钮无障碍标签")
        L10n.select(.english, resources: TestProject.resources)
        manager.relocalize()
        try Tests.expect(localizedPin.textTitleLabel?.stringValue == "Pinned Text" &&
                         localizedPin.textCloseButton?.accessibilityLabel() == "Close Pin",
                         "切换英文并 relocalize() 后同步刷新已打开文本贴图标题与关闭无障碍标签")
        manager.closeAll()

        // 6. 验证超大单行无换行文本 defaultTextFrame 有界收敛且尺寸合法，以及多屏边缘最近屏幕定位
        let hugeFrame = manager.defaultTextFrame(for: String(repeating: "A", count: 1_048_576), near: NSPoint(x: 300, y: 300))
        try Tests.expect(hugeFrame.width >= 260 && hugeFrame.width <= 460 && hugeFrame.height >= 112 && hugeFrame.height <= 380,
                         "1 MiB 无换行单行文本初始贴图尺寸合法且受上限约束")

        let dualScreens = [NSRect(x: 0, y: 0, width: 1440, height: 900), NSRect(x: 1440, y: 0, width: 1920, height: 1080)]
        try Tests.expect(PinWindowManager.nearestScreenIndex(for: NSPoint(x: 3360, y: 1080), in: dualScreens) == 1 &&
                         PinWindowManager.nearestScreenIndex(for: NSPoint(x: 2400, y: 1080), in: dualScreens) == 1 &&
                         PinWindowManager.nearestScreenIndex(for: NSPoint(x: 1440, y: 900), in: dualScreens) == 1 &&
                         PinWindowManager.nearestScreenIndex(for: NSPoint(x: 100, y: 100), in: dualScreens) == 0,
                         "副屏上/右侧 1pt 边缘按钳位距离匹配副屏而不错跳主屏")

        let thinSize = PinWindowManager.fittedImageSize(pixelWidth: 2000, pixelHeight: 40, scale: 2, maxSize: NSSize(width: 1000, height: 600))
        try Tests.expect(abs(thinSize.width / thinSize.height - 50) < 1 && thinSize.width <= 1000, "细长截图贴图等比缩放不拉伸变形")
        let tinySize = PinWindowManager.fittedImageSize(pixelWidth: 32, pixelHeight: 32, scale: 2, maxSize: NSSize(width: 1000, height: 600))
        try Tests.expect(tinySize == NSSize(width: 32, height: 32), "小图标贴图等比放大至最小短边 32pt")
    }
}
