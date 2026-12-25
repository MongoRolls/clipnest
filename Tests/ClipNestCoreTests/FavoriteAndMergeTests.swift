import XCTest
@testable import ClipNestCore

final class FavoriteAndMergeTests: XCTestCase {
    func testNameSearchAcrossSnapshots() throws {
        let (store, _, _) = try CoreTestFiles.store()
        let id = try store.save(.text("SELECT data")).id
        try store.addFavorite(id)
        try store.setFavoriteName("AccountHistory 账户记录", for: id)
        let original = store.favorites
        func ids(_ entries: [Entry], _ query: String) -> [String] {
            guard case let .entries(hits, _, _) = HistorySearch.evaluate(entries, query: query) else {
                XCTFail(query)
                return []
            }
            return hits.map(\.id)
        }
        XCTAssertEqual(ids(original, "ah select"), [id])
        try store.setFavoriteName("新名称 Café 👩🏽‍💻", for: id)
        for query in ["account", "ah", "账户 select", "/^accounthistory/i", "/记录$/"] {
            XCTAssertEqual(ids(original, query), [id], query)
            XCTAssertEqual(ids(store.favorites, query), [], query)
        }
        for query in ["新名", "Cafe\u{301}", "/café/i", "/👩🏽‍💻$/", "新名 data"] {
            XCTAssertEqual(ids(store.favorites, query), [id], query)
            XCTAssertEqual(ids(store.entries, query), [], query)
        }
        try store.setFavoriteName("", for: id)
        XCTAssertEqual(ids(store.favorites, "新名"), [])
        XCTAssertEqual(ids(store.favorites, "select"), [id])
    }

    func testMoveFavoriteWithGapsAndTies() throws {
        let (store, url, key) = try CoreTestFiles.store()
        let ids = try (0..<7).map { try store.save(.text("收藏 \($0)")).id }
        for id in ids { try store.addFavorite(id) }
        try store.setFavoriteName("移动项", for: ids[4])
        try store.db.exec("UPDATE records SET favorite_rank=favorite_rank*10")
        try store.load()
        func check(_ order: [Int]) throws {
            let expected = order.map { ids[$0] }
            let reopened = try HistoryStore(url: url, key: key)
            try reopened.load()
            XCTAssertEqual(store.favorites.map(\.id), expected)
            XCTAssertEqual(reopened.favorites.map(\.id), expected)
            XCTAssertEqual(reopened.favorites.first { $0.id == ids[4] }?.favoriteName, "移动项")
            XCTAssertEqual(reopened.entries.map(\.id), ids.reversed())
        }
        try store.moveFavorite(ids[4], relativeTo: ids[1], insertAfter: false)
        try check([0, 4, 1, 2, 3, 5, 6])
        XCTAssertEqual(try store.db.int64("SELECT favorite_rank FROM records WHERE id=?", [.text(ids[6])]), 70)
        try store.moveFavorite(ids[4], relativeTo: ids[5], insertAfter: true)
        try check([0, 1, 2, 3, 5, 4, 6])
        // 旧数据中同一顺位可有多条记录，移动时要保持其余记录的相对顺序。
        try store.db.exec("UPDATE records SET favorite_rank=5")
        try store.load()
        let old = store.favorites.map(\.id)
        try store.moveFavorite(old[0], relativeTo: old[3], insertAfter: true)
        let reopened = try HistoryStore(url: url, key: key)
        try reopened.load()
        XCTAssertEqual(reopened.favorites.map(\.id), [old[1], old[2], old[3], old[0]] + old.dropFirst(4))
    }

    func testLoadIsolatesInvalidOptionalFields() throws {
        let (store, url, key) = try CoreTestFiles.store()
        let ids = try (0..<32).map { try store.save(.text("正文 \($0)")).id }
        for id in ids {
            try store.addFavorite(id)
            try store.setFavoriteName("已命名", for: id)
            try store.setTags(["工作"], for: id)
        }
        try store.db.write("UPDATE records SET tags=x'00' WHERE id=?", [.text(ids[0])])
        try store.db.write("UPDATE records SET favorite_name=zeroblob(40) WHERE id=?", [.text(ids[1])])
        let reader = try HistoryStore(url: url, key: key)
        try reader.load()
        XCTAssertNotNil(reader.loadWarning)
        XCTAssertEqual(reader.entries.map(\.id), ids.reversed())
        XCTAssertEqual(reader.favorites.map(\.id), ids)
        XCTAssertTrue(reader.entries.allSatisfy { $0.favoriteName == nil })
        XCTAssertEqual(reader.favorites[0].tags, [])
        XCTAssertEqual(reader.favorites[0].favoriteName, "已命名")
        XCTAssertEqual(reader.favorites[1].tags, ["工作"])
        XCTAssertNil(reader.favorites[1].favoriteName)
        XCTAssertTrue(try reader.db.exists("SELECT 1 FROM records WHERE tags=x'00'"))
        XCTAssertTrue(try reader.db.exists("SELECT 1 FROM records WHERE favorite_name=zeroblob(40)"))
    }

