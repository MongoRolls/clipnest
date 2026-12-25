import AppKit
import CryptoKit

/// 只用仓库样本、临时加密库和独立命名的系统剪贴板。
@main
enum HistoryBenchmark {
    static func main() throws {
        let root = URL(fileURLWithPath: ".work/performance").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sample = try String(contentsOfFile: "macOS/Tests/Fixtures/App.txt", encoding: .utf8)
        try favorites(root, sample: sample)
        try longHistory(root, sample: sample)
        try midHistory(sample: sample)
        try FileManager.default.removeItem(at: root)
    }

    // 每行依次为场景、单次耗时（毫秒）、校验值。准备数据和预热不计时。
    private static func measure(_ label: String, count: Int = 1, _ work: (Int) throws -> Int) rethrows {
        var check = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<count { check += try autoreleasepool { try work(i) } }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 / Double(count)
        print(label, ms, check)
    }

    private static func search(_ entries: [Entry], _ query: String) -> Int {
        guard case let .entries(hits, ranges, snippets) = HistorySearch.evaluate(entries, query: query) else {
            preconditionFailure("搜索未正常返回 \(query)")
        }
        return hits.count + ranges.count + snippets.count
    }

    private static func favorites(_ root: URL, sample: String) throws {
        let url = root.appendingPathComponent("favorites.db"), key = SymmetricKey(size: .bits256)
        let store = try HistoryStore(url: url, key: key, historyLimit: 500)
        let lines = sample.components(separatedBy: "\n").filter { $0.count >= 12 }
        try store.load()
        try store.db.transaction {
            for i in 0..<500 {
                let entry = try store.save(.text("\(i) \(lines[i % lines.count])"))
                try store.addFavorite(entry.id)
                try store.setFavoriteName("\(["AccountHistory", "构建日志", "Swift Code", "项目记录"][i % 4]) \(i)", for: entry.id)
            }
        }
        try measure("load500", count: 8) { _ in
            let reader = try HistoryStore(url: url, key: key, historyLimit: 500)
            return try reader.load().count + reader.favorites.count
        }
        let queries = ["ac", "acc", "account", "ah", "构建", "日志", "swift", "clipnest", "abcxyz"]
        precondition(search(store.entries, "clipnest") > 0)
        for (label, entries, words) in [("history", store.entries, queries), ("names", store.favorites, queries),
                                        ("nameRegex", store.favorites, ["/^AccountHistory/", "/构建日志/", "/abcxyz/"])] {
            for word in words { _ = search(entries, word) }
            measure(label, count: words.count * 20) { search(entries, words[$0 % words.count]) }
        }
        try measure("moveNearby", count: 30) { _ in
            let items = store.favorites
            try store.moveFavorite(items[240].id, relativeTo: items[241].id, insertAfter: true)
            precondition(store.favorites[241].id == items[240].id)
            return store.favorites.count
        }
        try measure("moveFar", count: 12) { _ in
            let items = store.favorites
            try store.moveFavorite(items[0].id, relativeTo: items[499].id, insertAfter: true)
            precondition(store.favorites[499].id == items[0].id)
            return store.favorites.count
        }
        if CommandLine.arguments.contains("--skip-clipboard") { return }
        let board = NSPasteboard(name: .init("com.clipnest.bench.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let reader = ClipboardAccess(board), writer = ClipboardAccess(board)
        try measure("capture", count: 40) { i in
            let value = "capture \(i) \(lines[i])"
            try writer.write(.text(value))
            let saved = try reader.capture(in: store)
            precondition(saved && store.entries.first?.content == .text(value))
            return store.entries.count
        }
    }

    private static func longHistory(_ root: URL, sample: String) throws {
        let url = root.appendingPathComponent("long.db"), key = SymmetricKey(size: .bits256)
        let store = try HistoryStore(url: url, key: key)
        try store.load()
        let body = String(repeating: sample, count: 14)
        for i in 0..<50 { try store.save(.text("\(i)\n\(body)\nTailMarker\(i)")) }
        let reader = try HistoryStore(url: url, key: key)
        try measure("loadLong") { _ in try reader.load().count }
        measure("coldLong") { _ in search(reader.entries, "none_xyz") }
        let words = ["TailMarker", "剪贴板", "none_xyz", "import", "tailmarker24"]
        measure("warmLong", count: words.count * 6) { search(reader.entries, words[$0 % words.count]) }
        let large = (0..<12).map { Entry(id: String($0), date: .distantPast, content: .text(body + body + "\nTailMarker\($0)")) }
        measure("uncached", count: words.count * 2) { search(large, words[$0 % words.count]) }
    }

    /// 500 条上限内大小混合的文本：单条低于 64 KiB 的快照当前不计入 32 MiB 预算。
    /// 检查预算对全部快照生效后，较旧条目退回分块扫描的检索代价。
    private static func midHistory(sample: String) throws {
        let small = sample, big = String(repeating: sample, count: 5)
        let entries = (0..<500).map { i in
            Entry(id: String(i), date: .distantPast,
                  content: .text("\(i)\n\(i.isMultiple(of: 2) ? big : small)\nTailMarker\(i)"))
        }
        let words = ["TailMarker", "剪贴板", "none_xyz", "import", "tailmarker400"]
        for word in words { _ = search(entries, word) }
        measure("manyMid", count: words.count * 4) { search(entries, words[$0 % words.count]) }
    }
}
