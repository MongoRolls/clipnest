import Foundation
import SQLite3

extension HistoryStore {
    package func exportBackup(to url: URL, password: String, settings: Data, includeHistory: Bool,
                              checkCancellation: () throws -> Void = {}) throws {
        try backupSource.export(to: url, password: password, settings: settings, includeHistory: includeHistory,
                                checkCancellation: checkCancellation)
    }

    func writeArchive(to url: URL, password: String, settings: Data, includeHistory: Bool,
                      checkCancellation: () throws -> Void) throws {
        guard settings.count <= Limits.bytes else { throw BackupArchive.invalid }
        try BackupArchive.write(to: url, password: password, checkCancellation: checkCancellation) { stream in
            try stream.write(.init(kind: .preferences, settings: settings))
            func writeMembers(favorite: Bool) throws {
                let list = favorite ? "favorite" : "history"
                let order = favorite ? "favorite_rank ASC,rowid ASC" : "history_rank DESC,rowid DESC"
                let sql = """
                    SELECT id,kind,width,height,tags,source_app,ocr_text,\(list)_rank,\(list)_at,favorite_rank,favorite_name FROM records
                    WHERE \(list)_rank IS NOT NULL ORDER BY \(order) LIMIT ?
                    """
                try db.rows(sql, [.integer(favorite ? -1 : Int64(historyLimit))]) { row in
                    try checkCancellation()
                    let header = try RecordHeader(row)
                    guard let position = try cipher.order(row, at: 7) else { throw BackupArchive.invalid }
                    var record: BackupArchive.Record?
                    if favorite || sqlite3_column_type(row, 9) == SQLITE_NULL {
                        record = try BackupArchive.Record(payload(for: header.id), source: cipher.open(row, at: 5, header: header, column: "source_app"),
                                                          ocr: cipher.open(row, at: 6, header: header, column: "ocr_text", maxBytes: Limits.ocrBytes),
                                                          tags: decodeTags(row, header))
                    }
                    let name = favorite ? try decodeName(row, at: 10, header) : nil
                    try stream.write(.init(kind: favorite ? .favorite : .history, id: header.id, date: position.date, record: record, favoriteName: name))
                }
            }
            try writeMembers(favorite: true)
            if includeHistory { try writeMembers(favorite: false) }
            try checkCancellation()
            try stream.write(.init(kind: .end))
        }
    }

    package func importBackup<T>(from url: URL, password: String, decodeSettings: (Data) throws -> T,
                                 checkCancellation: () throws -> Void = {}) throws -> T {
        try backupSource.withPreparedImport(from: url, password: password, decodeSettings: decodeSettings,
                                            checkCancellation: checkCancellation) { stage in
            try mergeBackup(stage, checkCancellation: checkCancellation)
        }
    }