    func testFavoriteNameLifecycle() throws {
        let (store, url, key) = try CoreTestFiles.store()
        let id = try store.save(.text("SELECT * FROM accounts")).id
        try store.addFavorite(id)
        try store.setFavoriteName("  AccountHistory 📚  ", for: id)
        XCTAssertThrowsError(try store.setFavoriteName(String(repeating: "名", count: 65), for: id))
        XCTAssertThrowsError(try store.setFavoriteName("a\nb", for: id))
        try store.save(.text("SELECT * FROM accounts"))
        let reopened = try HistoryStore(url: url, key: key)
        try reopened.load()
        XCTAssertEqual(reopened.favorites.first?.favoriteName, "AccountHistory 📚")
        XCTAssertNil(reopened.entries.first?.favoriteName)
        XCTAssertTrue(try reopened.db.exists("SELECT 1 FROM records WHERE typeof(favorite_name)='blob' AND instr(favorite_name, 'AccountHistory')=0"))
        for q in ["ah", "history select", "/^AccountHistory/"] {
            guard case let .entries(hits, _, _) = HistorySearch.evaluate(reopened.favorites, query: q) else { return XCTFail(q) }
            XCTAssertEqual(hits.map(\.id), [id], q)
        }
        let undo = try XCTUnwrap(reopened.deleteForUndo(id, fromFavorites: true))
        XCTAssertTrue(try reopened.restore(undo))
        XCTAssertEqual(reopened.favorites.first?.favoriteName, "AccountHistory 📚")
        try reopened.clear()
        try reopened.recordUse(of: XCTUnwrap(reopened.favorites.first))
        XCTAssertNil(reopened.entries.first?.favoriteName)
        try reopened.removeFavorite(id)
        try reopened.addFavorite(id)
        XCTAssertNil(reopened.favorites.first?.favoriteName)
    }

    func testNameBackup() throws {
        let (source, url, _) = try CoreTestFiles.store()
        let file = url.appendingPathExtension("clipnestbackup")
        let id = try source.save(.text("original")).id
        try source.addFavorite(id)
        try source.setFavoriteName("from archive", for: id)
        try source.exportBackup(to: file, password: "test", settings: Data(), includeHistory: true)
        let (target, _, _) = try CoreTestFiles.store()
        func restore() throws { try target.importBackup(from: file, password: "test", decodeSettings: { _ in () }) }
        try restore()
        XCTAssertEqual(target.favorites.first?.favoriteName, "from archive")
        XCTAssertNil(target.entries.first?.favoriteName)
        try target.setFavoriteName("local", for: id)
        try restore()
        XCTAssertEqual(target.favorites.first?.favoriteName, "local")
        try target.setFavoriteName("", for: id)
        try restore()
        XCTAssertEqual(target.favorites.first?.favoriteName, "from archive")
    }

    func testSelectionAndFormats() throws {
        var selection = MergeSelection()
        for id in ["b", "a", "b", "c", "b"] { selection.toggle(id) }
        XCTAssertEqual(selection.ids, ["a", "c", "b"])
        selection.reverse()
        selection.retain(["a", "b"])
        XCTAssertEqual(selection.ids, ["b", "a"])
        let values = [" O'Brien ", "文\n\"🙂"]
        for (format, separator) in [(MergeFormat.newline, "\n"), (.comma, ","), (.space, " "), (.joined, ""), (.custom, " / ")] {
            XCTAssertEqual(try format.combine(values, custom: separator), values.joined(separator: separator))
        }
        XCTAssertEqual(try MergeFormat.sql.combine(values), "(' O''Brien ','文\n\"🙂')")
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(MergeFormat.json.combine(values).utf8)), values)
        let chunk = String(repeating: "x", count: 1024 * 1024)
        XCTAssertThrowsError(try MergeFormat.comma.combine(Array(repeating: chunk, count: 64)))
    }
}
