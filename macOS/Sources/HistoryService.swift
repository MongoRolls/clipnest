import AppKit

@MainActor
final class HistoryService {
    enum Change: Equatable { case state, history, all, ocr(affectsHistory: Bool, affectsFavorites: Bool) }
    typealias FailureHandler = ((Error) -> Void)?
    private struct Observer { weak var owner: AnyObject?; let change: (Change) -> Void }

    private var observers: [ObjectIdentifier: Observer] = [:]
    private let worker = StoreWorker(), clipboard: ClipboardAccess, capture: CaptureCoordinator, ocr: OCRCoordinator, report: ErrorReporter
    private let recoveryURL: URL?, shutdownTimeout: TimeInterval, pendingWork = DispatchGroup()
    private let copyPreparation = DispatchQueue(label: "com.clipnest.copy", qos: .userInitiated)
    private var pendingCopies = 0, operationBusy = false
    private var backupToken: CancellationToken?
    private enum LoadState {
        case idle, opening, ready
        case failed(Error, retry: () throws -> HistoryStore)
    }
    private var loadState = LoadState.idle
    private var stopped = false
    private var shutdownDeadline: DispatchWorkItem?, shutdownReplies: [() -> Void] = []

    private(set) var entries: [Entry] = [], favorites: [Entry] = [], favoriteIDs = Set<String>()
    private(set) var quitting = false
    var ready: Bool { if case .ready = loadState { return true }; return false }
    var loadFailure: Error? { if case .failed(let error, _) = loadState { return error }; return nil }
    var busy: Bool {
        switch loadState {
        case .idle, .opening: return true
        case .ready, .failed: return operationBusy || pendingCopies > 0
        }
    }
    var isIdle: Bool { ready && !busy && !quitting }
    var canClearHistory: Bool { isIdle && !entries.isEmpty }
    var canArchiveAfterFailure: Bool {
        !quitting && recoveryURL != nil && loadFailure.map(DatabaseRecovery.canArchive) == true
    }

    init(clipboard: ClipboardAccess, recoveryURL: URL? = nil, shutdownTimeout: TimeInterval = Tuning.shutdownTimeout, report: @escaping ErrorReporter) {
        (self.clipboard, self.report, self.recoveryURL, self.shutdownTimeout) = (clipboard, report, recoveryURL, shutdownTimeout)
        capture = CaptureCoordinator(clipboard: clipboard, worker: worker, pendingWork: pendingWork, report: report)
        ocr = OCRCoordinator(worker: worker, report: report)
        ocr.onSnapshot = { [weak self] s, affectsHistory in
            self?.publish(s, change: .ocr(affectsHistory: affectsHistory, affectsFavorites: s.favorites != nil))
        }
    }

    func observeChanges(owner: AnyObject, _ change: @escaping (Change) -> Void) { observers[ObjectIdentifier(owner)] = Observer(owner: owner, change: change) }
    func removeObserver(_ owner: AnyObject) { observers.removeValue(forKey: ObjectIdentifier(owner)) }

    private func notify(_ change: Change) {
        for key in Array(observers.keys) {
            if let o = observers[key], o.owner != nil { o.change(change) } else { observers.removeValue(forKey: key) }
        }
    }

    private func setBusy(_ v: Bool) { operationBusy = v; notify(.state) }
    private func fail(_ label: String, _ err: Error, _ onFailure: FailureHandler) { report(label, err); onFailure?(err) }

    private func publish(_ snap: StoreWorker.Snapshot, change: Change? = nil, clearBusy: Bool = false, after: () -> Void = {}) {
        entries = snap.entries
        if let (favs, ids) = snap.favorites { (favorites, favoriteIDs) = (favs, ids) }
        if clearBusy { setBusy(false) }
        after()
        notify(change ?? (snap.favorites == nil ? .history : .all))
        ocr.update(entries: entries, favorites: favorites)
    }

    func start(initialOpen: (() throws -> HistoryStore)? = nil, openStore: @escaping () throws -> HistoryStore) {
        guard !quitting else { return }
        switch loadState {
        case .opening, .ready: return
        case .idle, .failed: load(openStore, initialOpen: initialOpen)
        }
    }
    func retryLoad() {
        guard !quitting, case .failed(_, let retry) = loadState else { return }
        load(retry)
    }
    @discardableResult func archiveAndRestart() -> Bool {
        guard canArchiveAfterFailure, let url = recoveryURL, case .failed(_, let retry) = loadState else { return false }
        load(retry, archiveAt: url)
        return true
    }

