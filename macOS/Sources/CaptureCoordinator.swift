import Foundation

/// 轮询由 CaptureMonitor 驱动。一次收录从异步读取开始，直到快照发布和淘汰记录清理结束。
@MainActor
final class CaptureCoordinator {
    let monitor: CaptureMonitor
    private let clipboard: ClipboardAccess, worker: StoreWorker, pendingWork: DispatchGroup, report: ErrorReporter
    private var stopped = false

    init(clipboard: ClipboardAccess, worker: StoreWorker, pendingWork: DispatchGroup, report: @escaping ErrorReporter) {
        self.clipboard = clipboard
        self.worker = worker
        self.pendingWork = pendingWork
        self.report = report
        monitor = CaptureMonitor(clipboard: clipboard, report: report)
    }

    func start(available: @escaping () -> Bool, backingUp: @escaping () -> Bool,
               sleepChanged: @escaping (Bool) -> Void, publish: @escaping (StoreWorker.Snapshot) -> Void) {
        monitor.start(available: available, capture: { [weak self] first in
            self?.read(firstAttempt: first, backingUp: backingUp, publish: publish)
        }, sleepChanged: sleepChanged)
    }

    // 停止轮询后仍允许已开始的读取完成，退出超时后不再提交迟到的读取结果。
    func finishStop() { stopped = true }

    private func read(firstAttempt: Bool, backingUp: @escaping () -> Bool, publish: @escaping (StoreWorker.Snapshot) -> Void) {
        pendingWork.enter()
        // 通用剪贴板可能等待其他设备传输，读取期间让数据库继续服务复制和搜索。
        BackgroundWork.run(on: .global(qos: .utility), { [clipboard] in try clipboard.readChange(allowRemote: true) }) { [self] result in
            defer { pendingWork.leave() }
            do {
                guard let change = try result.get(), !stopped else {
                    return monitor.finished(.success(clipboard.handledSequence), firstAttempt: firstAttempt)
                }
                guard backingUp() else { return save(.immediate(change), firstAttempt: firstAttempt, publish: publish) }
                guard clipboard.reserveCapture(change) else {
                    let seen = clipboard.pasteboard.changeCount == change.sequence ? change.sequence : clipboard.handledSequence
                    return monitor.finished(.success(seen), firstAttempt: firstAttempt)
                }
                let remaining = monitor.queued(sequence: change.sequence)
                save(.queued(sequence: change.sequence, remaining: remaining), firstAttempt: firstAttempt, publish: publish)
            } catch {
                monitor.finished(.failure(error), firstAttempt: firstAttempt)
            }
        }
    }

    // 排队时仅持有版本号，回填可能提前消费该版本并释放大图。
    private enum Request {
        case immediate(ClipboardAccess.Change)
        case queued(sequence: Int, remaining: Int)

        func persist(in store: HistoryStore, clipboard: ClipboardAccess, worker: StoreWorker) throws -> Outcome {
            let change: ClipboardAccess.Change, reserved: Bool
            switch self {
            case .immediate(let value): (change, reserved) = (value, false)
            case .queued(let sequence, _):
                guard let value = clipboard.queuedCapture(sequence) else {
                    return Outcome(handled: clipboard.handledSequence, snapshot: nil, evictedID: nil)
                }
                (change, reserved) = (value, true)
            }
            let tail = store.retainCaptureTail(), before = store.favoritesVersion
            let saved: Bool
            do {
                saved = try clipboard.save(change, in: store, reserved: reserved)
            } catch let original {
                if let tail {
                    do { try store.releaseCaptureTail(tail) }
                    catch { throw AppError(L("%@；清理历史失败：%@", original.localizedDescription, error.localizedDescription)) }
                }
                throw original
            }
            let evicted = tail.flatMap { store.containsInHistory($0) ? nil : $0 }
            if let tail, evicted == nil { try store.releaseCaptureTail(tail) }
            let snapshot = saved ? worker.snapshot(store, favorites: .ifChanged(since: before)) : nil
            return Outcome(handled: clipboard.handledSequence, snapshot: snapshot, evictedID: evicted)
        }
    }

    private struct Outcome {
        let handled: Int?
        let snapshot: StoreWorker.Snapshot?
        let evictedID: String?
    }

    private func save(_ request: Request, firstAttempt: Bool, publish: @escaping (StoreWorker.Snapshot) -> Void) {
        pendingWork.enter()
        worker.run({ [worker, clipboard] in try request.persist(in: $0, clipboard: clipboard, worker: worker) }) { [self] result in
            defer { pendingWork.leave() }
            switch result {
            case .failure(let error):
                switch request {
                case .immediate: monitor.finished(.failure(error), firstAttempt: firstAttempt)
                case let .queued(sequence, remaining):
                    clipboard.releaseCapture(sequence)
                    monitor.queuedSaveFailed(error, sequence: sequence, remaining: remaining, firstAttempt: firstAttempt)
                }
            case .success(let outcome):
                if case .immediate = request { monitor.finished(.success(outcome.handled), firstAttempt: firstAttempt) }
                if let snapshot = outcome.snapshot { publish(snapshot) }
                // 发布前面板仍可能复制旧列表的末项，等发布后再入队清理。
                if let id = outcome.evictedID { release(id) }
            }
        }
    }

    private func release(_ id: String) {
        pendingWork.enter()
        worker.run({ try $0.releaseCaptureTail(id) }) { [self] result in
            defer { pendingWork.leave() }
            if case .failure(let error) = result { report(L("清理已淘汰记录"), error) }
        }
    }
}
