import Foundation
import SQLite3

enum SchemaVersion {
    static let current: Int32 = 4
    static func supports(_ value: Int32) -> Bool { (2...current).contains(value) }
}

enum SchemaMigrator {
    private static let migrations: [(from: Int32, to: Int32, cols: [String])] = [(2, 3, ["source_app", "tags"]), (3, 4, ["ocr_text"])]
    private static let baseCols = ["id", "kind", "width", "height", "history_rank", "history_at", "favorite_rank", "favorite_at", "text", "thumb", "html", "rtf", "png"]

    static func apply(to db: HistoryDatabase) throws {
        // 已是当前版本时只读校验，避免冷启动拿写锁。
        if try db.userVersion() == SchemaVersion.current {
            _ = try validate(SchemaVersion.current, in: db)
            if try db.exists("SELECT 1 FROM pragma_table_info('records') WHERE name='favorite_name'") { return }
        }
        try db.transaction {
            var v = try db.userVersion()
            if v == 0 {
                try db.exec(
                    "CREATE TABLE records(id TEXT PRIMARY KEY,kind INTEGER NOT NULL,width INTEGER NOT NULL,height INTEGER NOT NULL," +
                    "history_rank INTEGER,history_at REAL,favorite_rank INTEGER,favorite_at REAL," +
                    "source_app BLOB,tags BLOB,ocr_text BLOB,text BLOB,thumb BLOB,html BLOB,rtf BLOB,png BLOB);" +
                    "CREATE INDEX history_order ON records(history_rank) WHERE history_rank IS NOT NULL;" +
                    "CREATE INDEX favorite_order ON records(favorite_rank) WHERE favorite_rank IS NOT NULL;" +
                    "CREATE INDEX unlisted_records ON records(id) WHERE history_rank IS NULL AND favorite_rank IS NULL;"
                )
            } else {
                let archive = try validate(v, in: db)
                let tables = archive.isEmpty ? ["records"] : ["records", "damaged_records"]
                for step in migrations where step.from == v {
                    // SQLite 追加在末尾，两表保持同序以支持逐列复制归档。
                    for t in tables { for col in step.cols { try db.exec("ALTER TABLE \(t) ADD COLUMN \(col) BLOB") } }
                    v = step.to
                }
                guard v == SchemaVersion.current else { throw AppError(L("数据库格式版本无法识别。"), code: .database) }
            }
            // v4 允许附加可空列，旧版仍可读写原字段。归档表必须保持同序。
            if try !db.exists("SELECT 1 FROM pragma_table_info('records') WHERE name='favorite_name'") {
                try db.exec("ALTER TABLE records ADD COLUMN favorite_name BLOB")
                if try db.exists("SELECT 1 FROM sqlite_master WHERE type='table' AND name='damaged_records'") {
                    try db.exec("ALTER TABLE damaged_records ADD COLUMN favorite_name BLOB")
                }
            }
            try db.exec("PRAGMA user_version=\(SchemaVersion.current)")
        }
    }

    private static func validate(_ v: Int32, in db: HistoryDatabase) throws -> [String] {
        func cols(_ t: String) throws -> [String] {
            var out: [String] = []
            try db.rows("SELECT name FROM pragma_table_info(?) ORDER BY cid", [.text(t)], autorelease: false) { out.append(String(cString: sqlite3_column_text($0, 0))) }
            return out
        }
        let archive = try cols("damaged_records"), records = try cols("records")
        guard archive.isEmpty || archive == records else { throw AppError(L("归档表与历史表的列不一致。"), code: .damagedDatabase) }
        guard Set(baseCols + migrations.filter { $0.to <= v }.flatMap(\.cols)).isSubset(of: records) else {
            throw AppError(L("历史表与数据库版本的列不一致。"), code: .damagedDatabase)
        }
        return archive
    }
}