    private func load(_ openStore: @escaping () throws -> HistoryStore, initialOpen: (() throws -> HistoryStore)? = nil, archiveAt url: URL? = nil) {
        loadState = .opening
        let locale = L10n.locale
        notify(.state)
        worker.open(initialOpen ?? openStore, archiveAt: url) { [self] res in
            switch res {
            case let .success((snap, warning)):
                loadState = .ready
                publish(snap) {
                    notify(.state)
                    if let warning { report(L("部分记录未加载"), warning) }
                }
                guard !quitting else { return }
                if locale != L10n.locale { reloadLocalizedSnapshot() }
                capture.start(available: { [weak self] in
                    guard let self else { return false }
                    return isIdle || (backupToken != nil && ready && !quitting)
                }, backingUp: { [weak self] in self?.backupToken != nil },
                   sleepChanged: { [weak self] in self?.ocr.setSleeping($0) },
                   publish: { [weak self] in self?.publish($0) })
            case .failure(let err):
                loadState = .failed(err, retry: openStore)
                if url == nil, locale != L10n.locale, !quitting { return retryLoad() }
                notify(.state)
                report(url == nil ? L("加载历史和收藏，原始数据已保留") : L("归档历史数据库"), err)
            }
        }
    }

    func reloadLocalizedSnapshot() {
        guard !quitting else { return }
        guard ready else { return retryLoad() }
        worker.run({ [worker] s in s.relocalize(); return worker.snapshot(s, favorites: .includeFavorites) }) { [self] in
            switch $0 {
            case .success(let snap): publish(snap)
            case .failure(let err): report(L("重新加载历史预览"), err)
            }
        }
    }

    func setHistoryLimit(_ value: Int, completion: @escaping (Result<Void, Error>) -> Void) {
        guard isIdle else { return completion(.failure(AppError(L("历史记录尚未就绪，请稍后再试。")))) }
        setBusy(true)
        worker.run({ [worker] s in try s.setHistoryLimit(value); return worker.snapshot(s, favorites: .historyOnly) }) { [self] in
            switch $0 {
            case .success(let snap): publish(snap, clearBusy: true) { completion(.success(())) }
            case .failure(let err): setBusy(false); completion(.failure(err))
            }
        }
    }

    @discardableResult
    func perform<T>(_ label: String, action: @escaping (HistoryStore, ClipboardAccess) throws -> T,
                    onFailure: FailureHandler = nil, completion: ((T) -> Void)? = nil) -> Bool {
        guard isIdle else { return false }
        setBusy(true)
        runAction(label, action: action, clearBusy: true, onFailure: onFailure, completion: completion)
        return true
    }

    private func runAction<T>(_ label: String, action: @escaping (HistoryStore, ClipboardAccess) throws -> T,
                              clearBusy: Bool, onFailure: FailureHandler, completion: ((T) -> Void)?) {
        worker.run({ [worker, clipboard] store in
            let before = store.favoritesVersion, outcome = Result { try action(store, clipboard) }
            // 动作可能已收录新内容才报错，仍发布真实数据库快照。
            return (worker.snapshot(store, favorites: .ifChanged(since: before)), outcome)
        }) { [self] res in
            switch res {
            case let .success((snap, outcome)):
                publish(snap, clearBusy: clearBusy) {
                    switch outcome {
                    case .success(let v): completion?(v)
                    case .failure(let err): fail(label, err, onFailure)
                    }
                }
            case .failure(let err):
                if clearBusy { setBusy(false) }
                fail(label, err, onFailure)
            }
        }
    }

    func copyEntry(_ entry: Entry, replacement: Payload?, promote: Bool, onFailure: FailureHandler = nil, completion: @escaping (Int) -> Void) {
        perform(promote ? L("复制记录") : L("提取图中文字"), action: { store, cb in
            let payload = try replacement ?? store.payload(for: entry.id)
            return try store.withRetainedRecord(entry.id) {
                let ver = try cb.write(payload, preservingChangesIn: store)
                cb.handledSequence = ver
                if promote {
                    do { try store.recordUse(of: entry) }
                    catch { throw AppError(L("内容已复制，但更新历史失败：%@", error.localizedDescription)) }
                }
                return ver
            }
        }, onFailure: onFailure, completion: completion)
    }

    @discardableResult
    func copyText(_ text: String, onFailure: FailureHandler = nil, completion: @escaping (Int) -> Void) -> Bool {
        perform(L("复制文字"), action: { store, clipboard in
            let version = try clipboard.write(.text(text), preservingChangesIn: store)
            clipboard.handledSequence = version
            return version
        }, onFailure: onFailure, completion: completion)
    }