    func stageArchive<T>(from url: URL, password: String, decodeSettings: (Data) throws -> T,
                         checkCancellation: () throws -> Void) throws -> (T, HistoryBackup.Memberships) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let stream = try BackupArchive.Stream(file: file, password: password, writing: false)
        let first = try stream.next()
        guard first.kind == .preferences, let data = first.settings, data.count <= Limits.bytes else { throw BackupArchive.invalid }
        let settings = try decodeSettings(data)
        return try db.transaction {
            var readingHistory = false
            var lists = HistoryBackup.Memberships(), historyIDs = Set<String>(), favoriteIDs = Set<String>()
            var storedIDs = Set<String>()
            while true {
                try checkCancellation()
                let finished = try autoreleasepool {
                    let frame = try stream.next()
                    switch frame.kind {
                    case .end:
                        guard (try file.read(upToCount: 1))?.isEmpty != false else { throw BackupArchive.invalid }
                        return true
                    case .preferences: throw BackupArchive.invalid
                    case .favorite:
                        guard !readingHistory, frame.record != nil else { throw BackupArchive.invalid }
                    case .history: readingHistory = true
                    }
                    guard let id = frame.id, let date = frame.date, date.timeIntervalSince1970.isFinite else { throw BackupArchive.invalid }
                    if let record = frame.record {
                        if try stageRecord(record, id: id, isNew: storedIDs.insert(id).inserted) { lists.metadataIDs.insert(id) }
                    } else {
                        // 旧备份中的引用也可由目标 Mac 上已有的收藏满足，推迟到合并时校验。
                        lists.favoriteReferences.insert(id)
                    }
                    var member = HistoryBackup.Member(id: id, date: date)
                    if frame.kind == .favorite {
                        if let name = frame.favoriteName { member.favoriteName = try Entry.normalizedFavoriteName(name) }
                        if favoriteIDs.insert(id).inserted { lists.favorites.append(member) }
                    } else if historyIDs.insert(id).inserted { lists.history.append(member) }
                    return false
                }
                if finished { return (settings, lists) }
            }
        }
    }

    private func stageRecord(_ record: BackupArchive.Record, id: String, isNew: Bool) throws -> Bool {
        let payload = try record.payload(), metadata = try record.metadata()
        guard Self.fingerprint(payload) == id else { throw BackupArchive.invalid }
        // 临时库保留密文。当前帧处理完即释放其明文和缩略图，正式库的容量只在合并时判断。
        defer { setLocal(id) }
        let entry: Entry
        if isNew {
            entry = try save(payload, sourceApp: metadata.source)
        } else {
            guard let stored = try fetchLight(id, date: .distantPast) else { throw BackupArchive.invalid }
            setLocal(id, stored)
            entry = stored
            if stored.sourceAppBundleID == nil, let source = metadata.source { try save(payload, sourceApp: source) }
        }
        if let ocr = metadata.ocr, entry.ocrText == nil { _ = try saveOCRText(ocr, for: id) }
        if !metadata.tags.isEmpty { try setTags(entry.tags + metadata.tags, for: id) }
        return metadata.source != nil || metadata.ocr != nil || !metadata.tags.isEmpty
    }

    package func mergeBackup(_ stage: HistoryBackup.PreparedImport, checkCancellation: () throws -> Void) throws {
        guard stage.belongs(to: backupSource) else { throw BackupArchive.invalid }
        try checkCancellation()
        if !hasLoaded { try load() }
        try db.withImportDatabase(stage.database) {
            try withImportRollback {
                let room = max(0, historyLimit - entries.count)
                let lists = stage.lists
                let newHistory = Set(lists.history.lazy.filter { !self.containsInHistory($0.id) }.prefix(room).map(\.id))
                let importedFavorites = Set(lists.favorites.map(\.id))
                guard lists.favoriteReferences.subtracting(favoriteIDs).isSubset(of: importedFavorites) else { throw BackupArchive.invalid }
                for member in lists.favorites {
                    try checkCancellation()
                    try mergeStagedMember(member, favorite: true, add: !favoriteIDs.contains(member.id),
                                          mergeMetadata: lists.metadataIDs.contains(member.id))
                    if let name = member.favoriteName,
                       try db.exists("SELECT 1 FROM records WHERE id=? AND favorite_name IS NULL", [.text(member.id)]) {
                        try setFavoriteName(name, for: member.id)
                    }
                }
                // 从旧到新插入表头，保留备份内顺序及既有历史的相对顺序。
                for member in lists.history.reversed() {
                    try checkCancellation()
                    let add = newHistory.contains(member.id)
                    let mergeMetadata = lists.metadataIDs.contains(member.id) && !importedFavorites.contains(member.id)
                    if add || (mergeMetadata && cachedEntry(member.id) != nil) {
                        try mergeStagedMember(member, favorite: false, add: add, mergeMetadata: mergeMetadata)
                    }
                }
                try checkCancellation()
            }
        }
    }

    private func mergeStagedMember(_ member: HistoryBackup.Member, favorite: Bool, add: Bool, mergeMetadata: Bool) throws {
        let id = member.id, key = HistoryDatabase.Value.text(id)
        var inserted = false
        if cachedEntry(id) == nil {
            // 可能还有被撤销操作保留的旧行。仅复制新行的密文，保留旧行正文及认证数据。
            let columns = "id,kind,width,height,text,html,rtf,png,thumb,source_app,tags,ocr_text"
            try db.write("INSERT INTO main.records(\(columns)) SELECT \(columns) FROM incoming.records WHERE id=? ON CONFLICT(id) DO NOTHING", [key])
            inserted = db.changes == 1
        }
        if mergeMetadata && !inserted { try mergeStagedMetadata(id) }
        if add {
            guard var entry = try cachedEntry(id) ?? fetchLight(id, date: member.date) else { throw BackupArchive.invalid }
            entry.date = member.date
            entry.favoriteName = nil
            if favorite {
                try db.write("UPDATE records SET favorite_rank=(SELECT COALESCE(MAX(favorite_rank),0)+1 FROM records WHERE favorite_rank IS NOT NULL),favorite_at=? WHERE id=?",
                             [.real(entry.date.timeIntervalSince1970), key])
            } else {
                try rankImportedHistory(id, date: entry.date)
            }
            setLocal(id, entry, at: favorite ? favorites.count : 0, fav: favorite)
        }
    }

    private func mergeStagedMetadata(_ id: String) throws {
        let key = HistoryDatabase.Value.text(id)
        try db.write("""
            UPDATE records AS local SET source_app=COALESCE(local.source_app, src.source_app), ocr_text=COALESCE(local.ocr_text, src.ocr_text)
            FROM incoming.records AS src WHERE local.id=? AND src.id=local.id
            AND ((local.source_app IS NULL AND src.source_app IS NOT NULL) OR (local.ocr_text IS NULL AND src.ocr_text IS NOT NULL))
            """, [key])
        if db.changes > 0, let cached = cachedEntry(id), var updated = try fetchLight(id, date: cached.date) {
            if let i = entries.firstIndex(where: { $0.id == id }) { entries[i] = updated }
            if let i = favorites.firstIndex(where: { $0.id == id }) {
                updated.date = favorites[i].date
                updated.favoriteName = favorites[i].favoriteName
                favorites[i] = updated
                favoritesVersion &+= 1
            }
        }
        let tags = try db.first("SELECT id,kind,width,height,tags FROM incoming.records WHERE id=? AND tags IS NOT NULL", [key]) { row in
            try decodeTags(row, RecordHeader(row))
        }
        if let tags { try setTags(self.tags(for: id) + tags, for: id) }
    }
}
