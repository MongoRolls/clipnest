import AppKit

/// 可变的 store 仅在私有串行队列访问，异步接口在主线程交付快照或独立的值。
final class StoreWorker: @unchecked Sendable {
    struct Snapshot {
        let entries: [Entry]
        let favorites: ([Entry], Set<String>)?
    }
    enum FavoritesPolicy {
        case historyOnly
        case includeFavorites
        case ifChanged(since: UInt64)
    }

    private let queue = DispatchQueue(label: "com.clipnest.history")
    private var store: HistoryStore?
    private var lastPublishedFavoritesVersion: UInt64?

    func snapshot(_ store: HistoryStore, favorites policy: FavoritesPolicy) -> Snapshot {
        dispatchPrecondition(condition: .onQueue(queue))
        let includeFavorites: Bool
        switch policy {
        case .historyOnly: includeFavorites = false
        case .includeFavorites: includeFavorites = true
        case .ifChanged(let previous):
            includeFavorites = store.favoritesVersion != previous || store.favoritesVersion != lastPublishedFavoritesVersion
        }
        if includeFavorites { lastPublishedFavoritesVersion = store.favoritesVersion }
        return Snapshot(entries: store.entries, favorites: includeFavorites ? (store.favorites, store.favoriteIDs) : nil)
    }

    func onQueue(_ body: @escaping (HistoryStore) throws -> Void, onError: @escaping (Error) -> Void) {
        queue.async {
            do {
                try autoreleasepool {
                    guard let store = self.store else { throw AppError(L("历史数据库尚未加载。")) }
                    try body(store)
                }
            } catch { onError(error) }
        }
    }

    func run<T>(_ body: @escaping (HistoryStore) throws -> T, reply: @escaping BackgroundWork.Reply<T>) {
        onQueue({ store in
            let value = try body(store)
            DispatchQueue.main.async { reply(.success(value)) }
        }, onError: { error in
            DispatchQueue.main.async { reply(.failure(error)) }
        })
    }

    func open(_ factory: @escaping () throws -> HistoryStore, archiveAt url: URL?, reply: @escaping BackgroundWork.Reply<(Snapshot, AppError?)>) {
        BackgroundWork.run(on: queue, {
            let reopen = {
                let store = try factory()
                try store.load()
                return store
            }
            let next = try url.map { try DatabaseRecovery.archiveAndRestart(at: $0, reopen: reopen) } ?? reopen()
            self.store = next
            return (self.snapshot(next, favorites: .includeFavorites), next.loadWarning)
        }, reply: reply)
    }

    func preview(_ id: String, reply: @escaping BackgroundWork.Reply<CGImage>) {
        onQueue({ store in
            guard case let .image(png, w, h) = try store.payload(for: id) else { throw AppError(L("所选记录没有图片。")) }
            // 详情预览图解码脱离数据库串行队列，避免大图缩放阻塞复制或收录。
            BackgroundWork.run(on: .global(qos: .userInitiated), {
                try ClipImage.thumbnail(png, maxPixelSize: Tuning.previewMaxPixelSize, expectedSize: (w, h))
            }, reply: reply)
        }, onError: { err in DispatchQueue.main.async { reply(.failure(err)) } })
    }

    func transferBackup(_ operation: BackupOperation, at url: URL, password: String, token: CancellationToken,
                        onImport: @escaping @MainActor (Snapshot) -> Void, reply: @escaping BackgroundWork.Reply<BackupPreferences?>) {
        onQueue({ [self] store in
            let source = store.backupSource
            BackgroundWork.run(on: .global(qos: .utility), { [self] in
                let check = { if token.isCancelled { throw CancellationError() } }
                try check()
                switch operation {
                case let .export(prefs, includeHistory):
                    try source.export(to: url, password: password, settings: PropertyListEncoder().encode(prefs),
                                      includeHistory: includeHistory, checkCancellation: check)
                    return nil
                case .import:
                    return try source.withPreparedImport(from: url, password: password, decodeSettings: BackupPreferences.decode,
                                                         checkCancellation: check) { stage in
                        try queue.sync {
                            guard let target = self.store else { throw AppError(L("历史数据库尚未加载。")) }
                            try target.mergeBackup(stage, checkCancellation: check)
                            let change = snapshot(target, favorites: .includeFavorites)
                            // 在归还数据库队列前投递，保持合并与随后收录的快照顺序。
                            DispatchQueue.main.async { onImport(change) }
                        }
                    }
                }
            }, reply: reply)
        }, onError: { error in DispatchQueue.main.async { reply(.failure(error)) } })
    }

    func drain(after captures: DispatchGroup, completion: @escaping @MainActor () -> Void) {
        captures.notify(queue: queue) { DispatchQueue.main.async { completion() } }
    }
}
