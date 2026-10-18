import LDACEncoder
import XCTest

final class LDACABRTests: XCTestCase {
    /// ABR at its default 100 ms interval: a queue at the critical depth (≥ 6 packets) for one interval takes hq two
    /// steps down at once (hq → sq → 492 kbps), as Sony's algorithm does for hq/sq.
    func testABRStepsDownWhenQueueDeep() throws {
        let enc = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        let abr = try LDACABR(encoder: enc)
        let q = abr.process(txQueueDepth: 10, enabled: true)
        XCTAssertEqual(q, .q0)
        XCTAssertEqual(enc.quality, .q0, "the encoder's quality follows the handle ABR changed")
        XCTAssertGreaterThan(enc.quality.rawValue, LDACQuality.hq.rawValue, "EQMID rose")
        XCTAssertEqual(try measuredBitrate(enc), 492)
        // deep again: one more step each time, down to mq (ABR goes no lower), then nothing changes
        XCTAssertEqual(abr.process(txQueueDepth: 10, enabled: true), .q1)
        XCTAssertEqual(abr.process(txQueueDepth: 10, enabled: true), .mq)
        XCTAssertNil(abr.process(txQueueDepth: 10, enabled: true))
        XCTAssertEqual(enc.quality, .mq)
    }

    func testABRRecoversWhenQueueEmpty() throws {
        let enc = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        let abr = try LDACABR(encoder: enc)
        XCTAssertEqual(abr.process(txQueueDepth: 10, enabled: true), .q0)
        var steps: [(call: Int, quality: LDACQuality)] = []
        for call in 1...1200 {   // 2 min of empty queue
            if let q = abr.process(txQueueDepth: 0, enabled: true) { steps.append((call, q)) }
        }
        // The deep sample stays in ABR's 0.5 s history (6 slots, averaged over 5) for one more window: one more step
        // down (q1) as its average reads 2.0. Then back up one step at a time.
        XCTAssertEqual(steps.map(\.quality), [.q1, .q0, .sq, .hq])
        XCTAssertEqual(steps.first?.call, 5)
        XCTAssertGreaterThanOrEqual(steps[1].call - steps[0].call, 30, "the first step up after ≥ 3 s of empty queue")
        for i in 2..<steps.count {
            XCTAssertGreaterThanOrEqual(steps[i].call - steps[i - 1].call, 20, "≥ 2 s between steps up")
        }
        XCTAssertEqual(enc.quality, .hq)
    }

    func testDisabledABRObservesWithoutSwitching() throws {
        let enc = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        let abr = try LDACABR(encoder: enc)
        XCTAssertNil(abr.process(txQueueDepth: 10, enabled: false))
        XCTAssertEqual(enc.quality, .hq)
    }

    func testThresholdsAreValidatedAndApplied() throws {
        let enc = try LDACEncoder(sampleRate: .hz48000, quality: .sq)
        let abr = try LDACABR(encoder: enc)
        XCTAssertFalse(abr.setThresholds(critical: 2, dangerous: 4, safe: 1), "critical ≥ dangerous ≥ safe")
        XCTAssertTrue(abr.setThresholds(critical: 20, dangerous: 15, safe: 12))
        XCTAssertNil(abr.process(txQueueDepth: 10, enabled: true), "10 is below every raised threshold")
        abr.reset()   // re-Init keeps the thresholds that were set
        XCTAssertNil(abr.process(txQueueDepth: 10, enabled: true))
        XCTAssertEqual(abr.process(txQueueDepth: 20, enabled: true), .q1, "critical at sq: two steps")
    }

    func testIntervalOutsideOneTo500msIsRejected() throws {
        let enc = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
        XCTAssertThrowsError(try LDACABR(encoder: enc, intervalMs: 0))
        XCTAssertThrowsError(try LDACABR(encoder: enc, intervalMs: 501))
    }

    func testIntermediateQualitiesCanBeSetAndLeft() throws {
        let enc = try LDACEncoder(sampleRate: .hz96000, quality: .hq)
        for q in [LDACQuality.q1, .q0, .mq, .q1, .hq, .q0] {
            try enc.setQuality(q)
            XCTAssertEqual(enc.quality, q)
            XCTAssertEqual(try measuredBitrate(enc), LDACEncoder.nominalBitrate(quality: q, sampleRate: .hz96000),
                           "\(q)")
        }
        let cd = try LDACEncoder(sampleRate: .hz44100, quality: .q0)
        XCTAssertEqual(cd.quality, .q0, "an encoder can start at an intermediate quality")
        XCTAssertEqual(try measuredBitrate(cd), LDACEncoder.nominalBitrate(quality: .q0, sampleRate: .hz44100))
        try cd.setQuality(.q1)
        XCTAssertEqual(try measuredBitrate(cd), LDACEncoder.nominalBitrate(quality: .q1, sampleRate: .hz44100))
    }

    /// libldac's bitrate for the frames it just encoded (`ldacBT_get_bitrate` follows a switch only after the packets in progress are out).
    private func measuredBitrate(_ enc: LDACEncoder) throws -> Int {
        let block = [Float](repeating: 0, count: LDACEncoder.framesPerBlock * 2)
        for _ in 0..<64 { _ = try block.withUnsafeBufferPointer { try enc.encode($0) } }
        return enc.bitrateFromHandle
    }
}
