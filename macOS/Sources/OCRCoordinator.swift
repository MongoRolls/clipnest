import Foundation

@MainActor
final class OCRCoordinator {
    private let worker: StoreWorker, report: ErrorReporter, queue = DispatchQueue(label: "com.clipnest.ocr", qos: .utility)
    private var scheduler = OCRScheduler(), token: CancellationToken?, waiting: [String: [(Result<String, Error>) -> Void]] = [:]
    private var listed = Set<String>(), lastCandidates: [String] = [], lastBackgroundFinish: TimeInterval?
    var onSnapshot: ((StoreWorker.Snapshot, Bool) -> Void)?

    init(worker: StoreWorker, report: @escaping ErrorReporter) { (self.worker, self.report) = (worker, report) }

    func update(entries: [Entry], favorites: [Entry]) {
        listed.removeAll(keepingCapacity: true)
        var ids: [String] = []
        // 仅将图片条目纳入去重集合与待识别队列，跳过占绝大多数的文本/文件哈希开销。
        func scan(_ list: [Entry]) {
            for e in list { if case .image = e.content, listed.insert(e.id).inserted, e.ocrText == nil { ids.append(e.id) } }
        }
        scan(entries); scan(favorites)
        guard ids != lastCandidates else { return }
        lastCandidates = ids
        send(.candidates(ids))
    }

    func request(_ id: String, completion: @escaping (Result<String, Error>) -> Void) { waiting[id, default: []].append(completion); send(.manual(id)) }
    func setAutomatic(_ enabled: Bool) { send(.automatic(enabled)) }
    func setSleeping(_ value: Bool) { send(value ? .sleep : .wake) }
    func stop() { send(.stop) }

    private func send(_ event: OCRScheduler.Event, result: Result<String, Error>? = nil, indexError: Error? = nil) {
        for action in scheduler.receive(event) {
            switch action {
            case .start(let job): start(job)
            case .cancelActive: token?.cancel()
            case .cancelWaiting:
                let cancelled = waiting; waiting.removeAll()
                cancelled.values.forEach { $0.forEach { $0(.failure(CancellationError())) } }
            case .deliver(let id):
                guard let result else { preconditionFailure("完成识别时缺少结果") }
                let callbacks = waiting.removeValue(forKey: id) ?? []
                if let indexError, listed.contains(id) { report(L("保存图中文字索引"), indexError) }
                else if case .failure(let err) = result, callbacks.isEmpty, listed.contains(id) { report(L("识别图片文字"), err) }
                callbacks.forEach { $0(result) }
            }
        }
    }

    private func finish(_ job: OCRScheduler.Job, result: Result<String, Error>, indexError: Error? = nil) {
        token = nil
        var cancelled = false, failed = indexError != nil
        if case .failure(let err) = result { failed = true; cancelled = err is CancellationError }
        if !job.manual && !cancelled { lastBackgroundFinish = ProcessInfo.processInfo.systemUptime }
        send(.finished(job, failed: failed && listed.contains(job.id)), result: result, indexError: indexError)
    }

    private func pacingDelay(for job: OCRScheduler.Job) -> TimeInterval {
        // 手动提取与空闲后首张后台图片零延迟；连续后台批处理按热状态与低电量轻度让步。
        let info = ProcessInfo.processInfo
        guard !job.manual, let last = lastBackgroundFinish, info.systemUptime - last < 2 else { return 0 }
        switch info.thermalState {
        case .serious, .critical: return 1.0
        case .fair: return 0.35
        default: return info.isLowPowerModeEnabled ? 0.35 : 0.08
        }
    }

    private func start(_ job: OCRScheduler.Job) {
        let token = CancellationToken()
        self.token = token
        let delay = pacingDelay(for: job)
        guard delay > 0 else { return runJob(job, token: token) }
        let work = DispatchWorkItem { [weak self, weak token] in
            // 先断开取消回调再执行，避免延迟期间协调器释放形成 token↔work 引用环。
            token?.setHandler(nil)
            MainActor.assumeIsolated {
                guard let self, let token, self.token === token else { return }
                self.runJob(job, token: token)
            }
        }
        token.setHandler { [weak self, weak token] in
            work.cancel()
            DispatchQueue.main.async {
                guard let self, let token, self.token === token else { return }
                self.finish(job, result: .failure(CancellationError()))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func runJob(_ job: OCRScheduler.Job, token: CancellationToken) {
        token.setHandler(nil)
        guard !token.isCancelled else { return finish(job, result: .failure(CancellationError())) }
        let reply: (Result<String, Error>, Error?, (StoreWorker.Snapshot, Bool)?) -> Void = { res, idxErr, snap in
            DispatchQueue.main.async {
                if let (s, affectsHistory) = snap { self.onSnapshot?(s, affectsHistory) }
                self.finish(job, result: res, indexError: idxErr)
            }
        }
        worker.onQueue({ [worker, queue] store in
            guard !token.isCancelled else { throw CancellationError() }
            guard let entry = store.cachedEntry(job.id) else { throw AppError(L("记录已不存在。")) }
            if let cached = entry.ocrText { return reply(.success(cached), nil, nil) }
            guard case let .image(png, w, h) = try store.payload(for: job.id) else { throw AppError(L("所选记录没有图片。")) }
            // 后台建索引走 .background 低优先级调度至能效核，手动提取走 .userInitiated。
            queue.async(qos: job.manual ? .userInitiated : .background, flags: .enforceQoS) {
                do {
                    let maxPx = job.manual ? Tuning.manualOCRMaxPixelSize : Tuning.backgroundOCRMaxPixelSize
                    let text = try autoreleasepool { try ImageOCR.recognize(pngData: png, expectedSize: (w, h), maxPixelSize: maxPx, cancellation: token) }
                    worker.onQueue({ store in
                        guard !token.isCancelled else { throw CancellationError() }
                        let change = try store.saveOCRText(text, for: job.id)
                        guard let saved = store.cachedEntry(job.id)?.ocrText else { throw AppError(L("记录已不存在。")) }
                        guard change.updated else { return reply(.success(saved), nil, nil) }
                        let snapshot = worker.snapshot(store, favorites: change.affectsFavorites ? .includeFavorites : .historyOnly)
                        reply(.success(saved), nil, (snapshot, store.containsInHistory(job.id)))
                    }, onError: { err in
                        if let e = err as? AppError, e.code == .ocrIndexCapacity { reply(.success(text), e, nil) }
                        else { reply(.failure(err), nil, nil) }
                    })
                } catch { reply(.failure(error), nil, nil) }
            }
        }, onError: { reply(.failure($0), nil, nil) })
    }
}
