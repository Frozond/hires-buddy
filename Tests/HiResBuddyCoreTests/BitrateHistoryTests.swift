import LDACEncoder
import XCTest
@testable import HiResBuddyCore

final class BitrateHistoryTests: XCTestCase {
    private func makeStats(
        uptime: TimeInterval,
        bitrateKbps: Int = 660,
        nominalBitrateKbps: Int = 660,
        sampleRate: Int = 48_000,
        quality: LDACQuality = .sq,
        codec: CodecKind = .ldac,
        dropEvents: Int = 0,
        lostFrames: Int = 0,
        backpressureTicks: Int = 0,
        writeErrors: Int = 0
    ) -> StreamStats {
        StreamStats(
            packets: Int(uptime * 100),
            dropEvents: dropEvents,
            bitrateKbps: bitrateKbps,
            sampleRate: sampleRate,
            quality: quality,
            uptime: uptime,
            bufferSeconds: 0.25,
            writeErrors: writeErrors,
            backpressureTicks: backpressureTicks,
            inputOverflows: 0,
            discardedFrames: lostFrames,
            lostFrames: lostFrames,
            codec: codec,
            nominalBitrateKbps: nominalBitrateKbps,
            autoQuality: true)
    }

    func testRecordsLDACMeasuredAndTargetBitrate() {
        var history = BitrateHistory()
        history.record(makeStats(uptime: 1, bitrateKbps: 988, nominalBitrateKbps: 990, quality: .hq))
        history.record(makeStats(uptime: 2, bitrateKbps: 493, nominalBitrateKbps: 492, quality: .q0))

        XCTAssertEqual(history.samples.count, 2)
        XCTAssertEqual(history.samples[0].uptime, 1)
        XCTAssertEqual(history.samples[0].measuredKbps, 988)
        XCTAssertEqual(history.samples[0].targetKbps, 990)
        XCTAssertNil(history.samples[0].issue)
        XCTAssertEqual(history.samples[1].measuredKbps, 493)
        XCTAssertEqual(history.samples[1].targetKbps, 492)
        XCTAssertNil(history.samples[1].issue)
        XCTAssertGreaterThan(history.samples[1].id, history.samples[0].id)
    }

    func testTrimsSamplesOlderThanSixtySeconds() {
        var history = BitrateHistory()
        for second in 1...70 {
            history.record(makeStats(uptime: TimeInterval(second)))
        }

        XCTAssertEqual(history.samples.first?.uptime, 10)
        XCTAssertEqual(history.samples.last?.uptime, 70)
        XCTAssertEqual(history.samples.count, 61)
    }

    func testMarksBackpressureAndWriteErrorsWithoutDrops() {
        var history = BitrateHistory()
        history.record(makeStats(uptime: 1, backpressureTicks: 0))
        history.record(makeStats(uptime: 2, bitrateKbps: 510, backpressureTicks: 3))
        history.record(makeStats(uptime: 3, bitrateKbps: 660, backpressureTicks: 3))
        history.record(makeStats(uptime: 4, bitrateKbps: 640, backpressureTicks: 3, writeErrors: 1))

        XCTAssertNil(history.samples[0].issue)
        XCTAssertEqual(history.samples[1].issue, .backpressure)
        XCTAssertNil(history.samples[2].issue, "unchanged cumulative count is clean")
        XCTAssertEqual(history.samples[3].issue, .backpressure)
    }

    func testMarksDropWithPriorityOverBackpressureAndIgnoresRateSwitchDiscard() {
        var history = BitrateHistory()
        history.record(makeStats(uptime: 1, sampleRate: 48_000, dropEvents: 0, lostFrames: 0, backpressureTicks: 0))
        history.record(makeStats(uptime: 2, sampleRate: 48_000, dropEvents: 1, lostFrames: 12_000, backpressureTicks: 4))
        // Rate switch discards queued frames without a pacer drop: should not paint a false link drop.
        history.record(makeStats(uptime: 3, sampleRate: 96_000, dropEvents: 1, lostFrames: 36_000, backpressureTicks: 4))
        // Audio lost at the same sample rate (e.g. queue trim) still marks a drop.
        history.record(makeStats(uptime: 4, sampleRate: 96_000, dropEvents: 1, lostFrames: 48_000, backpressureTicks: 4))

        XCTAssertNil(history.samples[0].issue)
        XCTAssertEqual(history.samples[1].issue, .drop)
        XCTAssertNil(history.samples[2].issue)
        XCTAssertEqual(history.samples[3].issue, .drop)
    }

    func testSwitchingToAptXHDClearsSamplesWithoutFalseIssueOnReturnToLDAC() {
        var history = BitrateHistory()
        history.record(makeStats(uptime: 1, dropEvents: 1, backpressureTicks: 2))
        history.record(makeStats(uptime: 2, bitrateKbps: 576, nominalBitrateKbps: 576, codec: .aptxHD,
                                 dropEvents: 2, lostFrames: 12_000, backpressureTicks: 5))
        XCTAssertTrue(history.samples.isEmpty, "non-LDAC clears the LDAC chart")

        // Back to LDAC with the same cumulative counters carried over by StreamEngine: no false issue.
        history.record(makeStats(uptime: 3, bitrateKbps: 990, nominalBitrateKbps: 990, codec: .ldac,
                                 dropEvents: 2, lostFrames: 12_000, backpressureTicks: 5))
        XCTAssertEqual(history.samples.count, 1)
        XCTAssertNil(history.samples[0].issue)
    }

    func testReferenceTiersMatchSampleRateFamily() {
        XCTAssertEqual(BitrateHistory.referenceTiers(sampleRate: 48_000), [330, 660, 990])
        XCTAssertEqual(BitrateHistory.referenceTiers(sampleRate: 96_000), [330, 660, 990])
        XCTAssertEqual(BitrateHistory.referenceTiers(sampleRate: 44_100), [303, 606, 909])
        XCTAssertEqual(BitrateHistory.referenceTiers(sampleRate: 88_200), [303, 606, 909])
    }

    func testResetClearsSamplesAndCounterBaseline() {
        var history = BitrateHistory()
        history.record(makeStats(uptime: 1, backpressureTicks: 5))
        XCTAssertEqual(history.samples.first?.issue, .backpressure)

        history.reset()
        XCTAssertTrue(history.samples.isEmpty)

        // New stream: even a counter smaller than the old stream's triggers on its first tick.
        history.record(makeStats(uptime: 1, backpressureTicks: 1))
        XCTAssertEqual(history.samples.count, 1)
        XCTAssertEqual(history.samples[0].issue, .backpressure)
    }
}