    func copyAndSavePayload(_ prepare: @escaping @Sendable () throws -> Payload, label: String, saveToHistory: Bool = true,
                            onFailure: FailureHandler = nil, completion: (() -> Void)? = nil) {
        guard !quitting else { onFailure?(CancellationError()); return }
        pendingWork.enter()
        pendingCopies += 1
        notify(.state)
        func finished() {
            pendingCopies -= 1
            pendingWork.leave()
            notify(.state)
        }
        // 文本也经过同一准备队列，确保它不能越过先点击的大图。
        BackgroundWork.run(on: copyPreparation, prepare) { [self] result in
            do {
                let prepared = try result.get()
                guard ready else {
                    clipboard.handledSequence = try clipboard.write(prepared)
                    finished(); completion?()
                    return
                }
                runAction(label, action: { store, cb in
                    let save = saveToHistory && !cb.recordingPaused
                    cb.handledSequence = try cb.write(prepared, preservingChangesIn: save ? store : nil)
                    if save && !cb.recordingPaused { try store.save(prepared) }
                }, clearBusy: false, onFailure: { error in finished(); onFailure?(error) },
                   completion: { _ in finished(); completion?() })
            } catch {
                finished(); fail(label, error, onFailure)
            }
        }
    }

    func setTags(_ tags: [String], for id: String, onFailure: FailureHandler = nil, completion: @escaping ([String]) -> Void) {
        perform(L("编辑标签"), action: { store, _ in
            try store.setTags(tags, for: id)
        }, onFailure: onFailure, completion: completion)
    }

    func toggleFavorite(_ id: String, onFailure: FailureHandler = nil) {
        let removing = favoriteIDs.contains(id)
        perform(removing ? L("取消收藏") : L("收藏记录"), action: { store, _ in
            if removing { try store.removeFavorite(id) } else { try store.addFavorite(id) }
        }, onFailure: onFailure)
    }

    func favoritePin(sourceID: String?, prepare: @escaping @Sendable () throws -> Payload,
                     onFailure: @escaping (Error) -> Void, completion: @escaping (String) -> Void) {
        guard isIdle else { return }
        pendingWork.enter()
        let label = L("收藏到 ClipNest")
        func finish(_ result: Result<String, Error>) {
            pendingWork.leave()
            switch result {
            case .success(let id): completion(id)
            case .failure(let error): fail(label, error, onFailure)
            }
        }
        func prepareNew() {
            BackgroundWork.run(on: .global(qos: .userInitiated), prepare) { [self] result in
                switch result {
                case .failure(let error): finish(.failure(error))
                case .success(let payload):
                    runAction(label, action: { store, _ in
                        let id = try store.save(payload).id
                        try store.addFavorite(id)
                        return id
                    }, clearBusy: false, onFailure: { error in
                        self.pendingWork.leave()
                        onFailure(error)
                    }, completion: { finish(.success($0)) })
                }
            }
        }
        guard let sourceID else { return prepareNew() }
        worker.run({ [worker] store -> StoreWorker.Snapshot? in
            guard store.cachedEntry(sourceID) != nil else { return nil }
            try store.addFavorite(sourceID)
            return worker.snapshot(store, favorites: .includeFavorites)
        }) { [self] result in
            switch result {
            case .success(let snap?):
                publish(snap); finish(.success(sourceID))
            case .success(nil): prepareNew()
            case .failure(let error): finish(.failure(error))
            }
        }
    }

    func deleteForUndo(_ id: String, fromFavorites: Bool, onFailure: FailureHandler = nil, completion: @escaping (HistoryStore.DeletedEntry) -> Void) {
        perform(fromFavorites ? L("取消收藏") : L("删除记录"), action: { store, _ in
            try store.deleteForUndo(id, fromFavorites: fromFavorites)
        }, onFailure: onFailure) { if let deleted = $0 { completion(deleted) } }
    }

    func restoreDeleted(_ deleted: HistoryStore.DeletedEntry, onFailure: FailureHandler = nil, completion: @escaping (Bool) -> Void) {
        perform(L("撤销删除"), action: { s, _ in try s.restore(deleted) }, onFailure: onFailure, completion: completion)
    }

    func moveFavorite(_ id: String, relativeTo neighbor: String, insertAfter: Bool, onFailure: FailureHandler = nil) {
        perform(L("调整收藏顺序"), action: { s, _ in try s.moveFavorite(id, relativeTo: neighbor, insertAfter: insertAfter) }, onFailure: onFailure)
    }

    func clearHistory(onFailure: FailureHandler = nil) {
        let current = clipboard.pasteboard.changeCount
        perform(L("清空历史"), action: { s, cb in try s.clear(); cb.handledSequence = current }, onFailure: onFailure)
    }

