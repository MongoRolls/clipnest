import AppKit

@MainActor
final class CaptureMonitor {
    private let clipboard: ClipboardAccess, report: ErrorReporter
    private var observers: [NSObjectProtocol] = [], timer: Timer?, pollAction: ((Bool) -> Void)?
    private var paused = false, denied = false, capturing = false, attempts = 0, observedSeq: Int?, polledSeq: Int?
    private(set) var sleeping = false
    private static var frontmost: String? { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }

    init(clipboard: ClipboardAccess, report: @escaping ErrorReporter) {
        (self.clipboard, self.report) = (clipboard, report)
        clipboard.updateFrontmostApplication(Self.frontmost)
    }

    func observeSource(frontmostSystemBundleID: String?) {
        clipboard.observeSource(frontmostSystemBundleID, sequence: clipboard.pasteboard.changeCount)
    }

    func setPolicy(paused: Bool, ignored: Set<String>, ignoreRemote: Bool) {
        let wasPaused = self.paused
        self.paused = paused
        clipboard.updateCapturePolicy(paused: paused, ignoredBundleIDs: ignored, frontmostBundleID: Self.frontmost, ignoreRemote: ignoreRemote)
        if paused { setTimer(nil); attempts = 0; return }
        if wasPaused {
            // 恢复记录时同步当前剪贴板版本，跳过暂停期间复制的内容。
            let seq = clipboard.pasteboard.changeCount
            (observedSeq, polledSeq, attempts) = (seq, seq, 0)
        }
        if !observers.isEmpty, !sleeping, let pollAction {
            setTimer(pollAction)
            if wasPaused { pollAction(true) }
        }
    }

    func start(available: @escaping () -> Bool, capture: @escaping (Bool) -> Void, sleepChanged: @escaping (Bool) -> Void) {
        guard observers.isEmpty else { return }
        let poll: (Bool) -> Void = { [weak self] in self?.poll(available: available, capture: capture, checkPermission: $0) }
        pollAction = poll
        let nc = NSWorkspace.shared.notificationCenter
        let names = [
            NSWorkspace.didDeactivateApplicationNotification, NSWorkspace.didActivateApplicationNotification, NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification, NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification
        ]
        observers = names.map { name in
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, !self.observers.isEmpty else { return }
                    switch name {
                    case NSWorkspace.didDeactivateApplicationNotification:
                        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                        if let id = app?.bundleIdentifier { self.observeSource(frontmostSystemBundleID: id) }
                    case NSWorkspace.didActivateApplicationNotification:
                        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                        self.clipboard.updateFrontmostApplication(app?.bundleIdentifier ?? Self.frontmost)
                        if !self.sleeping && !self.paused { poll(true) }
                    case NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification:
                        self.sleeping = true; self.setTimer(nil); sleepChanged(true)
                    default:
                        self.sleeping = false
                        if !self.paused { self.setTimer(poll); poll(true) }
                        sleepChanged(false)
                    }
                }
            }
        }
        if !paused { setTimer(poll); poll(true) }
    }

    private func setTimer(_ poll: (@MainActor (Bool) -> Void)?) {
        guard let poll else { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: Tuning.pollInterval, repeats: true) { _ in MainActor.assumeIsolated { poll(false) } }
        t.tolerance = t.timeInterval * 0.25
        timer = t
    }

    private func poll(available: () -> Bool, capture: (Bool) -> Void, checkPermission: Bool) {
        guard !observers.isEmpty, !paused else { return }
        let seq = clipboard.pasteboard.changeCount
        if !denied && !checkPermission && observedSeq == seq && polledSeq == seq && attempts == 0 { return }
        let permission = SystemAccess.clipboardStatus(for: clipboard.pasteboard)
        let deniedNow = permission == .denied
        if deniedNow != denied {
            denied = deniedNow
            if denied { report(L("记录剪贴板"), AppError(L("无法读取剪贴板"))) } else { polledSeq = nil }
        }
        guard !denied else { return }
        if observedSeq != seq { observedSeq = seq; clipboard.observeSource(Self.frontmost, sequence: seq) }
        if clipboard.shouldSkipCapture(for: seq) { polledSeq = seq; attempts = 0; return }
        guard available(), !capturing else { return }
        if polledSeq != seq {
            polledSeq = seq
            attempts = permission == .ask ? 1 : Tuning.pollAttempts
        }
        guard attempts > 0 else { return }
        let first = permission == .ask || attempts == Tuning.pollAttempts
        attempts -= 1; capturing = true
        capture(first)
    }

    func finished(_ result: Result<Int?, Error>, firstAttempt: Bool) {
        capturing = false
        switch result {
        case .success(let handled): (polledSeq, attempts) = (handled, 0)
        case .failure(let err): if firstAttempt { report(L("记录剪贴板"), err) }
        }
    }

    func queued(sequence: Int) -> Int {
        let remaining = attempts
        (capturing, polledSeq, attempts) = (false, sequence, 0)
        return remaining
    }

    func queuedSaveFailed(_ error: Error, sequence: Int, remaining: Int, firstAttempt: Bool) {
        if firstAttempt { report(L("记录剪贴板"), error) }
        if polledSeq == sequence && clipboard.pasteboard.changeCount == sequence { attempts = remaining }
    }

    func stop() {
        setTimer(nil); pollAction = nil
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
    }
}
