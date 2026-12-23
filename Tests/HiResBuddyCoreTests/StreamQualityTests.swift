import AptXEncoder
import LDACEncoder
import XCTest
@testable import HiResBuddyCore

/// Auto's rules at `StreamQuality`'s interface: real encoders and Sony's ABR on a fake clock, no audio, no transport.
/// Expected times are hand-counted from the rules, give or take one 100 ms sample.
final class StreamQualityTests: XCTestCase {
    // MARK: - Following the link

    func testAutoStepsDownAtOnceAndClimbsBackOneStepAtATime() throws {
        let ldac = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        let rig = QualityRig(ldac)
        rig.startAuto()
        XCTAssertTrue(rig.quality.isAuto)
        XCTAssertEqual(rig.run(10), [.hq], "a healthy link")
        rig.stall()
        XCTAssertEqual(ldac.quality, .q0, "two steps at once, on the encoder itself")
        XCTAssertEqual(rig.quality.current, .q0)
        XCTAssertEqual(rig.run(90), [.q0, .sq, .hq])
    }

    func testAManualPickIgnoresTheLink() throws {
        let rig = try QualityRig.auto()
        rig.quality.setMode(.manual(.sq))
        XCTAssertFalse(rig.quality.isAuto)
        XCTAssertEqual(rig.quality.current, .sq, "the pick applies at once")
        rig.stall(samples: 10)
        XCTAssertEqual(rig.run(60), [.sq], "neither down on a stall nor up on a clean link")
    }

    func testAskingForAutoAgainKeepsWhatItHasSeen() throws {
        let rig = try QualityRig.auto()
        rig.overduePackets = 2   // shallow: only ABR's average over 0.5 s acts on it
        XCTAssertEqual(rig.run(0.3), [.hq])
        rig.quality.setMode(.auto)
        XCTAssertEqual(rig.run(0.3), [.hq, .sq], "neither ABR's history nor the warm-up starts over")
    }

    /// The XM3's log of 2026-12-23: 13 writes refused at 990 kbps, 14 more in the next sample, then a clean link.
    func testOneStallIsNotCountedAgainInABRsAverage() throws {
        let rig = try QualityRig.auto()
        rig.block(ticks: 13, behind: 0.019)
        XCTAssertEqual(rig.quality.current, .q0)
        rig.block(ticks: 14, behind: 0.056)
        XCTAssertEqual(rig.run(12), [.q0, .sq], "straight back up, not down once more after 0.5 s")
    }

    // MARK: - Warm-up

