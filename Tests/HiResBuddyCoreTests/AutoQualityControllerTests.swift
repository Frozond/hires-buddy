import XCTest
@testable import HiResBuddyCore
import LDACEncoder

final class AutoQualityControllerTests: XCTestCase {
    private var t: TimeInterval = 0

    private func controller(start: LDACQuality = .hq) -> AutoQualityController {
        AutoQualityController(now: { [unowned self] in t }, start: start)
    }

    private func sample(backlog: Int = 0, errors: Int = 0, ticks: Int = 0, queued: Double = 0.25, drops: Int = 0,
                        at: TimeInterval) -> LinkSample {
        LinkSample(backlogBytes: backlog, writeErrors: errors, backpressureTicks: ticks, queuedSeconds: queued,
                   dropEvents: drops, at: at)
    }

    /// Feeds one sample every 100 ms for `seconds`; returns every switch with its time.
    @discardableResult
    private func feed(_ c: AutoQualityController, for seconds: TimeInterval, backlog: Int, errors: Int = 0,
                      queued: Double = 0.25, drops: Int = 0) -> [(TimeInterval, LDACQuality)] {
        var switches: [(TimeInterval, LDACQuality)] = []
        let end = t + seconds
        while t < end - 1e-9 {
            t += 0.1
            if let q = c.observe(sample(backlog: backlog, errors: errors, queued: queued, drops: drops, at: t)) {
                switches.append((t, q))
            }
        }
        return switches
    }

    func testAutoStepsDownOnSustainedBacklog() {
        let c = controller()
        XCTAssertNil(c.observe(sample(backlog: 20_000, at: 0.1)))
        XCTAssertNil(c.observe(sample(backlog: 2_000, at: 0.5)))
        XCTAssertNil(c.observe(sample(backlog: 20_000, at: 0.9)))
        XCTAssertEqual(c.observe(sample(backlog: 20_000, at: 1.3)), .sq, "3 samples > 16 384 within 2 s")
        XCTAssertEqual(c.current, .sq)
    }

    func testIsolatedBacklogSpikesDoNotStepDown() {
        let c = controller()
        for i in 0...30 {
            let at = 0.1 * Double(i)
            let spike = i == 0 || i == 15 || i == 30   // only 2 within any 2 s
            XCTAssertNil(c.observe(sample(backlog: spike ? 20_000 : 16_384, at: at)), "the threshold itself is not over it")
        }
        XCTAssertEqual(c.current, .hq)
    }

    func testCascadeWaitsForTheHold() {
        let c = controller()
        let first = feed(c, for: 0.3, backlog: 20_000)
        XCTAssertEqual(first.map(\.1), [.sq])
        XCTAssertTrue(feed(c, for: 4.85, backlog: 20_000).isEmpty, "no second step down within 5 s")
        let second = feed(c, for: 0.5, backlog: 20_000)
        XCTAssertEqual(second.map(\.1), [.mq], "3 samples after the hold")
        XCTAssertEqual(second[0].0 - first[0].0, 5.2, accuracy: 0.15)
    }

    func testAutoStepsDownOnWriteErrors() {
        let c = controller()
        XCTAssertNil(c.observe(sample(at: 0.1)))
        XCTAssertNil(c.observe(sample(at: 0.2)))
        XCTAssertEqual(c.observe(sample(errors: 1, at: 0.3)), .sq)
        XCTAssertEqual(c.observe(sample(errors: 3, at: 0.4)), .mq, "write errors cut the hold short")
        XCTAssertNil(c.observe(sample(errors: 9, at: 0.5)), "nothing below mq")
        XCTAssertEqual(c.current, .mq)
    }

