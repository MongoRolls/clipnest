import Darwin
import Foundation

/// 仅在用户确认、实例锁已取得且 worker 已释放数据库连接后执行。
package enum DatabaseRecovery {
    private static let fs = FileManager.default, suffixes = [""] + HistoryDatabase.sidecarSuffixes
    private static let reopeningKey = "com.clipnest.database-recovery.reopening"
    private struct Journal: Codable { let archive: String; let files: [String] }

    package static func canArchive(after error: Error) -> Bool { (error as? AppError)?.code == .damagedDatabase }

    package static func archiveAndRestart(at url: URL, reopen: () throws -> HistoryStore) throws -> HistoryStore {
        let m = marker(url)
        try restoreInterrupted(at: url)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let stem = "\(stemName(url)).corrupt-\(stamp)-\(UUID().uuidString)"
        let archive = sibling(url, stem, dir: true), stage = sibling(url, ".\(stem).staging", dir: true), files = try existingFamily(at: url)
        guard files.contains("") else { throw AppError(L("未找到可归档的数据库。"), code: .database) }
        let journal = Journal(archive: stem, files: files)
        return try withFileLocks(at: url, files: files) {
            try fs.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try withRollback({
                for s in files { try fs.copyItem(at: member(url, s), to: stage.appendingPathComponent(stem + ".db" + s)) }
                try fs.moveItem(at: stage, to: archive)
            }, rollback: { try fs.removeItem(at: stage) })
            try AppPaths.writePrivateFile(PropertyListEncoder().encode(journal), to: m)
            return try withRollback({
                for s in files { try unlinkFile(member(url, s)) }
                let td = Thread.current.threadDictionary
                td[reopeningKey] = url.standardizedFileURL.path
                defer { td.removeObject(forKey: reopeningKey) }
                let store = try reopen()
                try fs.removeItem(at: m)
                return store
            }, rollback: { try restore(journal, at: url) })
        }
    }

    static func restoreInterrupted(at url: URL) throws {
        guard Thread.current.threadDictionary[reopeningKey] as? String != url.standardizedFileURL.path else { return }
        let m = marker(url)
        guard fs.fileExists(atPath: m.path) else { return }
        let j = try PropertyListDecoder().decode(Journal.self, from: Data(contentsOf: m))
        let set = Set(j.files)
        guard j.archive.hasPrefix(stemName(url) + ".corrupt-"), !j.archive.contains("/"), j.files.contains(""),
              set.isSubset(of: suffixes), set.count == j.files.count else {
            throw AppError(L("数据库恢复记录无效，原始归档已保留。"), code: .database)
        }
        try withFileLocks(at: url, files: existingFamily(at: url)) { try restore(j, at: url) }
    }

    private static func restore(_ j: Journal, at url: URL) throws {
        let archive = sibling(url, j.archive, dir: true)
        for s in suffixes {
            let target = member(url, s)
            if j.files.contains(s) {
                let copy = sibling(url, ".\(j.archive).restoring\(s)")
                if fs.fileExists(atPath: copy.path) { try unlinkFile(copy) }
                try fs.copyItem(at: archive.appendingPathComponent(j.archive + ".db" + s), to: copy)
                guard rename(copy.path, target.path) == 0 else { throw posixErr() }
            } else if fs.fileExists(atPath: target.path) { try unlinkFile(target) }
        }
        try fs.removeItem(at: marker(url))
    }

    private static func withFileLocks<T>(at url: URL, files: [String], _ body: () throws -> T) throws -> T {
        var fds: [Int32] = []
        defer { fds.forEach { _ = close($0) } }
        for s in files {
            let fd = open(member(url, s).path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw posixErr() }
            fds.append(fd)
            // OFD 锁与 SQLite 字节范围锁冲突，确保主文件及 WAL 空闲。
            var lock = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
            guard fcntl(fd, F_OFD_SETLK, &lock) == 0 else { throw posixErr() }
        }
        return try body()
    }

    private static func existingFamily(at url: URL) throws -> [String] {
        try suffixes.filter { s in
            var info = stat()
            if lstat(member(url, s).path, &info) != 0 {
                if errno == ENOENT { return false }
                throw posixErr()
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw AppError(L("数据库文件类型无效。"), code: .database) }
            return true
        }
    }

    private static func withRollback<T>(_ body: () throws -> T, rollback: () throws -> Void) throws -> T {
        do { return try body() } catch let orig {
            do { try rollback() } catch { throw AppError(L("%@；回滚失败：%@", orig.localizedDescription, error.localizedDescription), code: .database) }
            throw orig
        }
    }

    private static func stemName(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }
    private static func sibling(_ url: URL, _ name: String, dir: Bool = false) -> URL { url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: dir) }
    private static func marker(_ url: URL) -> URL { member(url, ".recovery.plist") }
    private static func member(_ url: URL, _ s: String) -> URL { URL(fileURLWithPath: url.path + s) }
    private static func unlinkFile(_ url: URL) throws { guard unlink(url.path) == 0 else { throw posixErr() } }
    private static func posixErr() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
