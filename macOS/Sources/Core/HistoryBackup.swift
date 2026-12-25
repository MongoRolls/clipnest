import CryptoKit
import Foundation

/// 后台备份仅携带开独立连接所需的值，正式库仍由 StoreWorker 独占。
package struct HistoryBackup {
    struct Member {
        let id: String, date: Date
        var favoriteName: String?
    }

    struct Memberships {
        var history: [Member] = [], favorites: [Member] = []
        var favoriteReferences = Set<String>()
        var metadataIDs = Set<String>()
    }

    package struct PreparedImport {
        fileprivate let targetURL: URL, key: SymmetricKey
        let database: URL
        let lists: Memberships

        func belongs(to target: HistoryBackup) -> Bool { targetURL == target.url && key == target.key }
    }

    let url: URL, key: SymmetricKey, historyLimit: Int
    private static let prefix = ".clipnest-backup-"

    package func export(to destination: URL, password: String, settings: Data, includeHistory: Bool,
                        checkCancellation: () throws -> Void = {}) throws {
        try withDatabase { database in
            try HistoryDatabase.copySnapshot(from: url, to: database, checkCancellation: checkCancellation)
            let snapshot = try HistoryStore(url: database, key: key, historyLimit: historyLimit)
            try snapshot.writeArchive(to: destination, password: password, settings: settings,
                                      includeHistory: includeHistory, checkCancellation: checkCancellation)
        }
    }

    package func withPreparedImport<T>(from source: URL, password: String, decodeSettings: (Data) throws -> T,
                                       checkCancellation: () throws -> Void, merge: (PreparedImport) throws -> Void) throws -> T {
        try withDatabase { database in
            let stage = try HistoryStore(url: database, key: key)
            try stage.load()
            let (settings, lists) = try stage.stageArchive(from: source, password: password, decodeSettings: decodeSettings,
                                                          checkCancellation: checkCancellation)
            let prepared = PreparedImport(targetURL: url, key: key, database: database, lists: lists)
            try stage.db.close()
            try checkCancellation()
            try merge(prepared)
            return settings
        }
    }

    private func withDatabase<T>(_ body: (URL) throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent().appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
        let fs = FileManager.default
        try fs.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do { try fs.removeItem(at: directory) } catch {
                // 写入已经提交时仍交付成功结果，临时文件在下次持有实例锁后清理。
                let error = error as NSError
                NSLog("清理备份工作目录 %@ %ld", error.domain, error.code)
            }
        }
        return try body(directory.appendingPathComponent("history.db"))
    }

    package static func cleanInterrupted(in directory: URL) throws {
        let fs = FileManager.default
        for url in try fs.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            let type = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard type.isDirectory == true, type.isSymbolicLink != true else { continue }
            try fs.removeItem(at: url)
        }
    }
}
