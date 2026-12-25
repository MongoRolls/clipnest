import AppKit
import CryptoKit

@MainActor
enum CapturePolicyTests {
    static func capture(_ directory: URL) throws {
        let board = Tests.board()
        defer { board.releaseGlobally() }
        let (store, _, _) = try Tests.makeStore(in: directory)
        let reader = ClipboardAccess(board), writer = ClipboardAccess(board)
        let source = try TestProject.source("App"), allowed = try TestProject.source("HistorySearch")

        reader.updateCapturePolicy(paused: true, ignoredBundleIDs: [])
        try writer.write(.text(source))
        try Tests.expect(try !reader.capture(in: store) && reader.handledSequence == board.changeCount, "暂停时跳过并记住剪贴板版本")
        try writer.write(.text(allowed))
        reader.updateCapturePolicy(paused: false, ignoredBundleIDs: [])
        try Tests.expect(try !reader.capture(in: store) && store.entries.isEmpty, "恢复时不补录最后一次轮询之后的内容")
        try writer.write(.text(allowed))
        try Tests.expect(try reader.capture(in: store) && store.entries.count == 1, "恢复后相同文本的新复制可以收录")

        guard let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder"),
              let ignored = Bundle(url: finder)?.bundleIdentifier else { throw AppError("未找到访达的应用标识。") }
        reader.updateCapturePolicy(paused: false, ignoredBundleIDs: [ignored])
        try writer.write(.text(source))
        reader.observeSource(ignored, sequence: board.changeCount)
        try reader.write(.text(allowed), preservingChangesIn: store)
        try Tests.expect(try writer.read() == .text(allowed) && store.entries.count == 1, "回填前跳过已观察到的被忽略应用版本")
        reader.updateCapturePolicy(paused: true, ignoredBundleIDs: [])
        try writer.write(.text(source))
        try reader.write(.text(allowed), preservingChangesIn: store)
        try Tests.expect(try store.load().map(\.content) == [.text(allowed)], "暂停时回填也不收录外部内容")
        reader.updateCapturePolicy(paused: false, ignoredBundleIDs: [])
        let localEntry = try store.save(.text(source), sourceApp: ignored)
        try store.addFavorite(localEntry.id)
        let item = NSPasteboardItem()
        try Tests.expect(item.setString(source, forType: .string) &&
                         item.setData(Data(), forType: .init("com.apple.is-remote-clipboard")), "准备命名剪贴板的远程来源标记")
        board.clearContents()
        try Tests.expect(board.writeObjects([item]), "写入带远程标记的独立剪贴板")
        let remoteSeq = board.changeCount
        try Tests.rejects("回填等待后台收录远程内容") { _ = try reader.write(.text(allowed), preservingChangesIn: store) }
        try Tests.expect(board.changeCount == remoteSeq, "等待远程读取时保留原剪贴板")
        guard let pending = try reader.readChange(allowRemote: true) else { throw AppError("远程剪贴板版本意外改变。") }
        try Tests.expect(try reader.save(pending, in: store) && store.entries.first?.sourceAppBundleID == nil &&
                         store.favorites.first?.sourceAppBundleID == nil, "远程重复记录清除历史与收藏的本机来源")
        let another = NSPasteboardItem()
        try Tests.expect(another.setString("ignored-remote", forType: .string) &&
                         another.setData(Data(), forType: .init("com.apple.is-remote-clipboard")), "准备待忽略的远程记录")
        board.clearContents()
        try Tests.expect(board.writeObjects([another]), "写入待忽略的远程记录")
        guard let inFlight = try reader.readChange(allowRemote: true) else { throw AppError("读取远程内容失败。") }
        reader.updateCapturePolicy(paused: false, ignoredBundleIDs: [], ignoreRemote: true)
        try Tests.expect(try !reader.save(inFlight, in: store), "入库前开启忽略远程开关也应生效")
        reader.updateCapturePolicy(paused: false, ignoredBundleIDs: [])
        let returned = NSPasteboardItem()
        try Tests.expect(returned.setString(reader.origin, forType: .init("com.clipnest.origin")) &&
                         returned.setData(Data(), forType: .init("com.apple.is-remote-clipboard")) &&
                         returned.setString("returned", forType: .string), "准备同时带远程与本机来源标记的内容")
        board.clearContents()
        try Tests.expect(board.writeObjects([returned]), "写入双标记内容")
        try Tests.rejects("同步回填先识别远程类型，延后读取来源标记") { _ = try reader.readChange(allowRemote: false) }
        guard let echo = try reader.readChange(allowRemote: true) else { throw AppError("读取双标记内容失败。") }
        try Tests.expect(echo.remote && echo.payload == nil, "后台识别本机来源后跳过重复内容")
    }

    static func retention(_ directory: URL) throws {
        let (store, url, key) = try Tests.makeStore(in: directory, limit: 100)
        let lines = Set(try TestProject.source("App").split(separator: "\n").map(String.init)).sorted().prefix(101)
        let ids = try lines.enumerated().map { index, line in
            let entry = try store.save(.text(line))
            if index == 0 { try store.addFavorite(entry.id) }
            return entry.id
        }
        try Tests.expect(ids.count == 101 && store.entries.map(\.id) == Array(ids.suffix(100).reversed()), "写入时使用配置的 100 条上限")
        try store.setHistoryLimit(50)
        let remaining = Array(ids.suffix(50).reversed())
        try Tests.expect(store.entries.map(\.id) == remaining && store.favorites.map(\.id) == Array(ids.prefix(1)), "立即裁剪历史，保留收藏")
        let reopened = try HistoryStore(url: url, key: key, historyLimit: 500)
        try Tests.expect(try reopened.load().map(\.id) == remaining && reopened.favorites.map(\.id) == Array(ids.prefix(1)), "重开或调大上限后，已裁剪的历史保持删除")
    }
}