    func testNothingIsDecidedUntilASecondAfterThePreroll() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.startAuto(preroll: 0.5)
        rig.overduePackets = 6   // critical from the first sample on: the pre-roll goes out as a burst
        rig.furthestBehind = 0.2   // and most of it is still here when the second is over
        XCTAssertEqual(rig.run(1.4), [.hq])
        XCTAssertNotEqual(rig.run(0.2).last, .hq, "0.5 s + 1 s: from now on it counts")
    }

    func testAutoSwitchedOnMidStreamWaitsASecond() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.quality.sendingStarts(preroll: 0.5, burst: 0.25)
        rig.run(30)
        rig.quality.setMode(.auto)
        rig.overduePackets = 6
        XCTAssertEqual(rig.run(0.9), [.hq])
        XCTAssertNotEqual(rig.run(0.2).last, .hq)
    }

    func testTheWarmUpStillCountsTowardsABRsAverage() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.startAuto(preroll: 0.5)
        rig.run(0.9)
        rig.overduePackets = 2   // shallow and steady: only the average catches it
        XCTAssertEqual(rig.run(0.5), [.hq])
        XCTAssertEqual(rig.run(0.2).last, .sq, "at the first sample that may decide, not 0.5 s later")
    }

    func testAPacerDropCountsDespiteTheWarmUp() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.startAuto(preroll: 0.5)
        rig.run(0.5)
        rig.drop()
        XCTAssertEqual(rig.quality.current, .q0)
    }

    // The times below are from a WH-1000XM3 (2026-12-23) at 990 kbps.

    func testABurstStillGoingOutAfterTheWarmUpIsNotACollapse() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.startAuto(preroll: 0.5)
        rig.run(0.4)
        XCTAssertEqual(rig.sendBurst(over: 2, left: 0.042), [.hq])
        rig.block(ticks: 25, behind: 0.042, overduePackets: 5)   // the sample that was once a collapse
        XCTAssertEqual(rig.quality.current, .hq)
        rig.block(ticks: 25, behind: 0.03, overduePackets: 3)
        rig.block(ticks: 10, behind: 0.02)
        XCTAssertEqual(rig.run(5), [.hq], "nor does it count afterwards, in ABR's average")
    }

    func testABurstThatHardlyMovesCountsAfterTheWarmUp() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.startAuto(preroll: 0.5)
        rig.run(0.4)
        XCTAssertEqual(rig.sendBurst(over: 1, left: 0.2), [.hq])
        rig.block(ticks: 25, behind: 0.2, overduePackets: 37)
        XCTAssertEqual(rig.quality.current, .q0, "this link is too slow: no more waiting")
    }

    func testABurstThatGetsStuckCounts() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.startAuto(preroll: 0.5)
        rig.run(0.4)
        XCTAssertEqual(rig.sendBurst(over: 1, left: 0.11), [.hq])
        for _ in 0..<13 { rig.block(ticks: 25, behind: 0.11, overduePackets: 18) }   // more than half out, then stuck
        XCTAssertEqual(rig.quality.current, .hq, "2.2 s after the pre-roll: still in time to be out after 4 s")
        rig.block(ticks: 25, behind: 0.11, overduePackets: 18)
        XCTAssertEqual(rig.quality.current, .q0, "no longer")
    }

    func testAStallAfterTheBurstIsOutCounts() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.startAuto(preroll: 0.5)
        rig.run(0.4)
        XCTAssertEqual(rig.sendBurst(over: 1.2), [.hq])
        rig.run(0.1)   // nothing waits any more, and nothing is refused
        rig.stall()   // 1.3 s after the pre-roll, when a burst could still be going out
        XCTAssertEqual(rig.quality.current, .q0)
    }

    // MARK: - Short blocks

    func testAShortBlockBelow990IsNotACollapse() throws {
        for (ticks, behind, waiting) in [(3, 0.012, 0), (14, 0.056, 0), (14, 0.056, 5)] {
            for quality in [LDACQuality.sq, .q0, .q1] {
                let rig = try QualityRig.auto(at: quality)
                rig.block(ticks: ticks, behind: behind, overduePackets: waiting)
                XCTAssertEqual(rig.quality.current, quality, "\(ticks) ticks, \(waiting) packets waiting")
                XCTAssertEqual(rig.run(120).last, .hq, "nor is there a ceiling")
            }
        }
    }

    func testABlockThatGoesOnIsACollapse() throws {
        let rig = try QualityRig.auto(at: .sq)
        rig.block(ticks: 14, behind: 0.056, overduePackets: 5)
        XCTAssertEqual(rig.quality.current, .sq, "it may still turn out short")
        rig.block(ticks: 25, behind: 0.156, overduePackets: 18)
        XCTAssertEqual(rig.quality.current, .q1)
    }

    func testABlockThatIsOverWhenTheSampleIsTakenCountsByItsLength() throws {
        let rig = try QualityRig.auto(at: .sq)
        rig.block(ticks: 22, behind: 0.088)
        XCTAssertEqual(rig.quality.current, .q1)
    }

    /// 990 kbps can turn to garbage with an empty queue (see `StreamQuality`): a short block is all the warning.
    func testAShortBlockAt990IsACollapse() throws {
        let rig = try QualityRig.auto()
        rig.block(ticks: 3, behind: 0.012)
        XCTAssertEqual(rig.quality.current, .sq)
    }

    // MARK: - Ceiling

    func testACollapseHoldsTheQualityOneStepBelowForAMinute() throws {
        let rig = try QualityRig.auto()
        let began = rig.stall(samples: 3)   // steps down three times, all one collapse at hq
        XCTAssertEqual(rig.quality.current, .mq)
        XCTAssertEqual(rig.run(until: began + 59.8), [.mq, .q1, .q0, .sq], "up to the ceiling, no further")
        XCTAssertEqual(rig.run(until: began + 60.2), [.sq, .hq])
    }

    func testAPacerDropIsACollapse() throws {
        let rig = try QualityRig.auto()
        let began = rig.drop()
        XCTAssertEqual(rig.run(until: began + 59.8), [.q0, .sq])
        XCTAssertEqual(rig.run(until: began + 60.2), [.sq, .hq])
    }

    func testAPacerDropAtTheBottomKeepsItThere() throws {
        let rig = try QualityRig.auto(at: .mq)
        let began = rig.drop()   // ABR has no step left to take: only the drop itself tells
        XCTAssertEqual(rig.run(until: began + 59.8), [.mq])
        XCTAssertEqual(rig.run(until: began + 60.2), [.mq, .q1])
    }

    func testStepsDownWithinASecondAreOneCollapse() throws {
        let rig = try QualityRig.auto()
        let began = rig.stall()
        rig.run(0.8)
        rig.stall()   // 0.9 s after the first
        XCTAssertEqual(rig.quality.current, .q1)
        XCTAssertEqual(rig.run(until: began + 59.8).last, .sq, "the ceiling did not move")
        XCTAssertEqual(rig.run(until: began + 60.2).last, .hq, "nor did its end")
    }

    func testACollapseUnderTheCeilingLowersItAndDoublesTheHold() throws {
        let rig = try QualityRig.auto()
        rig.stall()   // at hq: at most sq
        rig.run(1)
        let again = rig.stall()   // 1.1 s later, at q0: at most q1
        XCTAssertEqual(rig.run(until: again + 119.8).last, .q1)
        XCTAssertEqual(rig.run(until: again + 120.2).last, .q0, "lifted: climbing again")
    }

    func testACollapseAboveTheCeilingDoesNotRaiseIt() throws {
        let rig = try QualityRig.auto()
        rig.stall()
        rig.run(10)
        XCTAssertEqual(rig.quality.current, .sq)
        rig.stall()   // at sq: at most q0 for 120 s
        try rig.switchToAptXHDAndBack()
        rig.skip(2)   // no sample until the warm-up is over, as when the Mac sleeps just then
        XCTAssertEqual(rig.quality.current, .hq)
        rig.stall()   // at hq, one step below which is sq
        XCTAssertEqual(rig.run(100).last, .q0)
    }

    // MARK: - Hold

    func testTheHoldDoublesWhenCollapsesRecurUpToTenMinutes() throws {
        let rig = try QualityRig.auto(at: .sq)
        for expected in [60.0, 120, 240, 480, 600, 600] {
            XCTAssertEqual(rig.holdAfterAStall(), expected, accuracy: 0.15)
            XCTAssertEqual(rig.quality.current, .sq)
        }
    }

    func testTheHoldStartsOverTenMinutesAfterTheLastOne() throws {
        let rig = try QualityRig.auto()
        XCTAssertEqual(rig.holdAfterAStall(), 60, accuracy: 0.15)
        XCTAssertEqual(rig.run(595), [.hq])
        XCTAssertEqual(rig.holdAfterAStall(), 120, accuracy: 0.15, "still recurring")
        XCTAssertEqual(rig.run(605), [.hq])
        XCTAssertEqual(rig.holdAfterAStall(), 60, accuracy: 0.15)
    }

    func testHQIsRetiredAfterThreeCollapsesThere() throws {
        let rig = try QualityRig.auto()
        for _ in 0..<3 {
            XCTAssertEqual(rig.holdAfterAStall(), 60, accuracy: 0.15)
            rig.run(605)   // the hold starts over each time
        }
        for _ in 0..<2 {
            XCTAssertEqual(rig.holdAfterAStall(), 600, accuracy: 0.15)
            rig.run(605)
        }
    }

    func testOnlyCollapsesAtHQRetireIt() throws {
        let rig = try QualityRig.auto(at: .sq)
        for _ in 0..<3 { _ = rig.holdAfterAStall() }
        XCTAssertEqual(rig.run(605).last, .hq)
        XCTAssertEqual(rig.holdAfterAStall(), 60, accuracy: 0.15, "the first one at hq")
    }

    // MARK: - A manual pick starts Auto afresh

    func testAManualPickForgetsTheCeilingTheHoldAndTheRetirement() throws {
        let rig = try QualityRig.auto()
        for _ in 0..<2 { _ = rig.holdAfterAStall() }
        rig.stall()   // the third at hq: at most sq for 240 s
        rig.quality.setMode(.manual(.hq))
        XCTAssertEqual(rig.quality.current, .hq, "the pick is not held at the ceiling")
        rig.quality.setMode(.auto)
        XCTAssertEqual(rig.run(5), [.hq], "nor is Auto")
        XCTAssertEqual(rig.holdAfterAStall(), 60, accuracy: 0.15, "neither doubled nor retired")
    }

    func testACollapseRightAfterAPickIsANewOne() throws {
        let rig = try QualityRig.auto()
        rig.stall()
        rig.quality.setMode(.manual(.hq))
        rig.quality.setMode(.auto)
        rig.run(0.1)
        let began = rig.drop()   // 0.2 s after the stall, yet not part of that collapse
        XCTAssertEqual(rig.run(until: began + 59.8), [.q0, .sq])
    }

    func testWhatHappenedUnderAManualPickIsNotEvidence() throws {
        let rig = try QualityRig.auto()
        rig.quality.setMode(.manual(.hq))
        rig.run(1)
        rig.drop()
        rig.quality.setMode(.auto)
        XCTAssertEqual(rig.run(5), [.hq])
        rig.drop()
        XCTAssertEqual(rig.quality.current, .q0, "one after it is")
    }

    // MARK: - Another encoder

    func testANewEncoderTakesOverTheQualityAndAuto() throws {
        let old = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        let rig = QualityRig(old)
        rig.startAuto()
        rig.run(2)
        rig.stall()
        let new = try LDACEncoder(sampleRate: .hz96000, quality: .hq)   // made at hq while Auto was stepping down
        rig.quality.use(new, renegotiated: true)
        XCTAssertEqual(new.quality, .q0)
        XCTAssertTrue(rig.quality.isAuto)
        rig.quality.sendingStarts(preroll: 0.5, burst: 0.25)
        rig.run(2)
        rig.stall()
        XCTAssertEqual(new.quality, .q1, "Auto drives the new encoder")
        XCTAssertEqual(old.quality, .q0, "and no longer the old one")
    }

    func testUntilAModeIsSetTheFirstEncodersQualityIsThePick() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .sq), quality: .mq)
        XCTAssertEqual(rig.quality.current, .sq)
        let new = try LDACEncoder(sampleRate: .hz96000, quality: .hq)
        rig.quality.use(new, renegotiated: true)
        XCTAssertEqual(new.quality, .sq)
    }

    func testAManualPickCarriesOverToANewEncoder() throws {
        let rig = try QualityRig(LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.quality.setMode(.manual(.mq))
        let new = try LDACEncoder(sampleRate: .hz96000, quality: .hq)
        rig.quality.use(new, renegotiated: true)
        XCTAssertEqual(new.quality, .mq)
        XCTAssertFalse(rig.quality.isAuto)
    }

    func testAutoRestsUnderAptXHDAndReturnsWithLDAC() throws {
        let rig = try QualityRig.auto()
        rig.stall()
        rig.quality.use(try AptXHDEncoder(sampleRate: .hz48000), renegotiated: true)
        XCTAssertFalse(rig.quality.isAuto, "aptX HD has no quality to pick")
        rig.stall(samples: 3)
        XCTAssertEqual(rig.quality.current, .q0, "the last LDAC quality")
        let ldac = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        rig.quality.use(ldac, renegotiated: true)
        XCTAssertTrue(rig.quality.isAuto)
        XCTAssertEqual(rig.quality.current, .hq, "from the new encoder's quality")
    }

    func testAPickUnderAptXHDWaitsForLDAC() throws {
        let rig = try QualityRig(AptXHDEncoder(sampleRate: .hz48000), quality: .sq)
        XCTAssertEqual(rig.quality.current, .sq)
        rig.quality.setMode(.manual(.mq))
        XCTAssertEqual(rig.quality.current, .mq)
        let ldac = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        rig.quality.use(ldac, renegotiated: true)
        XCTAssertEqual(ldac.quality, .mq)
    }

    func testTheCeilingOutlivesRateAndCodecSwitches() throws {
        let rig = try QualityRig.auto()
        let began = rig.stall()
        rig.run(10)
        XCTAssertEqual(rig.quality.current, .sq)
        rig.quality.use(try LDACEncoder(sampleRate: .hz96000, quality: .hq), renegotiated: true)
        rig.quality.sendingStarts(preroll: 0.5, burst: 0.25)
        XCTAssertEqual(rig.run(10), [.sq])
        try rig.switchToAptXHDAndBack()
        XCTAssertEqual(rig.quality.current, .hq)
        XCTAssertEqual(rig.run(until: began + 59.8), [.sq], "put back by the first sample, warm-up or not")
        XCTAssertEqual(rig.run(until: began + 60.2), [.sq, .hq])
    }

    func testTheSinksLowestDelayStartsOverOnlyWhenTheStreamIsRenegotiated() throws {
        for (renegotiated, expected) in [(false, LDACQuality.sq), (true, .hq)] {
            let rig = try QualityRig.auto()
            rig.sinkDelayMs = 150
            rig.run(1)
            rig.quality.use(try LDACEncoder(sampleRate: .hz48000, quality: .hq), renegotiated: renegotiated)
            rig.quality.sendingStarts(preroll: 0.5, burst: 0.25)
            rig.sinkDelayMs = 160
            rig.run(2)
            rig.sinkDelayMs = 175   // a rise of 20 ms over the lowest counts: 25 over the old one, 15 over the new
            XCTAssertEqual(rig.run(0.1), [expected], "renegotiated: \(renegotiated)")
        }
    }

    // MARK: - After a pause

    func testWhatHappenedDuringAPauseIsNotEvidence() throws {
        let rig = try QualityRig.auto()
        rig.dropEvents += 1
        rig.backpressureTicks += 50
        rig.quality.queueCleared()
        XCTAssertEqual(rig.run(5), [.hq])
        rig.drop()
        XCTAssertEqual(rig.quality.current, .q0, "one after it is")
    }

    func testABRsAverageStartsOverAfterAPause() throws {
        let rig = try QualityRig.auto()
        rig.overduePackets = 2   // ABR steps down once it has seen about 0.5 s of this
        XCTAssertEqual(rig.run(0.3), [.hq])
        rig.quality.queueCleared()
        XCTAssertEqual(rig.run(0.3), [.hq], "the 0.3 s before the pause do not count")
        XCTAssertEqual(rig.run(0.3).last, .sq)
    }
}