    func testAutoStepsDownOnPacerDrop() {
        let c = controller()
        XCTAssertNil(c.observe(sample(drops: 2, at: 0.1)), "the count so far is the baseline")
        XCTAssertEqual(c.observe(sample(drops: 3, at: 0.2)), .sq, "a stall steps down at once")
        XCTAssertNil(c.observe(sample(drops: 4, at: 0.3)), "but not again within the hold")
        for i in 4...51 { XCTAssertNil(c.observe(sample(drops: 4, at: 0.1 * Double(i)))) }
        XCTAssertEqual(c.observe(sample(drops: 5, at: 5.3)), .mq)
    }

    func testErrorsAlreadyCountedAtTheFirstSampleDoNotStepDown() {
        let c = controller()   // e.g. switched to auto mid-stream: the count so far is the baseline
        XCTAssertNil(c.observe(sample(errors: 5, ticks: 40, drops: 2, at: 0.1)))
        XCTAssertEqual(c.current, .hq)
    }

    func testAutoStepsDownOnSustainedBackpressure() {
        let c = controller()
        XCTAssertNil(c.observe(sample(ticks: 0, at: 0.1)))
        XCTAssertNil(c.observe(sample(ticks: 4, at: 0.2)))
        XCTAssertNil(c.observe(sample(ticks: 4, at: 0.3)), "no new ticks")
        XCTAssertNil(c.observe(sample(ticks: 5, at: 0.4)))
        XCTAssertEqual(c.observe(sample(ticks: 9, at: 0.5)), .sq, "ticks grew in 3 samples within 2 s")
    }

    func testOldBackpressureDoesNotAddUp() {
        let c = controller()
        var ticks = 0
        for i in 0...40 {
            if i % 11 == 0 { ticks += 1 }   // a new tick every 1.1 s: never 3 within 2 s
            XCTAssertNil(c.observe(sample(ticks: ticks, at: 0.1 * Double(i))))
        }
        XCTAssertEqual(c.current, .hq)
    }

