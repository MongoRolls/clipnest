import XCTest
@testable import ClipNestCore

final class OCRSchedulerTests: XCTestCase {
    private func start(_ actions: [OCRScheduler.Action], file: StaticString = #filePath, line: UInt = #line) throws -> OCRScheduler.Job {
        let job: OCRScheduler.Job? = if case .start(let item) = actions.first { item } else { nil }
        return try XCTUnwrap(job, file: file, line: line)
    }

    func testManualJoiningBackgroundSurvivesDisable() throws {
        var scheduler = OCRScheduler()
        let job = try start(scheduler.receive(.candidates(["first", "second"])))
        XCTAssertFalse(job.manual)
        for event: OCRScheduler.Event in [.manual(job.id), .manual(job.id), .automatic(false)] {
            XCTAssertEqual(scheduler.receive(event), [])
        }
        XCTAssertEqual(scheduler.receive(.finished(job, failed: false)), [.deliver(job.id)])
    }

    func testNextJobCanBeCancelledByPreviousCallback() throws {
        var scheduler = OCRScheduler()
        let first = try start(scheduler.receive(.manual("manual")))
        XCTAssertEqual(scheduler.receive(.candidates(["background"])), [])
        let actions = scheduler.receive(.finished(first, failed: false))
        let next = try start(actions)
        XCTAssertEqual(actions, [.start(next), .deliver(first.id)])
        XCTAssertEqual(next.id, "background")
        XCTAssertEqual(scheduler.receive(.automatic(false)), [.cancelActive])
        XCTAssertEqual(scheduler.receive(.finished(next, failed: true)), [])
    }

    func testPreemptionFailureRetryAndStop() throws {
        var scheduler = OCRScheduler()
        let background = try start(scheduler.receive(.candidates(["background"])))
        XCTAssertEqual(scheduler.receive(.manual("manual")), [.cancelActive])
        let manual = try start(scheduler.receive(.finished(background, failed: true)))
        XCTAssertTrue(manual.manual)
        let retry = try start(scheduler.receive(.finished(manual, failed: false)))
        XCTAssertEqual(retry.id, background.id)
        XCTAssertEqual(scheduler.receive(.finished(retry, failed: true)), [.deliver(retry.id)])
        XCTAssertEqual(scheduler.receive(.candidates([retry.id])), [])
        let explicit = try start(scheduler.receive(.manual(retry.id)))
        XCTAssertEqual(scheduler.receive(.stop), [.cancelActive, .cancelWaiting])
        for event: OCRScheduler.Event in [.finished(explicit, failed: false), .wake, .candidates(["later"])] {
            XCTAssertEqual(scheduler.receive(event), [])
        }
    }

    func testWakeRetriesOnlyUnfinishedWork() throws {
        var scheduler = OCRScheduler()
        let first = try start(scheduler.receive(.candidates(["image"])))
        XCTAssertEqual(scheduler.receive(.sleep), [.cancelActive, .cancelWaiting])
        for event: OCRScheduler.Event in [.finished(first, failed: true), .candidates(["image"])] {
            XCTAssertEqual(scheduler.receive(event), [])
        }
        let resumed = try start(scheduler.receive(.wake))
        XCTAssertEqual(resumed.id, first.id)
        XCTAssertNotEqual(resumed, first)
        XCTAssertEqual(scheduler.receive(.finished(first, failed: true)), [])
        XCTAssertEqual(scheduler.receive(.finished(resumed, failed: false)), [.deliver(resumed.id)])
    }

    func testFailuresPrunedWhenEvictedFromCandidates() throws {
        var scheduler = OCRScheduler()
        let jobA = try start(scheduler.receive(.candidates(["a", "b"])))
        XCTAssertEqual(jobA.id, "a")
        let jobB = try start(scheduler.receive(.finished(jobA, failed: true)))
        XCTAssertEqual(jobB.id, "b")
        XCTAssertEqual(scheduler.receive(.finished(jobB, failed: false)), [.deliver("b")])
        // 仍在候选列表中的失败 ID 继续跳过；移出候选列表后自动从 failures 清除。
        XCTAssertEqual(scheduler.receive(.candidates(["a"])), [])
        let jobC = try start(scheduler.receive(.candidates(["c"])))
        XCTAssertEqual(scheduler.receive(.finished(jobC, failed: false)), [.deliver("c")])
        XCTAssertEqual(try start(scheduler.receive(.candidates(["a"]))).id, "a")
    }
}