/// A `StreamQuality` on a fake clock, shown one link sample every 100 ms as the engine does while sending.
private final class QualityRig {
    let quality: StreamQuality
    /// What the link shows from the next sample on: the first as it is, the others counted or last reported.
    var overduePackets = 0
    var furthestBehind = 0.0
    var backpressureTicks = 0
    var dropEvents = 0
    var sinkDelayMs = 0
    private let clock = Clock()

    private final class Clock {
        var tenths = 1000
        var now: Double { Double(tenths) / 10 }
    }

    init(_ encoder: any AudioCodec, quality: LDACQuality = .hq) {
        let clock = clock
        self.quality = StreamQuality(encoder: encoder, quality: quality, now: { clock.now })
    }

    /// Auto on LDAC, 2 s into a healthy stream: past the warm-up, and ABR has not stepped up yet (its first step
    /// comes after 3 s), so it still plays `start`.
    static func auto(at start: LDACQuality = .hq) throws -> QualityRig {
        let rig = QualityRig(try LDACEncoder(sampleRate: .hz48000, quality: start))
        rig.startAuto()
        XCTAssertEqual(rig.run(2), [start])
        return rig
    }

    func startAuto(preroll: Double = 0.5) {
        quality.setMode(.auto)
        quality.sendingStarts(preroll: preroll, burst: 0.25)
    }