    func testAutoStepsDownWhenTheQueueStaysHighFor2s() {
        let c = controller()   // steady-state queue 0.25 s: over 0.5 s counts
        XCTAssertTrue(feed(c, for: 5, backlog: 0, queued: 0.45).isEmpty, "under the threshold")
        XCTAssertTrue(feed(c, for: 1.5, backlog: 0, queued: 0.6).isEmpty)
        XCTAssertTrue(feed(c, for: 0.1, backlog: 0, queued: 0.3).isEmpty, "a dip restarts the 2 s")
        let down = feed(c, for: 2.2, backlog: 0, queued: 0.6)
        XCTAssertEqual(down.map(\.1), [.sq])
        XCTAssertEqual(down.first?.0 ?? 0, t - 0.1, accuracy: 0.15, "after 2 s over the threshold")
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

    func testHighQueueBlocksTheStepUp() {
        let c = controller(start: .sq)
        XCTAssertEqual(feed(c, for: 61, backlog: 0, queued: 0.45).map(\.1), [.hq], "0.45 s is under the threshold: quiet")
        let c2 = controller(start: .sq)
        feed(c2, for: 1.5, backlog: 0, queued: 0.6)
        XCTAssertTrue(feed(c2, for: 59.8, backlog: 0).isEmpty, "the quiet minute starts when the queue drops")
        XCTAssertEqual(feed(c2, for: 0.5, backlog: 0).map(\.1), [.hq])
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

    func testPauseDoesNotCountAsQuiet() {
        let c = controller(start: .sq)
        feed(c, for: 30, backlog: 0)
        t += 40   // suspended: no samples
        XCTAssertTrue(feed(c, for: 59.7, backlog: 0).isEmpty, "the gap restarted the quiet minute")
        XCTAssertEqual(feed(c, for: 0.5, backlog: 0).map(\.1), [.hq])

        let c2 = controller(start: .sq)
        feed(c2, for: 30, backlog: 0)
        c2.streamRestarted()   // resumed (samples kept coming, e.g. a short suspend)
        XCTAssertTrue(feed(c2, for: 59.8, backlog: 0).isEmpty, "resume restarted the quiet minute")
        XCTAssertEqual(feed(c2, for: 0.5, backlog: 0).map(\.1), [.hq])
        XCTAssertEqual(c2.current, .hq, "the quality survives a restart")
    }

    func testPauseDoesNotTurnOldTicksIntoNewOnes() {
        let c = controller()
        XCTAssertNil(c.observe(sample(ticks: 1, at: 0.1)))
        XCTAssertNil(c.observe(sample(ticks: 2, at: 0.2)))
        XCTAssertNil(c.observe(sample(ticks: 50, at: 10)), "after a gap the sample is a new baseline")
        XCTAssertNil(c.observe(sample(errors: 0, ticks: 50, at: 10.1)))
        XCTAssertEqual(c.current, .hq)
    }

    func testWarmUpIgnoresStartupBurst() {
        let c = controller()
        c.streamRestarted()   // t = 0: sending starts, the pre-roll goes out at once
        var ticks = 0
        for _ in 0..<9 {   // 0.1 … 0.9 s: backlog and backpressure from the burst
            t += 0.1
            ticks += 3
            XCTAssertNil(c.observe(sample(backlog: 30_000, ticks: ticks, at: t)))
        }
        XCTAssertEqual(c.current, .hq)
        let after = feed(c, for: 0.4, backlog: 20_000)
        XCTAssertEqual(after.map(\.1), [.sq], "the same congestion counts once the warm-up is over")
        XCTAssertGreaterThanOrEqual(after[0].0, 1.2 - 1e-9)
    }

    func testWarmUpStillStepsDownOnWriteErrorsAndDrops() {
        let c = controller()
        c.streamRestarted()
        XCTAssertNil(c.observe(sample(at: 0.1)))
        XCTAssertEqual(c.observe(sample(drops: 1, at: 0.2)), .sq)
    }

    func testAutoDoesNotStepUpRightAfterADrop() {
        // at the bottom already: a drop cannot step down, so only the step-up rules are at work
        let c = controller(start: .mq)
        feed(c, for: 30, backlog: 0)
        t += 0.1
        XCTAssertNil(c.observe(sample(queued: 0, drops: 1, at: t)), "the drop itself is not quiet")
        XCTAssertTrue(feed(c, for: 70, backlog: 0, queued: 0.1, drops: 1).isEmpty,
                      "the queue below 50 % of its target after a drop is not quiet, however long")
        let refilledAt = t + 0.1
        let up = feed(c, for: 61, backlog: 0, queued: 0.25, drops: 1)
        XCTAssertEqual(up.map(\.1), [.sq])
        XCTAssertEqual((up.first?.0 ?? 0) - refilledAt, 60, accuracy: 0.15, "the quiet minute starts when the queue is back")

        // the queue back at once: still nothing is quiet within 3 s of the drop
        let c2 = controller(start: .mq)
        feed(c2, for: 30, backlog: 0)
        t += 0.1
        let dropAt = t
        XCTAssertNil(c2.observe(sample(drops: 1, at: t)))
        let up2 = feed(c2, for: 64, backlog: 0, drops: 1)
        XCTAssertEqual(up2.map(\.1), [.sq])
        XCTAssertEqual((up2.first?.0 ?? 0) - dropAt, 63, accuracy: 0.25, "the quiet minute starts 3 s after the drop")
    }

    func testDropReportedBeforeTheRestartStillCounts() {
        // the engine reports the drop and re-arms the pre-roll (a restart) before the next link sample: the drop
        // must still step down, and the empty queue after it must not count as quiet
        let c = controller()
        feed(c, for: 30, backlog: 0)
        c.streamDropped()
        c.streamRestarted()
        t += 0.1
        XCTAssertEqual(c.observe(sample(queued: 0, drops: 1, at: t)), .sq, "a drop steps down even as a baseline sample")
        XCTAssertTrue(feed(c, for: 70, backlog: 0, queued: 0, drops: 1).isEmpty, "an empty queue after a drop is not quiet")
        XCTAssertEqual(c.current, .sq)
    }
}
