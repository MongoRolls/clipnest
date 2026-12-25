import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import ClipNestCore

final class StorageTests: XCTestCase {
    func testUnchangedTagsKeepFavoriteVersion() throws {
        let (store, _, _) = try CoreTestFiles.store()
        let entry = try store.save(.text("重复保存标签"))
        try store.addFavorite(entry.id)
        let before = store.favoritesVersion
        XCTAssertEqual(try store.setTags([" Swift ", "swift"], for: entry.id), ["Swift"])
        XCTAssertNotEqual(store.favoritesVersion, before)
        let version = store.favoritesVersion
        XCTAssertEqual(try store.setTags(["Swift", ""], for: entry.id), ["Swift"])
        XCTAssertEqual(store.favoritesVersion, version)
        XCTAssertEqual(try store.setTags([], for: entry.id), [])
        XCTAssertNotEqual(store.favoritesVersion, version)
        XCTAssertEqual(try store.tags(for: entry.id), [])
    }

    func testTagsKeepOldRowsReadableAndSearchable() throws {
        let (store, url, key) = try CoreTestFiles.store()
        let entry = try store.save(.text("#1E1E1E"))
        try store.addFavorite(entry.id)
        try store.setTags([" Design ", "design", "原型", "Project Alpha"], for: entry.id)
        let reopened = try HistoryStore(url: url, key: key)
        let entries = try reopened.load()
        XCTAssertEqual(reopened.favorites.first?.tags, ["Design", "原型", "Project Alpha"])
        for query in ["tag:des 标签:原型", "tag:\"project alpha\"", "#1E1E1E"] {
            guard case .entries(let matches, _, _) = HistorySearch.evaluate(entries, query: query) else { return XCTFail(query) }
            XCTAssertEqual(matches.map(\.id), [entry.id])
        }

        let db = try HistoryDatabase(url)
        try db.write("UPDATE records SET tags=x'FF' WHERE id=?", [.text(entry.id)])
        XCTAssertEqual(try reopened.load().map(\.id), [entry.id])
        XCTAssertNotNil(reopened.loadWarning)
        XCTAssertThrowsError(try reopened.setTags(["覆盖"], for: entry.id))
        XCTAssertEqual(try db.int64("SELECT count(*) FROM records WHERE tags=x'FF'"), 1)
        XCTAssertEqual(try reopened.payload(for: entry.id), .text("#1E1E1E"))
    }

