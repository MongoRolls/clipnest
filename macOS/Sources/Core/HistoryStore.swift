import CoreGraphics
import CryptoKit
import Foundation

package final class HistoryStore {
    package struct DeletedEntry: Equatable {
        package let id: String
        package let fromFavorites: Bool
        let rank: Int64, date: Date, index: Int
        var favoriteName: String?
    }

    private typealias Val = HistoryDatabase.Value
    private static let nextRank = "(SELECT MAX(COALESCE(MAX(history_rank),0),?)+1 FROM records WHERE history_rank IS NOT NULL)"
    private static let unlisted = "history_rank IS NULL AND favorite_rank IS NULL"

    package internal(set) var entries: [Entry] = [], favorites: [Entry] = [], favoriteIDs: Set<String> = []
    package internal(set) var favoritesVersion: UInt64 = 0
    package internal(set) var loadWarning: AppError?
    package internal(set) var historyLimit: Int
    let db: HistoryDatabase
    let cipher: RecordCipher
    package var backupSource: HistoryBackup { HistoryBackup(url: db.url, key: cipher.key, historyLimit: historyLimit) }
    private var entryIDs: Set<String> = [], retainedIDs: [String: Int] = [:]
    private(set) var hasLoaded = false
    private var reservedHistoryRank: Int64 = 0

    package init(url: URL, key: SymmetricKey, historyLimit: Int = Limits.defaultHistory) throws {
        try Self.checkLimit(historyLimit)
        self.historyLimit = historyLimit
        db = try HistoryDatabase.open(url)
        cipher = RecordCipher(key: key)
        try db.configureIncrementalVacuum()
        try SchemaMigrator.apply(to: db)
    }

    private static func checkLimit(_ n: Int) throws {
        guard Limits.historyChoices.contains(n) else { throw AppError(L("请选择有效的历史保留条数。"), code: .validation) }
    }

    private func update(_ set: String, where cond: String = "id=?", _ vals: [Val] = []) throws {
        try db.write("UPDATE records SET \(set) WHERE \(cond)", vals)
    }

    private func clearRank(_ fav: Bool, where cond: String, _ vals: [Val] = []) throws {
        let c = fav ? "favorite" : "history"
        try update("\(c)_rank=NULL,\(c)_at=NULL" + (fav ? ",favorite_name=NULL" : ""), where: cond, vals)
    }

    private func query<T>(_ cols: String, where cond: String = "id=?", _ vals: [Val], _ read: (OpaquePointer) throws -> T?) throws -> T? {
        try db.first("SELECT \(cols) FROM records WHERE \(cond)", vals, read)
    }

    package static func fingerprint(_ payload: Payload) -> String { RecordCipher.fingerprint(payload) }

    // save() / addFavorite() 同时维护内存列表。外层事务失败必须还原这些值，保留已发给界面的快照。
    func withImportRollback<T>(_ body: () throws -> T) throws -> T {
        let snapshot = (entries, favorites, entryIDs, favoriteIDs, favoritesVersion, loadWarning, hasLoaded)
        do {
            return try db.transaction(body)
        } catch {
            (entries, favorites, entryIDs, favoriteIDs, favoritesVersion, loadWarning, hasLoaded) = snapshot
            throw error
        }
    }

    func rankImportedHistory(_ id: String, date: Date) throws {
        try update("history_rank=\(Self.nextRank),history_at=?",
                   [.integer(reservedHistoryRank), .real(date.timeIntervalSince1970), .text(id)])
    }

    package func containsInHistory(_ id: String) -> Bool { entryIDs.contains(id) }

    @discardableResult
    package func load() throws -> [Entry] {
        var raw: [RecordCipher.CapturedRow] = [], unlistedCount = 0
        var hist: [(rank: Int64, rowID: Int64, entry: Entry)] = []
        var favs: [(Int64, Entry)] = [], bad: [Int64] = [], firstErr: Error?
        var tagError: Error?, nameError: Error?
        var batchBytes = 0
        func decodeBatch() {
            for item in cipher.decodeLightRows(raw, byteCount: batchBytes) {
                switch item {
                case .entry(let r, var e, let tagsFailure, let nameFailure):
                    tagError = tagError ?? tagsFailure
                    nameError = nameError ?? nameFailure
                    if let f = r.favorite {
                        var favorite = e
                        favorite.date = f.date
                        favs.append((f.rank, favorite))
                    }
                    if let h = r.history {
                        e.favoriteName = nil
                        hist.append((h.rank, r.rowID, e))
                    }
                case let .damaged(rowID, err): bad.append(rowID); firstErr = firstErr ?? err
                }
            }
            raw.removeAll(keepingCapacity: true)
            batchBytes = 0
        }
        try db.rows("SELECT \(RecordCipher.listColumns) FROM records ORDER BY rowid", autorelease: false) { row in
            guard let item = cipher.captureLightRow(row) else { unlistedCount += 1; return }
            raw.append(item)
            if case .ready(let r) = item { batchBytes += r.byteCount }
            if batchBytes >= 8 * 1024 * 1024 || raw.count >= 128 { autoreleasepool { decodeBatch() } }
        }
        decodeBatch()
        if let err = firstErr, hist.isEmpty && favs.isEmpty {
            throw AppError(L("所有记录均未通过校验，请检查密钥或数据库。%@", err.localizedDescription), code: .damagedDatabase)
        }
        if !bad.isEmpty || hist.count > historyLimit || unlistedCount > 0 {
            if try db.transaction({
                if !bad.isEmpty {
                    try db.exec("CREATE TABLE IF NOT EXISTS damaged_records AS SELECT * FROM records WHERE 0")
                    for row in bad {
                        try db.write("INSERT INTO damaged_records SELECT * FROM records WHERE rowid=?", [.integer(row)])
                        try db.write("DELETE FROM records WHERE rowid=?", [.integer(row)])
                    }
                }
                let trimmed = hist.count > historyLimit ? try trimHistory(to: historyLimit) : (unlistedCount > 0 ? try clean() : false)
                return !bad.isEmpty || trimmed
            }) { db.reclaimFreePages() }
        }
        entries = hist.sorted { ($0.rank, $0.rowID) > ($1.rank, $1.rowID) }.prefix(historyLimit).map(\.entry)
        entryIDs = Set(entries.map(\.id))
        favorites = favs.sorted { $0.0 < $1.0 }.map(\.1)
        favoriteIDs = Set(favorites.map(\.id))
        hasLoaded = true
        favoritesVersion &+= 1
        loadWarning = firstErr.map { AppError(L("已保留 %ld 条异常记录的原始数据。%@", bad.count, $0.localizedDescription)) }
        if let tagError {
            let warning = L("部分标签无法读取，原始数据已保留。%@", tagError.localizedDescription)
            loadWarning = AppError([loadWarning?.localizedDescription, warning].compactMap { $0 }.joined(separator: "\n"))
        }
        if let nameError {
            let warning = L("部分收藏名称无法读取，原始数据已保留。%@", nameError.localizedDescription)
            loadWarning = AppError([loadWarning?.localizedDescription, warning].compactMap { $0 }.joined(separator: "\n"))
        }
        return entries
    }

    package func relocalize() {
        if entries.contains(where: \.needsRelocalize) { entries = entries.map { $0.relocalized() } }
        if favorites.contains(where: \.needsRelocalize) { favorites = favorites.map { $0.relocalized() }; favoritesVersion &+= 1 }
    }

    package func cachedEntry(_ id: String) -> Entry? { idx(id).map { entries[$0] } ?? idx(id, fav: true).map { favorites[$0] } }

    package func payload(for id: String) throws -> Payload {
        guard let res = try query(RecordCipher.payloadColumns, [.text(id)], cipher.payload) else { throw AppError(L("记录已不存在。")) }
        try res.validate()
        guard Self.fingerprint(res) == id else { throw AppError(L("记录的内容指纹校验失败。")) }
        return res
    }

    func fetchLight(_ id: String, date: Date) throws -> Entry? {
        guard var entry = try query(RecordCipher.lightColumns, [.text(id)], { try cipher.lightEntry($0, date: date) }) else { return nil }
        // 退回缓存以外的保留记录时也带回标签；读取标签失败不能阻断复制正文。
        do { entry.tags = try tags(for: id) }
        catch { loadWarning = AppError(L("部分标签无法读取，原始数据已保留。%@", error.localizedDescription)) }
        return entry
    }

    func decodeTags(_ row: OpaquePointer, _ header: RecordHeader) throws -> [String] {
        guard let data = try cipher.open(row, at: 4, header: header, column: "tags") else { return [] }
        return try RecordCipher.decodeTags(data)
    }

    private func tagRecord(for id: String) throws -> (header: RecordHeader, tags: [String]) {
        guard let record = try query("id,kind,width,height,tags", [.text(id)], { row in
            let header = try RecordHeader(row)
            return (header, try decodeTags(row, header))
        }) else { throw AppError(L("记录已不存在。")) }
        return record
    }

    package func tags(for id: String) throws -> [String] { try tagRecord(for: id).tags }

    @discardableResult
    package func setTags(_ tags: [String], for id: String) throws -> [String] {
        var seen = Set<String>()
        let values = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(values)
        guard data.count <= Limits.bytes else { throw AppError(L("标签内容过长。"), code: .validation) }
        let saved = try db.transaction {
            // 保留不能读取的旧密文，避免失败读取被误作空列表覆盖。
            let record = try tagRecord(for: id)
            guard record.tags != values else { return record.tags }
            try update("tags=?", [try cipher.seal(values.isEmpty ? nil : data, record.header, "tags"), .text(id)])
            return values
        }
        if let i = idx(id) { entries[i].tags = saved }
        if let i = idx(id, fav: true), favorites[i].tags != saved {
            favorites[i].tags = saved
            favoritesVersion &+= 1
        }
        return saved
    }

    @discardableResult
    package func save(_ payload: Payload, sourceApp: String? = nil, clearPreviousSource: Bool = false) throws -> Entry {
        try payload.validate()
        if sourceApp?.isEmpty == true { throw AppError(L("来源应用标识无效。"), code: .validation) }
        let id = Self.fingerprint(payload), date = Date()
        if let existing = try cachedEntry(id) ?? ((!hasLoaded || retainedIDs[id] != nil) ? fetchLight(id, date: date) : nil) {
            return try promote(existing, date: date, sourceApp: sourceApp, clearPreviousSource: clearPreviousSource)
        }
        // 缩略图处理与加密在事务外执行，避免阻塞写锁。
        let h = RecordHeader(id: id, content: payload.content)
        func seal(_ d: Data?, _ c: String) throws -> Val { try cipher.seal(d, h, c) }
        var vals: [Val] = [.text(id), .integer(h.kind), .integer(Int64(h.width)), .integer(Int64(h.height))]
        var image: CGImage?
        switch payload {
        case let .text(s, html, rtf): vals += [try cipher.seal(s, h, "text"), try seal(html, "html"), try seal(rtf, "rtf"), .null, .null]
        case let .files(paths): vals += [try cipher.seal(paths.joined(separator: "\0"), h, "text"), .null, .null, .null, .null]
        case let .image(data, w, ht):
            let small = max(w, ht) <= Tuning.thumbnailMaxPixelSize && data.count <= 256 * 1024
            var pngRes: Result<Val, Error>?
            let group = DispatchGroup()
            if !small {
                // 大图并发加密原图与生成缩略图。
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async { [cipher] in pngRes = Result { try cipher.seal(data, h, "png") }; group.leave() }
            }
            defer { group.wait() }
            image = try ClipImage.thumbnail(data, maxPixelSize: Tuning.thumbnailMaxPixelSize, expectedSize: (w, ht))
            let thumb = try seal(small ? data : try ClipImage.png(image!), "thumb")
            group.wait()
            vals += [.null, .null, .null, try pngRes?.get() ?? seal(data, "png"), thumb]
        }
        vals += [try cipher.seal(sourceApp, h, "source_app"), .integer(reservedHistoryRank), .real(date.timeIntervalSince1970)]
        try commit(trim: !hasLoaded || entries.count >= historyLimit) {
            try db.write("INSERT INTO records(id,kind,width,height,text,html,rtf,png,thumb,source_app,history_rank,history_at) VALUES(?,?,?,?,?,?,?,?,?,?,\(Self.nextRank),?)", vals)
        }
        let entry = Entry(id: id, date: date, content: payload.content, thumbnail: image, sourceAppBundleID: sourceApp)
        remember(entry)
        return entry
    }

    @discardableResult
    package func recordUse(of entry: Entry) throws -> Entry { try promote(cachedEntry(entry.id) ?? entry, date: Date(), sourceApp: nil) }

    private func promote(_ entry: Entry, date: Date, sourceApp: String?, clearPreviousSource: Bool = false) throws -> Entry {
        var e = entry
        e.favoriteName = nil
        let src: Val? = ((sourceApp != nil || clearPreviousSource) && sourceApp != e.sourceAppBundleID)
            ? try cipher.seal(sourceApp, RecordHeader(id: e.id, content: e.content), "source_app") : nil
        try commit(trim: !entryIDs.contains(e.id) && (!hasLoaded || entries.count >= historyLimit)) {
            if let src { try update("source_app=?", [src, .text(e.id)]); e.sourceAppBundleID = sourceApp }
            try update("history_rank=\(Self.nextRank),history_at=?", [.integer(reservedHistoryRank), .real(date.timeIntervalSince1970), .text(e.id)])
            guard db.changes == 1 else { throw AppError(L("历史记录不存在，无法更新复制时间。")) }
        }
        e.date = date; remember(e)
        return e
    }

    private func commit(trim: Bool, _ body: () throws -> Void) throws {
        if try db.transaction({ try body(); return trim ? try trimHistory(to: historyLimit) : false }) { db.reclaimFreePages() }
    }

    @discardableResult
    package func saveOCRText(_ text: String, for id: String) throws -> (updated: Bool, affectsFavorites: Bool) {
        let stored: String? = try db.transaction {
            guard let img = try query(RecordCipher.ocrTargetColumns, where: "id=? AND kind=1 AND (history_rank IS NOT NULL OR favorite_rank IS NOT NULL)", [.text(id)], cipher.ocrTarget) else { return nil }
            guard (1...Limits.bytes).contains(img.pngLength) else { throw AppError(L("记录的正文列无效。")) }
            let limit = min(Limits.ocrBytes, Limits.bytes - img.pngLength), utf8 = text.utf8
            var end = utf8.count > limit ? utf8.index(utf8.startIndex, offsetBy: limit) : utf8.endIndex
            while end != utf8.endIndex, end.samePosition(in: text.unicodeScalars) == nil { utf8.formIndex(before: &end) }
            guard end != utf8.startIndex || text.isEmpty else {
                throw AppError(L("图片和识别文字合计超过 %ld MiB，无法保存文字索引。", Limits.recordSizeMiB), code: .ocrIndexCapacity)
            }
            let out = end == utf8.endIndex ? text : String(decoding: utf8[..<end], as: UTF8.self)
            try update("ocr_text=?", where: "id=? AND kind=1", [try cipher.seal(out, img.header, "ocr_text"), .text(id)])
            return out
        }
        guard let stored else { return (false, false) }
        let hi = idx(id), fi = idx(id, fav: true)
        if let entry = hi.map({ entries[$0] }) ?? fi.map({ favorites[$0] }) {
            var updated = entry.withOCR(stored)
            if let hi { entries[hi] = updated }
            if let fi { updated.date = favorites[fi].date; updated.favoriteName = favorites[fi].favoriteName; favorites[fi] = updated; favoritesVersion &+= 1 }
        }
        return (true, fi != nil)
    }

    func decodeName(_ row: OpaquePointer, at index: Int32, _ header: RecordHeader) throws -> String? {
        guard let data = try cipher.open(row, at: index, header: header, column: "favorite_name", maxBytes: 4096) else { return nil }
        return try RecordCipher.decodeName(data)
    }

    package func setFavoriteName(_ input: String, for id: String) throws {
        guard let i = idx(id, fav: true) else { throw AppError(L("收藏记录不存在，无法重命名。")) }
        let name = try Entry.normalizedFavoriteName(input)
        let header = RecordHeader(id: id, content: favorites[i].content)
        try update("favorite_name=?", where: "id=? AND favorite_rank IS NOT NULL",
                   [try cipher.seal(name, header, "favorite_name"), .text(id)])
        guard db.changes == 1 else { throw AppError(L("收藏记录不存在，无法重命名。")) }
        favorites[i].favoriteName = name
        favoritesVersion &+= 1
    }

    package func addFavorite(_ id: String) throws {
        if favoriteIDs.contains(id) { return }
        guard let i = idx(id) else { throw AppError(L("历史记录不存在，无法收藏。")) }
        try update("favorite_rank=(SELECT COALESCE(MAX(favorite_rank),0)+1 FROM records WHERE favorite_rank IS NOT NULL),favorite_at=history_at",
                   where: "id=? AND history_rank IS NOT NULL AND favorite_rank IS NULL", [.text(id)])
        guard db.changes == 1 else { throw AppError(L("历史记录不存在或已收藏。")) }
        setLocal(id, entries[i], at: favorites.count, fav: true)
    }

    package func moveFavorite(_ id: String, relativeTo neighborID: String, insertAfter: Bool) throws {
        guard let src = idx(id, fav: true), let nb = idx(neighborID, fav: true) else { throw AppError(L("拖动的收藏或目标收藏已不存在。")) }
        let raw = nb + (insertAfter ? 1 : 0), dst = raw - (src < raw ? 1 : 0)
        guard src != nb, src != dst else { return }
        var list = favorites
        list.insert(list.remove(at: src), at: dst)
        try db.transaction {
            if try !shiftFavoriteRanks(from: src, to: dst) { try persistFavoriteRanks(list) }
        }
        favorites = list; favoritesVersion &+= 1
    }

    package func removeFavorite(_ id: String) throws { try removeMember(id, fav: true) }
    package func delete(_ id: String) throws { try removeMember(id, fav: false) }
    package func clear() throws { try removeMember(nil, fav: false) }

    private func removeMember(_ id: String?, fav: Bool) throws {
        try db.transaction {
            if let id {
                try clearRank(fav, where: fav ? "id=? AND favorite_rank IS NOT NULL" : "id=?", [.text(id)])
                if fav && db.changes != 1 { throw AppError(L("收藏记录不存在，无法取消收藏。"), code: .database) }
            } else { try clearRank(false, where: "history_rank IS NOT NULL") }
            try clean()
        }
        if let id { db.reclaimFreePages(); setLocal(id, fav: fav) }
        else { db.reclaimFreePages(maxPages: 4096, minFreePages: 1); entries.removeAll(); entryIDs.removeAll() }
    }

    package func setHistoryLimit(_ limit: Int) throws {
        try Self.checkLimit(limit)
        if limit < historyLimit {
            if try db.transaction({ try trimHistory(to: limit) }) { db.reclaimFreePages(minFreePages: 1) }
            while entries.count > limit { entryIDs.remove(entries.removeLast().id) }
        }
        historyLimit = limit
    }

    package func deleteForUndo(_ id: String, fromFavorites fav: Bool) throws -> DeletedEntry? {
        let deleted: DeletedEntry? = try db.transaction {
            let col = fav ? "favorite" : "history"
            guard let pos = try query("\(col)_rank,\(col)_at", [.text(id)], { try cipher.order($0, at: 0) }) else { return nil }
            try clearRank(fav, where: "id=? AND \(col)_rank IS NOT NULL", [.text(id)])
            let index = idx(id, fav: fav) ?? 0
            return DeletedEntry(id: id, fromFavorites: fav, rank: pos.rank, date: pos.date, index: index,
                                favoriteName: fav ? idx(id, fav: true).flatMap { favorites[$0].favoriteName } : nil)
        }
        guard let deleted else { return nil }
        // 删除首项会降低 SQL 的最大顺位，新收录仍须排在待撤销记录之前。
        if !fav { reservedHistoryRank = max(reservedHistoryRank, deleted.rank) }
        retainedIDs[id, default: 0] += 1; setLocal(id, fav: fav)
        return deleted
    }

    @discardableResult
    package func restore(_ d: DeletedEntry) throws -> Bool {
        let id = d.id, fav = d.fromFavorites, idVal = Val.text(id), ts = Val.real(d.date.timeIntervalSince1970)
        let (restored, ok, evicted) = try db.transaction { () -> ((Entry, Int)?, Bool, Bool) in
            guard let m = try query("history_rank,favorite_rank", [idVal], cipher.membership) else { return (nil, false, false) }
            if fav ? m.hasFavorite : m.hasHistory { return (nil, true, false) }
            guard var entry = try fetchLight(id, date: d.date) else { return (nil, false, false) }
            if fav {
                entry.favoriteName = d.favoriteName
                let name = try cipher.seal(d.favoriteName, RecordHeader(id: id, content: entry.content), "favorite_name")
                var list = favorites; let target = min(d.index, list.count)
                list.insert(entry, at: target)
                try update("favorite_at=?,favorite_name=?", [ts, name, idVal]); try persistFavoriteRanks(list)
                return ((entry, target), true, false)
            }
            try update("history_rank=?,history_at=?", [.integer(d.rank), ts, idVal])
            let trimmed = try trimHistory(to: historyLimit)
            guard try db.exists("SELECT 1 FROM records WHERE id=? AND history_rank IS NOT NULL", [idVal]) else { return (nil, false, trimmed) }
            let before = Int(try db.int64("SELECT COUNT(*) FROM records WHERE (history_rank,rowid) > (?,(SELECT rowid FROM records WHERE id=?))",
                                          [.integer(d.rank), idVal]) ?? 0)
            return ((entry, before), true, trimmed)
        }
        if evicted { db.reclaimFreePages() }
        if let (entry, i) = restored { setLocal(id, entry, at: i, fav: fav) }
        if retainedIDs[id] != nil { try releaseCaptureTail(id) }
        return ok
    }

    package func discardDeleted(_ d: DeletedEntry) throws {
        guard retainedIDs[d.id] != nil else { return }
        try releaseCaptureTail(d.id); db.reclaimFreePages()
    }

    package func retainCaptureTail() -> String? {
        guard entries.count == historyLimit, let id = entries.last?.id, !favoriteIDs.contains(id) else { return nil }
        retainedIDs[id, default: 0] += 1; return id
    }

    package func releaseCaptureTail(_ id: String) throws {
        guard let count = retainedIDs[id] else { throw AppError(L("未找到需释放的历史记录。")) }
        if count > 1 { retainedIDs[id] = count - 1; return }
        retainedIDs.removeValue(forKey: id)
        if !entryIDs.contains(id) && !favoriteIDs.contains(id) { try db.write("DELETE FROM records WHERE id=? AND \(Self.unlisted)", [.text(id)]) }
    }

    package func withRetainedRecord<T>(_ id: String, _ body: () throws -> T) throws -> T {
        guard try db.exists("SELECT 1 FROM records WHERE id=?", [.text(id)]) else { throw AppError(L("该记录已被淘汰，请重新选择。")) }
        retainedIDs[id, default: 0] += 1
        let res = Result { try body() }
        do { try releaseCaptureTail(id) } catch {
            if case .failure(let orig) = res { throw AppError(L("%@；清理历史失败：%@", orig.localizedDescription, error.localizedDescription)) }
            throw error
        }
        return try res.get()
    }

    private func idx(_ id: String, fav: Bool = false) -> Int? {
        fav ? (favoriteIDs.contains(id) ? favorites.firstIndex { $0.id == id } : nil)
            : (entryIDs.contains(id) ? entries.firstIndex { $0.id == id } : nil)
    }

    private func persistFavoriteRanks(_ list: [Entry]) throws {
        for (i, e) in list.enumerated() {
            try update("favorite_rank=?1", where: "id=?2 AND (favorite_rank IS NULL OR favorite_rank<>?1)", [.integer(Int64(i + 1)), .text(e.id)])
        }
    }

    func setLocal(_ id: String, _ entry: Entry? = nil, at i: Int = 0, fav: Bool = false) {
        func apply(_ list: inout [Entry], _ ids: inout Set<String>, limit: Int?) {
            if entry != nil, let limit, i >= limit { return }
            if ids.contains(id) { list.removeAll { $0.id == id } }
            guard let entry else { ids.remove(id); return }
            list.insert(entry, at: min(i, list.count)); ids.insert(id)
            if let limit { while list.count > limit { ids.remove(list.removeLast().id) } }
        }
        if fav { apply(&favorites, &favoriteIDs, limit: nil); favoritesVersion &+= 1 }
        else { apply(&entries, &entryIDs, limit: historyLimit) }
    }

    private func remember(_ entry: Entry) {
        setLocal(entry.id, entry)
        if let i = idx(entry.id, fav: true), favorites[i].sourceAppBundleID != entry.sourceAppBundleID {
            favorites[i].sourceAppBundleID = entry.sourceAppBundleID; favoritesVersion &+= 1
        }
    }

    @discardableResult
    private func trimHistory(to limit: Int) throws -> Bool {
        // 双列 DESC 倒扫覆盖索引 history_order(history_rank, rowid)，零临时排序。
        try clearRank(false, where: "rowid IN (SELECT rowid FROM records WHERE history_rank IS NOT NULL ORDER BY history_rank DESC,rowid DESC LIMIT -1 OFFSET ?)", [.integer(Int64(limit))])
        return db.changes > 0 ? try clean() : false
    }

    @discardableResult
    private func clean() throws -> Bool {
        let base = "DELETE FROM records WHERE \(Self.unlisted)"
        if retainedIDs.isEmpty { try db.write(base) } else {
            let slots = Array(repeating: "?", count: retainedIDs.count).joined(separator: ",")
            try db.write(base + " AND id NOT IN (\(slots))", retainedIDs.keys.map(Val.text))
        }
        return db.changes > 0
    }
}