    /// The clock runs on without a sample.
    func skip(_ seconds: Double) { clock.tenths += Int((seconds * 10).rounded()) }

    /// Samples the link for `seconds`; the qualities played, in order.
    @discardableResult
    func run(_ seconds: Double) -> [LDACQuality] {
        var played: [LDACQuality] = []
        for _ in 0..<Int((seconds * 10).rounded()) {
            clock.tenths += 1
            quality.judge(LinkSample(backpressureTicks: backpressureTicks, dropEvents: dropEvents,
                                     overduePackets: overduePackets, furthestBehind: furthestBehind,
                                     sinkDelayMs: sinkDelayMs, at: clock.now))
            if played.last != quality.current { played.append(quality.current) }
        }
        return played
    }

    @discardableResult
    func run(until t: Double) -> [LDACQuality] { run(t - clock.now) }

    /// The queue is critically deep for `samples`, the sender 100 ms behind, then empty; the time of the first one.
    @discardableResult
    func stall(samples: Int = 1) -> Double {
        let before = (overduePackets, furthestBehind)
        (overduePackets, furthestBehind) = (6, 0.1)
        run(Double(samples) / 10)
        (overduePackets, furthestBehind) = before
        return clock.now - Double(samples - 1) / 10
    }

    /// One sample in which the transport refused `ticks` more writes, which put the sender `behind` seconds late;
    /// `overduePackets` are still waiting when it is taken.
    func block(ticks: Int, behind: Double, overduePackets waiting: Int = 0) {
        let before = (overduePackets, furthestBehind)
        backpressureTicks += ticks
        (overduePackets, furthestBehind) = (waiting, behind)
        run(0.1)
        (overduePackets, furthestBehind) = before
    }

