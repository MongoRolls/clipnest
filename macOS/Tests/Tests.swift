import AppKit
import CryptoKit
import Darwin
import SQLite3

@main
@MainActor
enum Tests {
    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw AppError("验证失败：\(message)") }
    }

    static func rejects(_ message: String, _ action: () throws -> Void) throws {
        do { try action() } catch { return }
        throw AppError("验证失败：\(message)没有拒绝错误输入")
    }

    // 失败时以非零退出码正常结束，避免 @main 抛出未捕获错误触发 SIGTRAP 生成系统崩溃报告。
    private static func failAndExit(_ message: String) -> Never {
        _ = fflush(stdout)
        _ = fputs("\(message)\n", stderr)
        _ = fflush(stderr)
        Darwin.exit(1)
    }

    static func main() {
        _ = setvbuf(stdout, nil, _IOLBF, 0)
        _ = NSApplication.shared
        let root = TestProject.root.appendingPathComponent(".work/macos/tests-\(UUID().uuidString)", isDirectory: true)
        typealias Case = (String, @MainActor (URL) throws -> Void)
        // 仅收录已核对无需窗口、全局快捷键、授权提示或前台输入的用例。
        let headless: [Case] = [
            ("粘贴输入保护", PanelTests.pasteInputPolicy),
            ("错误日志隐私与文件权限", HistoryStoreTests.errorLogPrivacy),
            ("贴图连续复制与繁忙时收录", BackupAndCopyTests.orderedCopies),
            ("备份导入期间连续收录", BackupAndCopyTests.captureDuringImport),
            ("备份排队收录与隐私复查", BackupAndCopyTests.queuedCapturePolicy),
            ("面板定位", WindowAndSettingsTests.placement),
            ("模型与数字快捷键", WindowAndSettingsTests.model),
            ("命令名称与别名", PanelTests.commands),
            ("模糊搜索、来源筛选和正则", SearchFeatureTests.search),
            ("迁移第二版历史数据库", StorageMetadataTests.migration),
            ("迁移第三版历史数据库与加密图片文字", StorageMetadataTests.ocrMigration),
            ("读取冻结的第四版历史数据库", StorageMetadataTests.v4Snapshot),
            ("本地 Vision 文字识别", ImageOCRTests.recognition),
            ("图片文字识别调度", ImageOCRTests.service),
            ("服务观察者与有界退出", ImageOCRTests.serviceLifecycle),
            ("开库重试与收藏标签同步", HistoryServiceTests.retryAndEditTags),
            ("收录时关联来源应用", StorageMetadataTests.capture),
            ("面板背景图片", PanelTests.panelBackground),
            ("偏好与语言资源", WindowAndSettingsTests.settingsAndLanguage),
            ("暂停与忽略应用", CapturePolicyTests.capture),
            ("调整历史容量", CapturePolicyTests.retention),
            ("历史与收藏", HistoryStoreTests.membership),
            ("真实剪贴板", ClipboardTests.clipboard),
            ("编辑后粘贴纯文本", ClipboardTests.editBeforePaste),
            ("收藏名称和跨搜索多选", HistoryServiceTests.mergePanel),
            ("大段富文本", ClipboardTests.largeHTML),
            ("收藏回填与图片", HistoryStoreTests.favoriteCopies),
            ("损坏记录归档", HistoryStoreTests.corruption),
            ("按需读取与字段认证", HistoryStoreTests.fieldAuthentication),
            ("保留旧版数据库", HistoryStoreTests.legacyBackup),
            ("写锁与剪贴板重试", ClipboardTests.lockedCapture),
            ("满额时回填最旧富文本", ClipboardTests.oldestCopy)
        ]
        let interactive: [Case] = [
            ("窗口材质与输入法", WindowAndSettingsTests.windowEvents),
            ("快捷键录制规则", PanelTests.shortcutRules),
            ("直接粘贴与权限引导", PanelTests.directPasteAndAccessibility),
            ("置顶贴图", PinTests.run),
            ("原生历史行与背景绘制", HistoryRowTests.render),
            ("中英文单行底栏", HistoryRowTests.footerLayout),
            ("面板滚动条", HistoryRowTests.scroller),
            ("切换语言后保留开库诊断", PanelTests.localizedLoadFailure),
            ("图片文字面板交互", PanelTests.imageText(in:)),
            ("原生面板交互", PanelTests.run(in:))
        ]
        let cases: [Case]
        switch ProcessInfo.processInfo.environment["CLIPNEST_TEST_MODE"] {
        case nil, "full": cases = headless + interactive
        case "headless":
            if NSApp.activationPolicy() != .prohibited {
                let changed = NSApp.setActivationPolicy(.prohibited)
                guard NSApp.activationPolicy() == .prohibited else {
                    failAndExit("无法禁用测试进程的前台激活（返回 \(changed)，策略 \(NSApp.activationPolicy().rawValue)）")
                }
            }
            cases = headless
        default: failAndExit("CLIPNEST_TEST_MODE 只支持 headless 或 full")
        }
        let selected: [Case]
        if let raw = ProcessInfo.processInfo.environment["CLIPNEST_TEST"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let filters = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            selected = cases.filter { name, _ in filters.contains { name.localizedCaseInsensitiveContains($0) } }
            guard !selected.isEmpty else {
                failAndExit("CLIPNEST_TEST=\(raw) 未匹配到任何用例。可用用例：\(cases.map(\.0).joined(separator: "、"))")
            }
        } else {
            selected = cases
        }
        var failures = [String]()
        for (name, run) in selected {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            let started = ProcessInfo.processInfo.systemUptime
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try autoreleasepool { try run(directory) }
                print("PASS \(name)（\(String(format: "%.2f", ProcessInfo.processInfo.systemUptime - started)) 秒）")
            } catch {
                let failure = "\(name)（\(String(format: "%.2f", ProcessInfo.processInfo.systemUptime - started)) 秒）：\(error.localizedDescription)"
                print("FAIL \(failure)")
                failures.append(failure)
            }
        }
        print("通过 \(selected.count - failures.count)/\(selected.count)，测试目录：\(root.path)")
        if !failures.isEmpty { failAndExit("失败汇总：\n\(failures.joined(separator: "\n"))") }
    }

    static func icon() throws -> Payload {
        let data = try Data(contentsOf: TestProject.icon), (width, height) = try ClipImage.size(data)
        return .image(png: data, width: width, height: height)
    }

    static func richText() throws -> Payload {
        let string = try TestProject.source("Models")
        let document = NSAttributedString(string: string, attributes: [.font: NSFont.boldSystemFont(ofSize: 13)])
        let range = NSRange(location: 0, length: document.length)
        let html = try document.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.html])
        let rtf = try document.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        return .text(string, html: html, rtf: rtf)
    }

    static func board() -> NSPasteboard { NSPasteboard(name: .init("com.clipnest.tests.\(UUID().uuidString)")) }

    static func makeDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "com.clipnest.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw AppError("无法创建测试偏好域。") }
        return (defaults, suite)
    }

    static func makeStore(in directory: URL, limit: Int = Limits.defaultHistory) throws -> (store: HistoryStore, url: URL, key: SymmetricKey) {
        let url = directory.appendingPathComponent("history.db"), key = SymmetricKey(size: .bits256)
        return (try HistoryStore(url: url, key: key, historyLimit: limit), url, key)
    }

    static func keyEvent(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = [], window: NSWindow) throws -> NSEvent {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
        else { throw AppError("无法创建键盘事件。") }
        return event
    }

    static func mouseEvent(_ type: NSEvent.EventType, at location: NSPoint, window: NSWindow,
                           clickCount: Int = 1, pressure: Float = 0) throws -> NSEvent {
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: clickCount, pressure: pressure)
        else { throw AppError("无法创建鼠标事件。") }
        return event
    }

    static func solidImage(width: Int, height: Int,
                           color: CGColor = CGColor(srgbRed: 0.18, green: 0.52, blue: 0.87, alpha: 1)) throws -> CGImage {
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bitmapInfo) else {
            throw AppError("无法创建测试图片。")
        }
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw AppError("无法生成测试 CGImage。") }
        return image
    }

    static func number(_ db: HistoryDatabase, _ sql: String, _ values: [HistoryDatabase.Value] = []) throws -> Int {
        var result: Int?
        try db.rows(sql, values) { result = Int(sqlite3_column_int64($0, 0)) }
        guard let result else { throw AppError("查询未返回预期的数值：\(sql)") }
        return result
    }
}
