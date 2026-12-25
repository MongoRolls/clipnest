import AppKit
import CryptoKit
import Darwin

@MainActor
enum BackupAndCopyTests {
    static func orderedCopies(_ directory: URL) throws {
        let board = Tests.board(), reader = ClipboardAccess(board)
        defer { board.releaseGlobally() }
        var errors = [String]()
        let service = HistoryService(clipboard: reader) { _, error in errors.append(error.localizedDescription) }
        defer { service.invalidatePolling() }

        var finished = false
        service.copyAndSavePayload({ .text("开库前") }, label: "贴图复制", completion: { finished = true })
        try PanelTests.wait(for: "开库前复制完成") { finished }
        try Tests.expect(board.string(forType: .string) == "开库前", "历史未就绪时仍可复制")

        let database = directory.appendingPathComponent("history.db"), key = SymmetricKey(size: .bits256)
        service.setAutoOCREnabled(false)
        service.start { try HistoryStore(url: database, key: key) }
        try PanelTests.wait(for: "贴图复制测试库就绪") { service.isIdle }
        let image = try Tests.solidImage(width: 500, height: 500)
        let producer = ClipboardAccess(board)
        _ = try producer.write(.text("待收录的外部复制"))
        let db = try HistoryDatabase(database)
        try db.exec("BEGIN IMMEDIATE")
        let accepted = service.perform("写入历史", action: { store, _ in try store.save(.text("先提交的历史")) })
        try Tests.expect(accepted && service.busy, "先接收数据库写入")
        var order = [String]()
        service.copyAndSavePayload({ .image(png: try ClipImage.png(image), width: image.width, height: image.height) },
                                   label: "图片贴图", completion: { order.append("图") })
        service.copyAndSavePayload({ .text("最后点击") }, label: "文本贴图", completion: { order.append("文") })
        try db.exec("COMMIT")
        try PanelTests.wait(for: "贴图按点击顺序完成") { order.count == 2 && service.isIdle }
        try Tests.expect(order == ["图", "文"] && board.string(forType: .string) == "最后点击", "后点击的内容最终留在剪贴板")
        try Tests.expect(service.entries.map(\.content) == [.text("最后点击"), .image(width: image.width, height: image.height),
                                                            .text("待收录的外部复制"), .text("先提交的历史")],
                         "繁忙时仍按顺序收录贴图并保存外部内容")
        service.updateCapturePolicy(paused: true, ignoredBundleIDs: [])
        finished = false
        service.copyAndSavePayload({ .text("暂停后") }, label: "贴图复制", completion: { finished = true })
        try PanelTests.wait(for: "暂停时贴图复制完成") { finished }
        try Tests.expect(board.string(forType: .string) == "暂停后" && service.entries.count == 4 && errors.isEmpty,
                         "暂停时仅写入命名剪贴板")
        guard let latest = service.entries.first?.id else { throw AppError("找不到待收藏的记录") }
        var favorite: String?
        service.favoritePin(sourceID: latest, prepare: { throw AppError("已有记录重复准备负载") },
                            onFailure: { errors.append($0.localizedDescription) }, completion: { favorite = $0 })
        try PanelTests.wait(for: "直接收藏已有记录") { favorite != nil || !errors.isEmpty }
        try Tests.expect(favorite == latest && service.favoriteIDs.contains(latest), "收藏应复用原记录")
        service.favoritePin(sourceID: nil, prepare: {
            guard !Thread.isMainThread else { throw AppError("图片编码占用了主线程") }
            return .image(png: try ClipImage.png(image), width: image.width, height: image.height)
        }, onFailure: { errors.append($0.localizedDescription) }, completion: { favorite = $0 })
        try PanelTests.wait(for: "收藏新贴图") { favorite != latest || !errors.isEmpty }
        try Tests.expect(favorite != nil && favorite != latest && service.favoriteIDs.count == 2 && errors.isEmpty, "保存新收藏")
    }