    func testPrivateFilePermissionsAndDatabaseFamilySize() throws {
        let url = try CoreTestFiles.database(), paths = AppPaths(directory: url.deletingLastPathComponent())
        try paths.preparePrivateDirectory()
        try AppPaths.writePrivateFile(Data([1]), to: paths.panelBackground)
        try Data([1, 2, 3]).write(to: url)
        try Data([4, 5]).write(to: URL(fileURLWithPath: url.path + "-wal"))
        XCTAssertEqual(try paths.historyDatabaseSize(), 5)
        let fs = FileManager.default
        XCTAssertEqual(try fs.attributesOfItem(atPath: paths.directory.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try fs.attributesOfItem(atPath: paths.panelBackground.path)[.posixPermissions] as? Int, 0o600)
    }
    func testEncryptedRoundTripAndSearch() throws {
        let (store, url, key) = try CoreTestFiles.store()
        let original = try CoreTestFiles.source("HistoryStore")
        let payload = Payload.text(original)
        let entry = try store.save(payload)
        try store.addFavorite(entry.id)
        let reopened = try HistoryStore(url: url, key: key)
        let entries = try reopened.load()
        XCTAssertEqual(entries.map(\.id), [entry.id])
        XCTAssertEqual(reopened.favorites.map(\.id), [entry.id])
        XCTAssertEqual(try reopened.payload(for: entry.id), payload)
        XCTAssertNil(try Data(contentsOf: url).range(of: Data(original.utf8)))
        guard case .entries(let found, _, _) = HistorySearch.evaluate(entries, query: "HistoryStore") else {
            return XCTFail("冻结源码应匹配历史查询")
        }
        XCTAssertEqual(found.map(\.id), [entry.id])
    }

    func testNestedTransactions() throws {
        let db = try HistoryDatabase(CoreTestFiles.database())
        try db.exec("CREATE TABLE values_for_test(number INTEGER)")
        try db.transaction {
            try db.exec("INSERT INTO values_for_test VALUES(1)")
            XCTAssertThrowsError(try db.transaction {
                try db.exec("INSERT INTO values_for_test VALUES(2)")
                try db.exec("SELECT missing_column FROM values_for_test")
            })
            try db.transaction { try db.exec("INSERT INTO values_for_test VALUES(3)") }
        }
        XCTAssertThrowsError(try db.transaction {
            try db.transaction { try db.exec("INSERT INTO values_for_test VALUES(4)") }
            try db.exec("SELECT missing_column FROM values_for_test")
        })
        var numbers = [Int32]()
        try db.rows("SELECT number FROM values_for_test ORDER BY number") { numbers.append(sqlite3_column_int($0, 0)) }
        XCTAssertEqual(numbers, [1, 3])
    }

    func testCompatibleExtraColumn() throws {
        let (store, url, key) = try CoreTestFiles.store()
        let entry = try store.save(.text(CoreTestFiles.source("App")))
        let db = try HistoryDatabase(url)
        try db.exec("ALTER TABLE records ADD COLUMN optional_metadata BLOB")
        try db.exec("CREATE TABLE damaged_records AS SELECT * FROM records WHERE 0")
        XCTAssertEqual(try HistoryStore(url: url, key: key).load().map(\.id), [entry.id])
        XCTAssertEqual(try db.userVersion(), SchemaVersion.current)
    }

    func testUndoNewestAfterCaptureKeepsNewerRecordThroughEviction() throws {
        let (store, url, key) = try CoreTestFiles.store()
        try store.load()
        let old = try store.save(.text("删除后撤销"))
        let deletion = try XCTUnwrap(try store.deleteForUndo(old.id, fromFavorites: false))
        let newer = try store.save(.text("期间收录"))
        XCTAssertTrue(try store.restore(deletion))
        XCTAssertEqual(store.entries.map(\.id), [newer.id, old.id])
        for i in 1..<store.historyLimit { try store.save(.text("后续记录 \(i)")) }
        XCTAssertEqual(store.entries.last?.id, newer.id)
        XCTAssertThrowsError(try store.payload(for: old.id))
        XCTAssertEqual(try store.payload(for: newer.id), .text("期间收录"))
        XCTAssertEqual(try HistoryStore(url: url, key: key).load().map(\.id), store.entries.map(\.id))
    }

    func testExistingTiedHistoryRanksUseRowIDAcrossUndoAndTrim() throws {
        let (store, url, key) = try CoreTestFiles.store()
        for i in 0...store.historyLimit { try store.save(.text("并列记录 \(i)")) }
        let db = try HistoryDatabase(url)
        try db.exec("UPDATE records SET history_rank=1 WHERE history_rank IS NOT NULL")
        let all = try store.load().map(\.id)
        XCTAssertEqual(all.first, HistoryStore.fingerprint(.text("并列记录 \(store.historyLimit)")))
        let deleted = try XCTUnwrap(try store.deleteForUndo(all[2], fromFavorites: false))
        XCTAssertTrue(try store.restore(deleted))
        XCTAssertEqual(store.entries.map(\.id), all)
        _ = try store.save(.text("新的首项"))
        XCTAssertThrowsError(try store.payload(for: all.last!))
        XCTAssertEqual(try HistoryStore(url: url, key: key).load().map(\.id), store.entries.map(\.id))
    }

    func testRichTextAndUndoRestore() throws {
        let (store, url, key) = try CoreTestFiles.store()
        let plain = try store.save(.text("plain text"))
        let html = Data("<b>rich</b>".utf8)
        let rich = try store.save(.text("rich text", html: html))
        let third = try store.save(.text("third text"))
        for entry in [plain, rich, third] { try store.addFavorite(entry.id) }

        let reopened = try HistoryStore(url: url, key: key)
        _ = try reopened.load()

        // 撤销删除历史记录并保留原位置与富文本负载
        let deletedHistory = try XCTUnwrap(try reopened.deleteForUndo(rich.id, fromFavorites: false))
        XCTAssertEqual(reopened.entries.map(\.id), [third.id, plain.id])
        XCTAssertTrue(try reopened.restore(deletedHistory))
        XCTAssertEqual(reopened.entries.map(\.id), [third.id, rich.id, plain.id])
        XCTAssertEqual(try reopened.payload(for: rich.id), .text("rich text", html: html))

        // 撤销取消收藏并保留原有收藏顺序
        let deletedFavorite = try XCTUnwrap(try reopened.deleteForUndo(rich.id, fromFavorites: true))
        XCTAssertEqual(reopened.favorites.map(\.id), [plain.id, third.id])
        XCTAssertTrue(try reopened.restore(deletedFavorite))
        XCTAssertEqual(reopened.favorites.map(\.id), [plain.id, rich.id, third.id])

        // 仅在历史中的记录放弃撤销后物理清除
        try reopened.removeFavorite(rich.id)
        let finalDelete = try XCTUnwrap(try reopened.deleteForUndo(rich.id, fromFavorites: false))
        try reopened.discardDeleted(finalDelete)
        var count: Int64 = -1
        try HistoryDatabase(url).rows("SELECT COUNT(*) FROM records WHERE id=?", [.text(rich.id)]) {
            count = sqlite3_column_int64($0, 0)
        }
        XCTAssertEqual(count, 0)
    }

    func testReadOnlyColdLoadFavoriteTrackingAndRestoreReclaim() throws {
        let (store, url, key) = try CoreTestFiles.store()
        XCTAssertTrue(store.favoriteIDs.isEmpty)
        var version = store.favoritesVersion
        func assertFavorites(_ expected: Set<String>, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(store.favoriteIDs, expected, file: file, line: line)
            XCTAssertGreaterThan(store.favoritesVersion, version, file: file, line: line)
            version = store.favoritesVersion
        }

        let saved = try (0..<Limits.defaultHistory).map { try store.save(.text("entry-item-\($0)")) }
        let newest = saved[Limits.defaultHistory - 1]
        let secondNewest = saved[Limits.defaultHistory - 2]

        try store.addFavorite(newest.id)
        assertFavorites([newest.id])

        try store.addFavorite(secondNewest.id)
        assertFavorites([newest.id, secondNewest.id])

        try store.moveFavorite(secondNewest.id, relativeTo: newest.id, insertAfter: false)
        XCTAssertEqual(store.favorites.map(\.id), [secondNewest.id, newest.id])
        assertFavorites([newest.id, secondNewest.id])

        try store.removeFavorite(secondNewest.id)
        assertFavorites([newest.id])

        let deletedFav = try XCTUnwrap(try store.deleteForUndo(newest.id, fromFavorites: true))
        assertFavorites([])

        XCTAssertTrue(try store.restore(deletedFav))
        assertFavorites([newest.id])

        _ = try store.save(.text("entry-item-\(Limits.defaultHistory - 1)"), sourceApp: "com.apple.Safari")
        XCTAssertEqual(store.favorites.first?.sourceAppBundleID, "com.apple.Safari")
        XCTAssertGreaterThan(store.favoritesVersion, version)

        // 删除后新增占满上限再恢复，触发 restore 内部 trimHistory 淘汰与事务后空闲页回收。
        let deletedHistory = try XCTUnwrap(try store.deleteForUndo(secondNewest.id, fromFavorites: false))
        _ = try store.save(.text("entry-item-overflow"))
        XCTAssertTrue(try store.restore(deletedHistory))
        XCTAssertEqual(store.entries.count, Limits.defaultHistory)

        let reopened = try HistoryStore(url: url, key: key)
        XCTAssertEqual(try reopened.load().count, Limits.defaultHistory)
        XCTAssertNil(reopened.loadWarning)
        XCTAssertEqual(reopened.favoriteIDs, [newest.id])
        XCTAssertEqual(reopened.favorites.map(\.id), [newest.id])
    }

    func testRecordCipherStringSealEmptyAndShortStrings() throws {
        let db = try HistoryDatabase(CoreTestFiles.database())
        let cipher = RecordCipher(key: SymmetricKey(size: .bits256))
        let header = RecordHeader(id: HistoryStore.fingerprint(.text("cipher-sample")), content: .image(width: 10, height: 10))
        let shortText = "abc"
        let longText = "0123456789abcdef-clipnest-long-utf8-文本"

        try db.exec("CREATE TABLE cipher_test(empty_col BLOB, short_col BLOB, long_col BLOB, nil_col BLOB)")
        try db.write("INSERT INTO cipher_test VALUES(?,?,?,?)", [
            try cipher.seal("", header, "ocr_text"),
            try cipher.seal(shortText, header, "source_app"),
            try cipher.seal(longText, header, "text"),
            try cipher.seal(nil as String?, header, "tags")
        ])
        var emptyLength: Int64 = -1
        try db.rows("SELECT length(empty_col), empty_col, short_col, long_col, nil_col FROM cipher_test") { row in
            emptyLength = sqlite3_column_int64(row, 0)
            XCTAssertEqual(try cipher.open(row, at: 1, header: header, column: "ocr_text"), Data())
            XCTAssertEqual(try cipher.open(row, at: 2, header: header, column: "source_app"), Data(shortText.utf8))
            XCTAssertEqual(try cipher.open(row, at: 3, header: header, column: "text"), Data(longText.utf8))
            XCTAssertNil(try cipher.open(row, at: 4, header: header, column: "tags"))
        }
        XCTAssertEqual(emptyLength, Int64(RecordCipher.overhead))
    }

    func testSchemaMigratorReadOnlyV4AndDamagedColumnMismatch() throws {
        let (store, url, key) = try CoreTestFiles.store()
        let saved = try store.save(.text("schema-v4-sample"))
        XCTAssertEqual(try HistoryStore(url: url, key: key).load().map(\.id), [saved.id])

        let raw = try HistoryDatabase(url)
        XCTAssertEqual(try raw.userVersion(), SchemaVersion.current)
        try raw.exec("CREATE TABLE damaged_records(id TEXT PRIMARY KEY)")
        XCTAssertThrowsError(try HistoryStore(url: url, key: key)) { error in
            XCTAssertEqual((error as? AppError)?.code, .damagedDatabase)
        }
    }

    func testParallelColdLoadCorruptedRowOrderingAndRecovery() throws {
        let (store, url, key) = try CoreTestFiles.store(limit: 50)
        let savedIDs = try (0..<24).map { try store.save(.text("parallel-cold-load-entry-\($0)")).id }
        // 破坏两条位于不同并行分片的记录，验证并行解码按原 rowid 顺序归档且其余 22 条完整保留。
        let raw = try HistoryDatabase(url)
        try raw.write("UPDATE records SET text=? WHERE id=?", [.blob(NSData(bytes: [0xDE, 0xAD], length: 2)), .text(savedIDs[5])])
        try raw.write("UPDATE records SET text=? WHERE id=?", [.blob(NSData(bytes: [0xBE, 0xEF], length: 2)), .text(savedIDs[19])])
        try raw.close()

        let reopened = try HistoryStore(url: url, key: key, historyLimit: 50)
        let expected = savedIDs.enumerated().filter { $0.offset != 5 && $0.offset != 19 }.map(\.element).reversed()
        XCTAssertEqual(try reopened.load().map(\.id), Array(expected))
        XCTAssertNotNil(reopened.loadWarning)
        XCTAssertTrue(reopened.containsInHistory(savedIDs[23]))
        XCTAssertFalse(reopened.containsInHistory(savedIDs[5]))
    }
}
