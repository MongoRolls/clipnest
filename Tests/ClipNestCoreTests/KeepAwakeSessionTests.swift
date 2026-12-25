import XCTest
@testable import ClipNestCore

final class KeepAwakeSessionTests: XCTestCase {
    func testInitiallyOffAndModeRequests() {
        let session = KeepAwakeSession()
        XCTAssertFalse(session.running)
        XCTAssertNil(session.deadline)
        XCTAssertNil(session.remainingSeconds())
        XCTAssertEqual(session.mode, .both)
        XCTAssertEqual(session.limit, .fourHours)
        XCTAssertEqual(session.mode.assertionTypes, ["PreventUserIdleSystemSleep", "PreventUserIdleDisplaySleep"])
        XCTAssertEqual(KeepAwakeSession.Mode.tasks.assertionTypes, ["PreventUserIdleSystemSleep"])
        XCTAssertEqual(KeepAwakeSession.Mode.screen.assertionTypes, ["PreventUserIdleDisplaySleep"])
    }

    func testTimeLimitsAndCountdownRounding() {
        let start = ContinuousClock.now
        let limits = KeepAwakeSession.Limit.allCases
        XCTAssertEqual(limits.map(\.timeout), [3600, 7200, 14400, 28800, 43200, 0])
        for limit in limits where limit != .unlimited {
            var session = KeepAwakeSession()
            session.select(mode: .tasks, limit: limit)
            session.start(at: start)
            let end = start.advanced(by: .seconds(limit.rawValue * 3600))
            XCTAssertEqual(session.deadline, end)
            XCTAssertEqual(session.remainingSeconds(at: start), limit.rawValue * 3600)
            XCTAssertEqual(session.remainingSeconds(at: end.advanced(by: .milliseconds(-1))), 1)
            XCTAssertEqual(session.remainingSeconds(at: end), 0)
            XCTAssertEqual(session.remainingSeconds(at: end.advanced(by: .seconds(300))), 0)
        }
    }

    func testUnlimitedHasNoDeadlineUntilStopped() {
        var session = KeepAwakeSession()
        session.select(mode: .screen, limit: .unlimited)
        session.start()
        XCTAssertTrue(session.running)
        XCTAssertNil(session.deadline)
        XCTAssertNil(session.remainingSeconds())
        session.stop()
        XCTAssertFalse(session.running)
        XCTAssertEqual(session.mode, .screen)
        XCTAssertEqual(session.limit, .unlimited)
    }

    func testOnlyRestartingCanChangeModeAndDeadline() {
        let start = ContinuousClock.now, later = start.advanced(by: .seconds(60))
        var session = KeepAwakeSession()
        session.start(at: start)
        session.select(mode: .tasks, limit: .oneHour)
        session.start(at: later)
        XCTAssertEqual(session.mode, .both)
        XCTAssertEqual(session.remainingSeconds(at: later), 4 * 3600 - 60)
        session.stop()
        XCTAssertNil(session.deadline)
        session.select(mode: .tasks, limit: .oneHour)
        session.start(at: later)
        XCTAssertEqual(session.mode, .tasks)
        XCTAssertEqual(session.remainingSeconds(at: later), 3600)
    }
}
