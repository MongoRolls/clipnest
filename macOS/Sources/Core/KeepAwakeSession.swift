import Foundation
import IOKit.pwr_mgt

package struct KeepAwakeSession {
    package enum Mode: CaseIterable {
        case both, tasks, screen

        package var assertionTypes: [String] {
            switch self {
            case .both: [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep]
            case .tasks: [kIOPMAssertPreventUserIdleSystemSleep]
            case .screen: [kIOPMAssertPreventUserIdleDisplaySleep]
            }
        }
    }

    package enum Limit: Int, CaseIterable {
        case oneHour = 1, twoHours = 2, fourHours = 4, eightHours = 8, twelveHours = 12, unlimited = 0
        // IOKit 用 0 表示不设超时。
        package var timeout: TimeInterval { TimeInterval(rawValue * 3600) }
    }

    package private(set) var mode: Mode = .both
    package private(set) var limit: Limit = .fourHours
    private var startedAt: ContinuousClock.Instant?
    package var running: Bool { startedAt != nil }

    package init() {}

    package mutating func select(mode: Mode, limit: Limit) {
        guard !running else { return }
        (self.mode, self.limit) = (mode, limit)
    }

    package mutating func start(at now: ContinuousClock.Instant = .now) {
        if !running { startedAt = now }
    }

    package mutating func stop() { startedAt = nil }

    // 连续时钟包含睡眠时间，手动调整系统时钟也不会改变本次时长。
    package var deadline: ContinuousClock.Instant? {
        limit == .unlimited ? nil : startedAt?.advanced(by: .seconds(limit.timeout))
    }

    package func remainingSeconds(at now: ContinuousClock.Instant = .now) -> Int? {
        guard let deadline else { return nil }
        guard now < deadline else { return 0 }
        let left = now.duration(to: deadline).components
        return Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0)
    }
}
