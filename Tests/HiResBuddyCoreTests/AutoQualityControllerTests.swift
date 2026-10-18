import XCTest
@testable import HiResBuddyCore
import LDACEncoder

final class AutoQualityControllerTests: XCTestCase {
    private var t: TimeInterval = 0

    private func controller(start: LDACQuality = .hq) -> AutoQualityController {
        AutoQualityController(now: { [unowned self] in t }, start: start)
    }

    /// Feeds one sample every 100 ms for `seconds`; returns every switch with its time.
    @discardableResult
    private func feed(_ c: AutoQualityController, for seconds: TimeInterval, backlog: Int, errors: Int = 0,
                      queued: Double = 0.25)
        -> [(TimeInterval, LDACQuality)] {
        var switches: [(TimeInterval, LDACQuality)] = []
        let end = t + seconds
        while t < end - 1e-9 {
            t += 0.1
            if let q = c.observe(LinkSample(backlogBytes: backlog, writeErrors: errors, queuedSeconds: queued, at: t)) { switches.append((t, q)) }
        }
        return switches
    }

    func testAutoStepsDownOnSustainedBacklog() {
        let c = controller()
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 20_000, writeErrors: 0, at: 0.1)))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 20_000, writeErrors: 0, at: 0.9)))
        XCTAssertEqual(c.observe(LinkSample(backlogBytes: 20_000, writeErrors: 0, at: 1.8)), .sq, "3 samples > 16 384 within 2 s")
        XCTAssertEqual(c.current, .sq)
    }

    func testIsolatedBacklogSpikesDoNotStepDown() {
        let c = controller()
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 20_000, writeErrors: 0, at: 0)))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 20_000, writeErrors: 0, at: 1.5)))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 20_000, writeErrors: 0, at: 3.0)), "only 2 within any 2 s")
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 16_384, writeErrors: 0, at: 3.1)), "the threshold itself is not over it")
        XCTAssertEqual(c.current, .hq)
    }

    func testAutoStepsDownOnWriteErrors() {
        let c = controller()
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, at: 0.1)))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, at: 0.2)))
        XCTAssertEqual(c.observe(LinkSample(backlogBytes: 0, writeErrors: 1, at: 0.3)), .sq)
        XCTAssertEqual(c.observe(LinkSample(backlogBytes: 0, writeErrors: 3, at: 0.4)), .mq)
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 9, at: 0.5)), "nothing below mq")
        XCTAssertEqual(c.current, .mq)
    }

    func testErrorsAlreadyCountedAtTheFirstSampleDoNotStepDown() {
        let c = controller()   // e.g. switched to auto mid-stream: the count so far is the baseline
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 5, at: 0.1)))
        XCTAssertEqual(c.current, .hq)
    }

    func testAutoStepsUpAfterQuietMinute() {
        let c = controller(start: .sq)
        XCTAssertTrue(feed(c, for: 59.9, backlog: 1_000).isEmpty)
        let up = feed(c, for: 0.2, backlog: 1_000)
        XCTAssertEqual(up.map(\.1), [.hq])
        XCTAssertEqual(c.current, .hq)
    }

    func testBacklogBetweenThresholdsRestartsTheQuietMinute() {
        let c = controller(start: .sq)
        feed(c, for: 50, backlog: 1_000)
        feed(c, for: 0.1, backlog: 8_000)   // not high enough to step down, not quiet either
        XCTAssertTrue(feed(c, for: 59.8, backlog: 1_000).isEmpty)
        XCTAssertEqual(feed(c, for: 0.5, backlog: 1_000).map(\.1), [.hq])
    }

    func testStepsUpOneStepPerMinute() {
        let c = controller(start: .mq)
        let ups = feed(c, for: 125, backlog: 0)
        XCTAssertEqual(ups.map(\.1), [.sq, .hq])
        XCTAssertEqual(ups[1].0 - ups[0].0, 60, accuracy: 0.15)
    }

    func testAutoDoesNotOscillate() {
        let c = controller()
        XCTAssertEqual(feed(c, for: 0.3, backlog: 20_000).map(\.1), [.sq])
        XCTAssertTrue(feed(c, for: 20, backlog: 0).isEmpty, "no step up within 20 s of a step down, quiet or not")
        XCTAssertTrue(feed(c, for: 39.5, backlog: 0).isEmpty, "and not before a quiet minute")
        XCTAssertEqual(feed(c, for: 1, backlog: 0).map(\.1), [.hq])
    }

    func testStepDownAfterStepUpNeedsFreshEvidence() {
        let c = controller()
        XCTAssertEqual(feed(c, for: 0.3, backlog: 20_000).map(\.1), [.sq])
        XCTAssertTrue(feed(c, for: 0.2, backlog: 20_000).isEmpty, "samples before the switch do not count again")
        XCTAssertEqual(feed(c, for: 0.1, backlog: 20_000).map(\.1), [.mq])
    }

    func testAutoStepsDownOnSustainedBackpressure() {
        let c = controller()
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 0, at: 0.1)))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 4, at: 0.2)))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 4, at: 0.3)), "no new ticks")
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 5, at: 0.9)))
        XCTAssertEqual(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 9, at: 1.5)), .sq,
                       "ticks grew in 3 samples within 2 s")
    }

    func testOldBackpressureDoesNotAddUp() {
        let c = controller()
        _ = c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 0, at: 0))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 1, at: 1)))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 2, at: 2.5)))
        XCTAssertNil(c.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 3, at: 4)))
        XCTAssertEqual(c.current, .hq)
    }

    func testAutoStepsDownWhenTheQueueStaysHighFor2s() {
        let c = controller()   // queue target 0.5 s: over 0.75 s counts
        XCTAssertTrue(feed(c, for: 5, backlog: 0, queued: 0.7).isEmpty, "under the threshold")
        XCTAssertTrue(feed(c, for: 1.5, backlog: 0, queued: 0.9).isEmpty)
        XCTAssertTrue(feed(c, for: 0.1, backlog: 0, queued: 0.5).isEmpty, "a dip restarts the 2 s")
        let down = feed(c, for: 2.2, backlog: 0, queued: 0.9)
        XCTAssertEqual(down.map(\.1), [.sq])
        XCTAssertEqual(down.first?.0 ?? 0, t - 0.1, accuracy: 0.15, "after 2 s over the threshold")
    }

    func testHighQueueBlocksTheStepUp() {
        let c = controller(start: .sq)
        XCTAssertEqual(feed(c, for: 61, backlog: 0, queued: 0.6).map(\.1), [.hq], "0.6 s is under the threshold: quiet")
        let c2 = controller(start: .sq)
        t = 0
        feed(c2, for: 1.5, backlog: 0, queued: 0.9)
        XCTAssertTrue(feed(c2, for: 59.8, backlog: 0).isEmpty, "the quiet minute starts when the queue drops")
        XCTAssertEqual(feed(c2, for: 0.5, backlog: 0).map(\.1), [.hq])
    }
}