    /// `seconds` from the end of the pre-roll, which the next sample is due at: every write is refused while the
    /// burst goes out, and how far the sender is behind goes evenly from the whole burst (0.25 s) to `left`.
    func sendBurst(over seconds: Double, left: Double = 0) -> [LDACQuality] {
        var played: [LDACQuality] = []
        let samples = Int((seconds * 10).rounded())
        for i in 1...samples {
            let behind = 0.25 + (left - 0.25) * Double(i) / Double(samples)
            block(ticks: 25, behind: behind, overduePackets: Int(max(0, behind - 0.01) / 0.00533))
            if played.last != quality.current { played.append(quality.current) }
        }
        return played
    }

    /// The pacer drops its backlog; the time of the sample that shows it.
    @discardableResult
    func drop() -> Double {
        dropEvents += 1
        run(0.1)
        return clock.now
    }

    /// Stalls once, then a clean link: the seconds until the quality that stalled is back. ABR has seen enough of an
    /// empty queue long before the ceiling lifts, so it returns on that very sample.
    func holdAfterAStall() -> Double {
        let playing = quality.current
        let began = stall()
        while quality.current != playing, clock.now < began + 1000 { run(0.1) }
        return clock.now - began
    }

    func switchToAptXHDAndBack() throws {
        quality.use(try AptXHDEncoder(sampleRate: .hz48000), renegotiated: true)
        quality.use(try LDACEncoder(sampleRate: .hz48000, quality: .hq), renegotiated: true)
        quality.sendingStarts(preroll: 0.5, burst: 0.25)
    }
}