// 所有语句与绑定值生命周期都在调用闭包内结束。
final class HistoryDatabase {
    enum Value { case text(String), integer(Int64), real(Double), blob(NSData), null }
    static let sidecarSuffixes = ["-wal", "-shm", "-journal"]
    private static let cacheLimit = 32
    private var handle: OpaquePointer?, txDepth = 0, cache: [String: OpaquePointer] = [:]
    let url: URL
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ url: URL, readOnly: Bool = false) throws {
        self.url = url
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        // 单连接仅在串行队列访问，NOMUTEX 避免逐列互斥锁开销。
        guard sqlite3_open_v2(url.path, &handle, access | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            throw failure(L("打开数据库"))
        }
        if !readOnly {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try exec("PRAGMA secure_delete=ON")
        }
        try exec("PRAGMA busy_timeout=3000; PRAGMA temp_store=MEMORY; PRAGMA cache_size=-16384")
    }

    deinit { clearCache(); sqlite3_close(handle) }
    var changes: Int32 { sqlite3_changes(handle) }
    func userVersion() throws -> Int32 { Int32(try int64("PRAGMA user_version") ?? 0) }
    func exists(_ sql: String, _ vals: [Value] = []) throws -> Bool { try first(sql, vals) { _ in true } != nil }
    func int64(_ sql: String, _ vals: [Value] = []) throws -> Int64? { try first(sql, vals) { sqlite3_column_int64($0, 0) } }
    func exec(_ sql: String) throws { guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure(L("数据库操作")) } }
    func write(_ sql: String, _ vals: [Value] = []) throws { try rows(sql, vals, autorelease: false) { _ in throw AppError(L("数据库写入意外返回了记录。")) } }

    func close() throws {
        clearCache()
        guard sqlite3_close(handle) == SQLITE_OK else { throw failure(L("关闭数据库")) }
        handle = nil
    }

    static func copySnapshot(from source: URL, to destination: URL, checkCancellation: () throws -> Void) throws {
        let reader = try HistoryDatabase(source, readOnly: true), target = try HistoryDatabase(destination)
        try withExtendedLifetime((reader, target)) {
            guard let backup = sqlite3_backup_init(target.handle, "main", reader.handle, "main") else {
                throw target.failure(L("打开数据库"))
            }
            do {
                var status: Int32
                repeat {
                    try checkCancellation()
                    // 每批归还读锁，让正常收录可在导出期间提交。
                    status = sqlite3_backup_step(backup, 64)
                } while status == SQLITE_OK
                guard status == SQLITE_DONE else {
                    throw target.failure(L("数据库操作"), status: status)
                }
            } catch {
                sqlite3_backup_finish(backup)
                throw error
            }
            guard sqlite3_backup_finish(backup) == SQLITE_OK else { throw target.failure(L("数据库操作")) }
        }
    }

    func withImportDatabase<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        try write("ATTACH DATABASE ? AS incoming", [.text(url.path)])
        let result = Result { try body() }
        clearCache()
        do { try exec("DETACH DATABASE incoming") } catch {
            if case .failure(let original) = result {
                throw AppError(L("%@；清理历史失败：%@", original.localizedDescription, error.localizedDescription))
            }
            throw error
        }
        return try result.get()
    }

    private func clearCache() { cache.values.forEach { sqlite3_finalize($0) }; cache.removeAll() }

    func first<T>(_ sql: String, _ vals: [Value] = [], _ read: (OpaquePointer) throws -> T?) throws -> T? {
        var res: T?
        try rows(sql, vals, autorelease: false) { res = try read($0) }
        return res
    }

    private func failure(_ op: String, status: Int32? = nil) -> AppError {
        let c = status ?? sqlite3_errcode(handle), base = c & 0xff
        let reason = status == nil ? sqlite3_errmsg(handle) : sqlite3_errstr(c)
        return AppError(L("%@失败：%@（%d）。", op, String(cString: reason!), c),
                        code: (base == SQLITE_CORRUPT || base == SQLITE_NOTADB) ? .damagedDatabase : .database)
    }

    func configureIncrementalVacuum() throws {
        guard (try int64("PRAGMA auto_vacuum") ?? 0) != 2 else { return }
        try exec("PRAGMA auto_vacuum=INCREMENTAL")
        if (try int64("PRAGMA page_count") ?? 0) > 0 { clearCache(); try exec("VACUUM") }
    }

    func reclaimFreePages(maxPages: Int = 128, minFreePages: Int = 256) {
        if (try? int64("PRAGMA freelist_count") ?? 0) ?? 0 >= Int64(minFreePages) { try? exec("PRAGMA incremental_vacuum(\(maxPages))") }
    }

    func rows(_ sql: String, _ vals: [Value] = [], autorelease: Bool = true, _ read: (OpaquePointer) throws -> Void) throws {
        let cacheable = !sql.hasPrefix("PRAGMA ") && !sql.contains("NOT IN (")
        let stmt: OpaquePointer
        // 取出时移出缓存，保障回调重入同一 SQL 安全。
        if cacheable, let cached = cache.removeValue(forKey: sql) { stmt = cached } else {
            var p: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &p, nil) == SQLITE_OK, let created = p else { throw failure(L("准备数据库操作")) }
            stmt = created
        }
        try withExtendedLifetime(vals) {
            var ok = false
            defer {
                if ok, cacheable, handle != nil, cache.count < Self.cacheLimit, cache[sql] == nil, sqlite3_reset(stmt) == SQLITE_OK {
                    sqlite3_clear_bindings(stmt); cache[sql] = stmt
                } else { sqlite3_finalize(stmt) }
            }
            for (i, v) in vals.enumerated() {
                let idx = Int32(i + 1), st: Int32
                switch v {
                case .text(let s): st = sqlite3_bind_text(stmt, idx, s, -1, transient)
                case .integer(let n): st = sqlite3_bind_int64(stmt, idx, n)
                case .real(let n): st = sqlite3_bind_double(stmt, idx, n)
                case .blob(let b): st = sqlite3_bind_blob(stmt, idx, b.bytes, Int32(b.length), nil)
                case .null: st = sqlite3_bind_null(stmt, idx)
                }
                guard st == SQLITE_OK else { throw failure(L("绑定数据库字段")) }
            }
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: if autorelease { try autoreleasepool { try read(stmt) } } else { try read(stmt) }
                case SQLITE_DONE: ok = true; return
                default: throw failure(L("执行数据库操作"))
                }
            }
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        let outer = sqlite3_get_autocommit(handle) != 0, pt = "clipnest_tx_\(txDepth)"
        try exec(outer ? "BEGIN IMMEDIATE" : "SAVEPOINT \(pt)")
        txDepth += 1; defer { txDepth -= 1 }
        do {
            let res = try body()
            try exec(outer ? "COMMIT" : "RELEASE SAVEPOINT \(pt)")
            return res
        } catch let orig {
            do { try exec(outer ? "ROLLBACK" : "ROLLBACK TO SAVEPOINT \(pt); RELEASE SAVEPOINT \(pt)") }
            catch { throw AppError(L("%@；回滚失败：%@", orig.localizedDescription, error.localizedDescription)) }
            throw orig
        }
    }

    static func open(_ url: URL) throws -> HistoryDatabase {
        let fs = FileManager.default
        try fs.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try DatabaseRecovery.restoreInterrupted(at: url)
        guard fs.fileExists(atPath: url.path) else { return try HistoryDatabase(url) }
        let db = try HistoryDatabase(url)
        if SchemaVersion.supports(try db.userVersion()) { return db }
        try db.rows("PRAGMA journal_mode=DELETE", autorelease: false) {
            guard let m = sqlite3_column_text($0, 0), String(cString: m).lowercased() == "delete" else {
                throw AppError(L("无法合并旧数据库日志，旧文件已保留。"))
            }
        }
        try db.close()
        for s in sidecarSuffixes where fs.fileExists(atPath: url.path + s) {
            throw AppError(L("旧库关闭后仍存在 %@ 文件，无法安全备份。请关闭其他数据库连接后重试。", s))
        }
        let base = url.deletingPathExtension().appendingPathExtension("v1")
        var backup = base.appendingPathExtension("db"), n = 1
        while ([""] + sidecarSuffixes).contains(where: { fs.fileExists(atPath: backup.path + $0) }) {
            backup = base.appendingPathExtension(String(n)).appendingPathExtension("db"); n += 1
        }
        try fs.moveItem(at: url, to: backup)
        return try HistoryDatabase(url)
    }
}