    func discardDeleted(_ deleted: HistoryStore.DeletedEntry) {
        guard !stopped else { return }
        worker.run({ try $0.discardDeleted(deleted) }) { [report] in if case .failure(let e) = $0 { report(L("清理已淘汰记录"), e) } }
    }

    @discardableResult
    func transferBackup(_ operation: BackupOperation, at url: URL, password: String, token: CancellationToken,
                        completion: @escaping BackgroundWork.Reply<BackupPreferences?>) -> Bool {
        guard isIdle, backupToken == nil else { return false }
        backupToken = token
        pendingWork.enter()
        worker.transferBackup(operation, at: url, password: password, token: token, onImport: { [self] in publish($0) }) { [self] result in
            backupToken = nil
            if case .failure(let error) = result, !(error is CancellationError) {
                switch operation {
                case .export: report(L("正在导出备份…"), error)
                case .import: report(L("正在导入备份…"), error)
                }
            }
            completion(result)
            pendingWork.leave()
        }
        return true
    }

    func readClipboardForPin() throws -> ClipboardAccess.PinContent? { try clipboard.readForPin() }
    func readPayload(for id: String, completion: @escaping (Result<Payload, Error>) -> Void) { worker.run({ try $0.payload(for: id) }, reply: completion) }
    func previewImage(for id: String, completion: @escaping (Result<CGImage, Error>) -> Void) { worker.preview(id, reply: completion) }
    func setAutoOCREnabled(_ enabled: Bool) { ocr.setAutomatic(enabled) }
    var usesGeneralPasteboard: Bool { clipboard.pasteboard.name == NSPasteboard.general.name }
    func ownsClipboard(sequence: Int) -> Bool { clipboard.ownsGeneralPasteboard(sequence: sequence) }
    func updateCapturePolicy(paused: Bool, ignoredBundleIDs: Set<String>, ignoreRemote: Bool = false) {
        capture.monitor.setPolicy(paused: paused, ignored: ignoredBundleIDs, ignoreRemote: ignoreRemote)
    }
    func observeClipboardSource(frontmostSystemBundleID: String?) { capture.monitor.observeSource(frontmostSystemBundleID: frontmostSystemBundleID) }
    func skipCurrentClipboardOnLaunch() { clipboard.handledSequence = clipboard.pasteboard.changeCount }

    func recognizeStandaloneImage(_ image: CGImage, cancellation: CancellationToken = CancellationToken(),
                                  completion: @escaping @MainActor (Result<String, Error>) -> Void) {
        BackgroundWork.run(on: .global(qos: .userInitiated), {
            try ImageOCR.recognize(cgImage: image, maxPixelSize: Tuning.manualOCRMaxPixelSize, cancellation: cancellation)
        }, reply: completion)
    }

    var ocrImageProgress: (indexed: Int, total: Int) {
        var seen = Set<String>(), indexed = 0
        func scan(_ list: [Entry]) {
            for e in list { if case .image = e.content, seen.insert(e.id).inserted, e.ocrText != nil { indexed += 1 } }
        }
        scan(entries); scan(favorites)
        return (indexed, seen.count)
    }

    func recognizeImageText(for id: String, completion: @escaping (Result<String, Error>) -> Void) {
        guard !quitting, !capture.monitor.sleeping else { return completion(.failure(CancellationError())) }
        guard let e = entries.first(where: { $0.id == id }) ?? favorites.first(where: { $0.id == id }),
              case .image = e.content else { return completion(.failure(AppError(L("所选记录没有图片。")))) }
        if let text = e.ocrText { return completion(.success(text)) }
        ocr.request(id, completion: completion)
    }

    func invalidatePolling() { quitting = true; backupToken?.cancel(); capture.monitor.stop(); ocr.stop() }

    func stop(completion: @escaping () -> Void) {
        guard !stopped else { return completion() }
        shutdownReplies.append(completion)
        guard shutdownDeadline == nil else { return }
        let deadline = DispatchWorkItem { [weak self] in self?.finishStop(timedOut: true) }
        shutdownDeadline = deadline
        invalidatePolling()
        DispatchQueue.main.asyncAfter(deadline: .now() + shutdownTimeout, execute: deadline)
        worker.drain(after: pendingWork) { [self] in finishStop(timedOut: false) }
    }

    private func finishStop(timedOut: Bool) {
        guard !stopped else { return }
        stopped = true
        capture.finishStop()
        shutdownDeadline?.cancel()
        shutdownDeadline = nil
        if timedOut { report(L("等待历史数据库退出"), AppError(L("等待历史数据库退出超时。"), code: .database)) }
        let replies = shutdownReplies; shutdownReplies.removeAll()
        replies.forEach { $0() }
    }
}
