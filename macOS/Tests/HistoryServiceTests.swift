import AppKit
import CryptoKit

@MainActor
enum HistoryServiceTests {
    static func mergePanel(_ directory: URL) throws {
        let (store, url, key) = try Tests.makeStore(in: directory)
        let a = try store.save(.text("alpha")), b = try store.save(.text("beta"))
        try store.addFavorite(a.id)
        try store.setFavoriteName("收藏名称", for: a.id)
        let board = Tests.board()
        defer { board.releaseGlobally() }
        let (defaults, suite) = try Tests.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = HistoryService(clipboard: ClipboardAccess(board), recoveryURL: url) { _, err in print(err) }
        defer { service.invalidatePolling() }
        service.start { try HistoryStore(url: url, key: key) }
        try PanelTests.wait(for: "读取收藏") { service.isIdle }
        let panel = HistoryPanelController(service: service, settings: AppSettings(defaults: defaults))
        defer { panel.tearDown() }
        panel.refresh()
        panel.toggleMerge(row: 1)
        panel.search.stringValue = "beta"
        panel.refresh(resetSelection: true)
        try PanelTests.wait(for: "筛选历史") { panel.isInteractive }
        panel.toggleMerge(row: 0)
        panel.performKey(.step(1))
        panel.performKey(.numbered(0))
        try Tests.expect(panel.mergeSelection.ids == [a.id, b.id] && panel.view.mergeBar.count.stringValue == L("已选 %ld · 隐藏 %ld", 2, 1),
                         "搜索和数字键不改变点选顺序")
        try Tests.expect(!panel.window.isVisible && board.string(forType: .string) == nil, "多选不显示窗口或写入剪贴板")
        panel.performKey(.shortcut(.close))
        try Tests.expect(!panel.table.mergeMode && !panel.view.footer.isHidden, "退出多选恢复底栏")
        panel.performKey(.shortcut(.lists))
        try Tests.expect(panel.content.entries.first?.favoriteName == "收藏名称" && panel.content.rowHeight(at: 0) > HistoryLayout.textRowHeight,
                         "已命名收藏使用双行布局")
        let cell = panel.tableView(panel.table, viewFor: nil, row: 0)
        try Tests.expect(cell is NamedFavoriteCell, "收藏名称单独展示")
    }

    static func retryAndEditTags(_ directory: URL) throws {
        let (store, url, key) = try Tests.makeStore(in: directory)
        let entry = try store.save(.text("重试后编辑标签"))
        try store.addFavorite(entry.id)
        let board = Tests.board()
        defer { board.releaseGlobally() }
        var errors = [Error]()
        let service = HistoryService(clipboard: ClipboardAccess(board), recoveryURL: url) { _, error in errors.append(error) }
        defer { service.invalidatePolling() }

        let wrongKey = SymmetricKey(size: .bits256)
        service.start(initialOpen: { try HistoryStore(url: url, key: wrongKey) }) { try HistoryStore(url: url, key: key) }
        try PanelTests.wait(for: "首次开库校验失败") { service.loadFailure != nil }
        try Tests.expect(!service.ready && !service.busy && service.canArchiveAfterFailure && errors.count == 1,
                         "失败后允许重试并保留诊断")
        service.retryLoad()
        try Tests.expect(service.busy && service.loadFailure == nil && !service.canArchiveAfterFailure, "重试期间清除旧错误并禁止归档")
        service.retryLoad()
        try PanelTests.wait(for: "使用正确密钥重新开库") { service.isIdle || service.loadFailure != nil }
        try Tests.expect(service.isIdle && service.favoriteIDs == [entry.id] && errors.count == 1, "重试读取原收藏")

        var saved: [String]?
        service.setTags([" 工作 ", "", "Swift", "swift"], for: entry.id) { saved = $0 }
        try PanelTests.wait(for: "保存收藏标签") { saved != nil || errors.count > 1 }
        let expected = ["工作", "Swift"]
        try Tests.expect(saved == expected && service.entries.first?.tags == expected && service.favorites.first?.tags == expected,
                         "回调与历史、收藏快照使用相同的规范化标签")
        let reopened = try HistoryStore(url: url, key: key)
        try Tests.expect(try reopened.tags(for: entry.id) == expected && reopened.payload(for: entry.id) == .text("重试后编辑标签"),
                         "重开后标签与原文均可读取")
    }
}
