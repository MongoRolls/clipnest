import Foundation
import IOKit.pwr_mgt

/// 由应用持有，关闭设置窗口或切换语言时继续计时。
@MainActor
final class KeepAwakeController {
    private let report: ErrorReporter
    private var assertions: [IOPMAssertionID] = []
    private var expiry: Task<Void, Never>?
    private(set) var session = KeepAwakeSession()
    private(set) var errorCode: IOReturn?
    var onChange: (() -> Void)?
    var canStop: Bool { !assertions.isEmpty }

    init(report: @escaping ErrorReporter) { self.report = report }

    func select(mode: KeepAwakeSession.Mode, limit: KeepAwakeSession.Limit) {
        guard !canStop else { return }
        session.select(mode: mode, limit: limit)
        errorCode = nil
        onChange?()
    }

    func start() {
        guard !canStop else { return }
        errorCode = nil
        let start = ContinuousClock.now
        for type in session.mode.assertionTypes {
            var id = IOPMAssertionID()
            // 到期由系统先关闭断言，应用再释放 ID。主线程繁忙也不会延长常亮。
            let code = IOPMAssertionCreateWithDescription(type as CFString, "ClipNest Keep Awake" as CFString,
                                                          nil, nil, nil, session.limit.timeout, nil, &id)
            guard code == kIOReturnSuccess else {
                errorCode = code
                report(L("开始常亮"), NSError(domain: "IOKit", code: Int(code)))
                releaseAssertions()
                onChange?()
                return
            }
            assertions.append(id)
        }
        session.start(at: start)
        if let deadline = session.deadline {
            expiry = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch is CancellationError { return }
                catch { self?.report(L("常亮计时"), error) }
                guard !Task.isCancelled else { return }
                self?.stop()
            }
        }
        onChange?()
    }

    func stop() {
        guard canStop else { return }
        errorCode = nil
        releaseAssertions()
        if !canStop {
            expiry?.cancel()
            expiry = nil
            session.stop()
        }
        onChange?()
    }

    private func releaseAssertions() {
        // 组合模式创建到一半失败时也要释放已申请的部分。释放失败则保留 ID，允许重试。
        assertions = assertions.filter { id in
            let code = IOPMAssertionRelease(id)
            guard code != kIOReturnSuccess else { return false }
            report(L("停止常亮"), NSError(domain: "IOKit", code: Int(code)))
            // 系统已找不到的 ID 无法再释放，记下诊断后允许下次开启。
            guard code != kIOReturnNotFound else { return false }
            errorCode = code
            return true
        }
    }
}