    static func captureDuringImport(_ directory: URL) throws {
        let source = try HistoryStore(url: directory.appendingPathComponent("source/history.db"), key: SymmetricKey(size: .bits256))
        let favorite = try source.save(.text("导入收藏", html: Data(repeating: 65, count: 4 * 1024 * 1024)))
        try source.addFavorite(favorite.id)
        _ = try source.save(Tests.icon())
        let (defaults, suite) = try Tests.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let archive = directory.appendingPathComponent("source.clipnestbackup")
        let settings = try PropertyListEncoder().encode(BackupPreferences(AppSettings(defaults: defaults)))
        try source.exportBackup(to: archive, password: "backup-test", settings: settings, includeHistory: true)
        let bytes = try Data(contentsOf: archive), pipe = directory.appendingPathComponent("import.pipe")
        guard mkfifo(pipe.path, 0o600) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        let board = Tests.board(), reader = ClipboardAccess(board), producer = ClipboardAccess(board)
        defer { board.releaseGlobally() }
        var errors = [String]()
        let live = directory.appendingPathComponent("live/history.db"), key = SymmetricKey(size: .bits256)
        let service = HistoryService(clipboard: reader) { _, error in errors.append(error.localizedDescription) }
        defer { service.invalidatePolling() }
        service.setAutoOCREnabled(false)
        service.start { try HistoryStore(url: live, key: key) }
        try PanelTests.wait(for: "导入测试库就绪") { service.isIdle }

        // 用 FIFO 暂留真实加密备份的最后一个字节，确保两次复制都发生在同一次导入内。
        let streamReady = DispatchSemaphore(value: 0), releaseStream = DispatchSemaphore(value: 0)
        defer { releaseStream.signal() }
        var imported: Result<BackupPreferences?, Error>?
        try Tests.expect(service.transferBackup(.import, at: pipe, password: "backup-test", token: CancellationToken()) { imported = $0 },
                         "开始导入")
        var writer: Result<Void, Error>?
        BackgroundWork.run(on: .global(qos: .utility), {
            let file = try FileHandle(forWritingTo: pipe)
            try file.write(contentsOf: bytes.dropLast())
            streamReady.signal()
            guard releaseStream.wait(timeout: .now() + 15) == .success else { throw AppError("等待导入收录测试超时") }
            try file.write(contentsOf: bytes.suffix(1))
            try file.close()
        }, reply: { writer = $0 })
        try PanelTests.wait(for: "导入已进入最后一帧", timeout: 15) { streamReady.wait(timeout: .now()) == .success || writer != nil }
        if let writer { try writer.get() }

        // 真实写锁延迟第一次入库，第二个版本必须仍能被轮询读取。
        let lock = try HistoryDatabase(live)
        try lock.exec("BEGIN IMMEDIATE")
        let a = try producer.write(.text("导入期间一"))
        try PanelTests.wait(for: "登记第一个剪贴板版本") { reader.hasQueuedCapture(a) }
        let b = try producer.write(.text("导入期间二"))
        try PanelTests.wait(for: "登记第二个剪贴板版本") { reader.hasQueuedCapture(b) }
        try lock.exec("COMMIT")
        try PanelTests.wait(for: "正式库收录两个版本") { service.entries.count == 2 }
        try Tests.expect(imported == nil && service.entries.map(\.content) == [.text("导入期间二"), .text("导入期间一")],
                         "导入未结束时两个已观察版本均已保存")
        releaseStream.signal()
        try PanelTests.wait(for: "导入和备份文件写入完成", timeout: 15) { imported != nil && writer != nil }
        try writer!.get()
        try Tests.expect(try imported!.get() != nil && service.favoriteIDs == [favorite.id] && service.entries.count == 4 && errors.isEmpty,
                         "合并收藏、图片、历史及偏好")
        let reopened = try HistoryStore(url: live, key: key)
        try Tests.expect(try reopened.load().map(\.id) == service.entries.map(\.id), "并发收录与导入重开后顺序一致")
    }

    static func queuedCapturePolicy(_ directory: URL) throws {
        let (store, _, _) = try Tests.makeStore(in: directory)
        let board = Tests.board(), reader = ClipboardAccess(board), writer = ClipboardAccess(board)
        defer { board.releaseGlobally() }
        let seq = try writer.write(.text("排队后排除来源"))
        reader.observeSource("org.example.editor", sequence: seq)
        guard let excluded = try reader.readChange(allowRemote: true), reader.reserveCapture(excluded) else { throw AppError("未能登记待收录版本") }
        _ = try writer.write(.text("另一个版本"))
        reader.updateCapturePolicy(paused: false, ignoredBundleIDs: ["org.example.editor"], frontmostBundleID: "org.example.other")
        try Tests.expect(try !reader.save(excluded, in: store, reserved: true) && store.entries.isEmpty, "入库前重新检查已观察版本的来源")

        let current = try writer.write(.text("等待回填的版本"))
        reader.observeSource("org.example.other", sequence: current)
        guard let change = try reader.readChange(allowRemote: true), reader.reserveCapture(change) else { throw AppError("未能登记回填版本") }
        _ = try writer.write(.text("回填开始前的新版本"))
        let latest = try reader.write(.text("直接复制"), preservingChangesIn: store)
        reader.handledSequence = latest
        try Tests.expect(!reader.hasQueuedCapture(current) && (try !reader.save(change, in: store, reserved: true)), "同步回填消费同一登记")
        try Tests.expect(store.entries.map(\.content) == [.text("回填开始前的新版本"), .text("等待回填的版本")] && reader.handledSequence == latest,
                         "回填按顺序保存全部已观察版本，迟到的保存保留当前版本与顺位")
    }
}
