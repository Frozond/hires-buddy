import AptXEncoder
import BTStream
import Foundation
import XCTest
@testable import HiResBuddyCore
import LDACEncoder

@MainActor
final class StreamerTests: XCTestCase {
    func testStreamsPacketsToTransportFD() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var states: [HBSessionState] = []
        streamer.onStateChange = { state, _ in states.append(state) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 1, preroll: 1))
        spin(1.5)
        streamer.stop()
        let packets = h.reader.finish()
        XCTAssertGreaterThanOrEqual(packets.count, 150)
        XCTAssertTrue(packets.allSatisfy { $0.count > 13 && $0[0] == 0x80 && $0[1] == 0x60 })
        XCTAssertEqual(states, [.streaming, .closed])
        XCTAssertEqual(h.session.startedBit, LDACSampleRate.hz48000.avdtpBit)
    }

    func testSetQualityMidStreamKeepsFrameContinuity() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 4, preroll: 0.3))
        spin(0.5)
        streamer.quality = .mq
        spin(2.7)
        streamer.stop()
        let packets = h.reader.finish()

        XCTAssertGreaterThan(packets.count, 100)
        let seqs = packets.map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertEqual(seqs, (0..<seqs.count).map { UInt16($0) }, "RTP sequence must have no gaps")
        assertTimestampsFollowFrames(packets)
        XCTAssertGreaterThanOrEqual(reports.count, 2)
        guard reports.count >= 2 else { return }
        XCTAssertEqual(reports[0].quality, .mq)
        XCTAssertLessThan(reports.last!.bitrateKbps, 400)       // window 2–3 s: all mq
        XCTAssertLessThan(reports.last!.bitrateKbps, reports[0].bitrateKbps)
        XCTAssertEqual(streamer.stats.quality, .mq)
    }

    func testGainIsAppliedBeforeEncode() throws {
        XCTAssertEqual(try peakSeenByEncoder(gain: 0), 0)
        XCTAssertEqual(try peakSeenByEncoder(gain: 0.5), 0.25, accuracy: 0.01)   // the sine peaks at 0.5
    }

    func testStatsReportBitrateWithinTolerance() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 3, preroll: 0.3))
        spin(2.2)
        streamer.stop()
        _ = h.reader.finish()
        XCTAssertGreaterThanOrEqual(reports.count, 2)
        guard reports.count >= 2 else { return }
        XCTAssertTrue((900...1000).contains(reports[1].bitrateKbps), "bitrate \(reports[1].bitrateKbps) kbit/s")
        XCTAssertEqual(reports[1].sampleRate, 48000)
        XCTAssertEqual(reports[1].quality, .hq)
        XCTAssertGreaterThan(reports[1].packets, 300)
        XCTAssertEqual(reports[1].dropEvents, 0)
        // the source's 0.3 s burst plus preroll − lead (0.25 s) stay queued behind the sender
        XCTAssertGreaterThanOrEqual(reports[1].bufferSeconds, 0.45)
        XCTAssertLessThanOrEqual(reports[1].bufferSeconds, 1.0, "never more than the queue cap")
    }

    func testRingBufferOverflowCountsDrops() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: FloodSource())   // 10 s of audio handed over at once, faster than any drain
        spin(1.2)
        streamer.stop()
        _ = h.reader.finish()
        guard let last = reports.last else { return XCTFail("no stats") }
        XCTAssertGreaterThan(last.inputOverflows, 0)
        XCTAssertGreaterThan(last.packets, 0, "what fitted is still streamed")
    }

    func testBackpressureKeepsPacketsUntilTheReaderCatchesUp() throws {
        // a receive buffer of ~11 packets and a reader that starts late: writes fail with ENOBUFS (EAGAIN on a
        // stream socket) for a while, and those packets must stay queued rather than be lost. Sending starts 0.5 s
        // in (preroll); the reader comes 0.15 s after that — late enough to block, short of the 1 s queue cap
        // (0.3 s source burst + 0.65 s ≈ 0.95 s queued at worst).
        let h = try Harness(receiveBuffer: 8192, readerDelay: 0.65)
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 3, preroll: 0.3))
        spin(2.2)
        streamer.stop()
        let packets = h.reader.finish()

        let seqs = packets.map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertGreaterThan(seqs.count, 300)
        XCTAssertEqual(seqs, (0..<seqs.count).map { UInt16($0) }, "no packet lost to backpressure")
        assertTimestampsFollowFrames(packets)
        guard let last = reports.last else { return XCTFail("no stats") }
        XCTAssertGreaterThan(last.backpressureTicks, 0)
        XCTAssertEqual(last.writeErrors, 0)
        XCTAssertEqual(last.dropEvents, 0)
        XCTAssertLessThan(last.bufferSeconds, 0.7, "the queue drained back to its normal depth")
    }

    func testSuspendPausesSendingAndStreamingResumes() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        try streamer.start(source: SineSource(rate: 48000, seconds: 4, preroll: 0.3))
        spin(1.0)
        h.session.move(to: .suspended)
        spin(0.1)                                     // let a send tick that was already running finish
        let atSuspend = h.reader.count
        spin(0.5)
        XCTAssertEqual(h.reader.count, atSuspend, "nothing is written while suspended")
        h.session.move(to: .streaming)
        spin(1.0)
        XCTAssertGreaterThan(h.reader.count, atSuspend + 100, "sending resumes")
        streamer.stop()
        let seqs = h.reader.finish().map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertEqual(seqs, seqs.sorted())
    }

    func testFirstPacketWaitsForTheFullPreroll() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        let started = Date()
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0))   // real time from the start
        spin(1.0)
        streamer.stop()
        _ = h.reader.finish()
        guard let first = h.reader.firstArrival else { return XCTFail("nothing sent") }
        let delay = first.timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(delay, 0.45, "0.5 s preroll accumulates before the first packet")
        XCTAssertLessThan(delay, 0.8)
    }

    func testSuspendedStreamDiscardsInputWithoutEncoding() throws {
        let h = try Harness()
        let spy = SpyEncoder()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq, makeCodec: { _, _, _, _ in spy })
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 4, preroll: 0))
        spin(0.3)
        h.session.move(to: .suspended)
        spin(0.1)
        let atSuspend = spy.blocks
        spin(1.2)
        XCTAssertEqual(spy.blocks, atSuspend, "nothing is encoded while suspended")
        streamer.stop()
        _ = h.reader.finish()
        guard let last = reports.last else { return XCTFail("no stats") }
        XCTAssertGreaterThan(last.discardedFrames, 30_000, "about 1 s at 48 kHz drained and discarded")
        XCTAssertLessThan(last.lostFrames, last.discardedFrames - 30_000,
                          "what was drained while the sink had suspended is not counted as lost")
        XCTAssertEqual(last.inputOverflows, 0)
    }

    func testQueueIsCappedInEveryState() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 3, preroll: 1.6))   // 1.6 s burst
        spin(1.2)
        streamer.stop()
        _ = h.reader.finish()
        guard let first = reports.first else { return XCTFail("no stats") }
        XCTAssertLessThanOrEqual(first.bufferSeconds, 1.0, "at most preroll + 2×lead queued")
        XCTAssertGreaterThan(first.discardedFrames, 0, "the excess was trimmed")
    }

    func testDeadTransportFailsTheStream() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var states: [HBSessionState] = []
        var failure: Error?
        var failedAt: Date?
        streamer.onStateChange = { state, err in
            states.append(state)
            if state == .failed { failure = err; failedAt = Date() }
        }
        try streamer.start(source: SineSource(rate: 48000, seconds: 4, preroll: 0.3))
        spin(1.0)
        XCTAssertGreaterThan(h.reader.count, 0)
        _ = h.reader.finish()                         // the far end goes away
        let closedAt = Date()
        spin(1.2)
        XCTAssertEqual(states, [.streaming, .failed])
        XCTAssertTrue(h.session.stopCalled, "the session is stopped: the headphones go back to macOS")
        let e = failure as NSError?
        XCTAssertEqual(e?.domain, HBErrorDomain)
        XCTAssertEqual(e?.code, HBSessionError.errorSinkDisconnected.rawValue)
        if let failedAt { XCTAssertLessThan(failedAt.timeIntervalSince(closedAt), 1.0) }
    }

    func testCaptureThatFailsToStartFailsTheStream() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var states: [HBSessionState] = []
        var failure: Error?
        streamer.onStateChange = { state, err in states.append(state); failure = err ?? failure }
        try streamer.start(source: BrokenSource(startError: HBError.coreAudio(-50)))
        XCTAssertEqual(states, [.failed], "never reported as streaming")
        XCTAssertTrue(h.session.stopCalled)
        guard case .captureFailed(let e)? = failure as? StreamFailure else { return XCTFail("\(String(describing: failure))") }
        XCTAssertEqual(e as? HBError, .coreAudio(-50))
        _ = h.reader.finish()
    }

    func testSourceFailureMidStreamFailsTheStream() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var states: [HBSessionState] = []
        var failure: Error?
        streamer.onStateChange = { state, err in states.append(state); failure = err ?? failure }
        let source = BrokenSource(startError: nil)
        try streamer.start(source: source)
        source.fail(HBError.sampleRateChanged(expected: 48000, actual: 96000))
        XCTAssertEqual(states, [.streaming, .failed])
        guard case .sourceFailed(let e)? = failure as? StreamFailure else { return XCTFail("\(String(describing: failure))") }
        XCTAssertEqual(e as? HBError, .sampleRateChanged(expected: 48000, actual: 96000))
        _ = h.reader.finish()
    }

    func testRateChangeReconfiguresStream() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var states: [HBSessionState] = []
        streamer.onStateChange = { state, _ in states.append(state) }
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        let source = SineSource(rate: 48000, seconds: 10, preroll: 0.3)
        try streamer.start(source: source)
        spin(1.2)
        let before = h.reader.count
        XCTAssertGreaterThan(before, 50)
        source.switchRate(to: 96000)                        // the player went to 96 kHz
        streamer.reconfigure(sampleRate: .hz96000)
        XCTAssertEqual(h.session.reconfiguredBits, [LDACSampleRate.hz96000.avdtpBit])
        XCTAssertEqual(streamer.sampleRate, .hz96000)
        spin(2.5)
        streamer.stop()
        let packets = h.reader.finish()
        let arrivals = h.reader.arrivals

        XCTAssertGreaterThan(packets.count, before + 100, "streaming resumed")
        let seqs = packets.map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertEqual(seqs, (0..<seqs.count).map { UInt16($0) }, "RTP sequence continues across the switch")
        let stamps = packets.map { $0[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        XCTAssertEqual(stamps, stamps.sorted(), "timestamps keep increasing")
        let gaps = zip(arrivals.dropFirst(), arrivals).map { $0.timeIntervalSince($1) }
        XCTAssertLessThan(gaps.max() ?? 0, 2.0, "pause < 2 s")
        XCTAssertGreaterThan(gaps.max() ?? 0, 0.3, "sending paused while the session reconfigured")
        XCTAssertEqual(reports.last?.sampleRate, 96000)
        XCTAssertEqual(streamer.stats.sampleRate, 96000)
        XCTAssertEqual(states, [.streaming, .suspended, .streaming, .closed])
        // 96 kHz packets: 256 samples per LDAC frame
        guard let last = packets.last, let prev = packets.dropLast().last else { return XCTFail("no packets") }
        let delta = stamps[stamps.count - 1] &- stamps[stamps.count - 2]
        XCTAssertEqual(delta, UInt32(prev[12] & 0x0f) * 256, "last packet \(last.count) B")
    }

    func testRateChangeBeforeStreamingIsAppliedOnStreaming() throws {
        let h = try Harness()
        h.session.holdsInConnecting = true
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        try streamer.start(source: SineSource(rate: 44100, seconds: 3, preroll: 0.3))
        streamer.reconfigure(sampleRate: .hz44100)            // stored: the session is still connecting
        XCTAssertEqual(h.session.reconfiguredBits, [])
        h.session.move(to: .streaming)
        XCTAssertEqual(h.session.reconfiguredBits, [LDACSampleRate.hz44100.avdtpBit])
        spin(1.5)
        streamer.stop()
        _ = h.reader.finish()
        XCTAssertEqual(streamer.stats.sampleRate, 44100)
    }

    func testRateAbove96IsClampedTo96() {
        // the capture side decides: what the stream follows, and when the device rate must be set by us
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 192_000) == (96_000, true))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 176_400) == (96_000, true))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 384_000) == (96_000, true))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 96_000) == (96_000, false))
        XCTAssertTrue(AudioCapture.followRate(deviceRate: 88_200) == (88_200, false))
        XCTAssertNotNil(LDACSampleRate(rawValue: AudioCapture.followRate(deviceRate: 192_000).streamRate))
    }

    func testReopenOnTheSameFDNumberPreparesTheNewSocket() throws {
        let h = try Harness()
        h.session.reopensTransport = true
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        let source = SineSource(rate: 48000, seconds: 6, preroll: 0.3)
        try streamer.start(source: source)
        spin(1.0)
        let fd = h.session.transportFD
        source.switchRate(to: 96000)
        streamer.reconfigure(sampleRate: .hz96000)
        spin(1.6)
        XCTAssertEqual(h.session.transportFD, fd, "same fd number, new socket")
        XCTAssertNotEqual(fcntl(fd, F_GETFL) & O_NONBLOCK, 0, "made non-blocking again")
        var noSigPipe: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, &len)
        XCTAssertNotEqual(noSigPipe, 0, "SO_NOSIGPIPE set again")
        streamer.stop()
        let packets = h.reader.finish() + (h.session.reopenedReader?.finish() ?? [])
        XCTAssertGreaterThan(h.session.reopenedReader?.count ?? 0, 50, "packets go to the new socket")
        let seqs = packets.map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertEqual(seqs, (0..<seqs.count).map { UInt16($0) }, "no sequence gap")
    }

    func testEncoderSwapKeepsAutoQuality() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        streamer.qualityMode = .auto
        try streamer.start(source: SineSource(rate: 48000, seconds: 3, preroll: 0.3))
        spin(0.3)
        XCTAssertTrue(streamer.engineQualities! == (.hq, .hq))
        // Auto steps down after the new-rate encoder was made (at hq) but before it is installed
        streamer.beforeEncoderInstall = { streamer.forceAutoStepDown() }
        streamer.reconfigure(sampleRate: .hz96000)
        guard let q = streamer.engineQualities else { return XCTFail("no engine") }
        XCTAssertEqual(q.auto, .sq)
        XCTAssertEqual(q.encoder, q.auto, "the installed encoder follows the controller")
        streamer.stop()
        _ = h.reader.finish()
    }

    /// Each RTP timestamp advances by the previous packet's LDAC frames × 128 samples (48 kHz).
    private func assertTimestampsFollowFrames(_ packets: [[UInt8]], file: StaticString = #filePath, line: UInt = #line) {
        let stamps = packets.map { $0[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        for i in packets.indices.dropFirst() {
            let expected = stamps[i - 1] &+ UInt32(packets[i - 1][12] & 0x0f) * 128
            if stamps[i] != expected {
                XCTFail("packet \(i): timestamp \(stamps[i]), expected \(expected)", file: file, line: line)
                return
            }
        }
    }

    private static func congestedLink(backlog: Int) -> LinkSamplerFactory {
        { _ in { c in
            LinkSample(backlogBytes: backlog, writeErrors: c.writeErrors, backpressureTicks: c.backpressureTicks,
                       queuedSeconds: c.queuedSeconds, dropEvents: c.dropEvents, at: ProcessInfo.processInfo.systemUptime)
        } }
    }

    func testAutoModeStepsDownOnACongestedLink() throws {
        let h = try Harness()
        nonisolated(unsafe) var startQuality: LDACQuality?
        // the fallback controller (ABR could not be set up); ABR on a congested link: testAutoUsesABRForLDAC
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .sq,
                                makeCodec: { _, rate, q, _ in startQuality = q; return try LDACEncoder(sampleRate: rate, quality: q) },
                                makeLinkSampler: Self.congestedLink(backlog: 20_000), makeABR: { _ in throw NoABR() })
        streamer.qualityMode = .auto
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 4, preroll: 0.3))
        spin(2.6)
        streamer.stop()
        _ = h.reader.finish()
        XCTAssertEqual(startQuality, .hq, "auto starts at the top")
        XCTAssertEqual(reports.first?.quality, .hq, "1 s warm-up after the first send, then 3 congested samples")
        XCTAssertEqual(reports.last?.quality, .sq)
        XCTAssertFalse(reports.contains { $0.quality == .mq }, "the next step waits out the 5 s hold")
        XCTAssertEqual(reports.last?.autoQuality, true)
        XCTAssertFalse(streamer.isABRActive, "the controller runs instead")
        XCTAssertEqual(reports.last?.backlogBytes, 20_000)
        XCTAssertEqual(streamer.backlogBytes, 20_000)
        XCTAssertEqual(streamer.qualityMode, .auto)
    }

    func testManualModeIgnoresTheLink() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq,
                                makeCodec: { try LDACEncoder(sampleRate: $1, quality: $2, mtu: $3) },
                                makeLinkSampler: Self.congestedLink(backlog: 20_000))
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0.3))
        spin(1.3)
        XCTAssertFalse(streamer.isAutoQualityActive)
        streamer.stop()
        _ = h.reader.finish()
        XCTAssertEqual(reports.first?.quality, .hq)
        XCTAssertEqual(reports.first?.autoQuality, false)
        XCTAssertEqual(reports.first?.backlogBytes, 20_000, "the backlog is reported in manual mode too")
    }

    func testManualQualityMidStreamTurnsAutoOff() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq,
                                makeCodec: { try LDACEncoder(sampleRate: $1, quality: $2, mtu: $3) },
                                makeLinkSampler: Self.congestedLink(backlog: 0))
        streamer.qualityMode = .auto
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0.3))
        spin(0.2)
        XCTAssertTrue(streamer.isAutoQualityActive)
        streamer.quality = .sq
        XCTAssertEqual(streamer.qualityMode, .manual(.sq))
        XCTAssertFalse(streamer.isAutoQualityActive)
        streamer.qualityMode = .auto
        XCTAssertTrue(streamer.isAutoQualityActive)
        streamer.qualityMode = .manual(.mq)
        XCTAssertEqual(streamer.quality, .mq)
        XCTAssertFalse(streamer.isAutoQualityActive)
        streamer.stop()
        _ = h.reader.finish()
    }

    // MARK: - Transport MTU

    func testEncodersAreSizedFromA672ByteMTU() throws {
        XCTAssertEqual(Streamer.encoderMTU(transportMTU: 672, codec: .aptxHD), 672)
        XCTAssertEqual(Streamer.encoderMTU(transportMTU: 0, codec: .aptxHD), 679, "unknown: the 679 fallback")
        XCTAssertEqual(Streamer.encoderMTU(transportMTU: 0, codec: .ldac), 679)
        XCTAssertEqual(Streamer.encoderMTU(transportMTU: 672, codec: .ldac), 679, "libldac cannot go below 679")
        XCTAssertEqual(Streamer.encoderMTU(transportMTU: 1017, codec: .ldac), 679, "libldac packs for 679 anyway: no refit")
        let aptx = try XCTUnwrap(try CodecKind.aptxHD.makeEncoder(sampleRate: .hz48000, quality: .hq, mtu: 672) as? AptXHDEncoder)
        XCTAssertEqual(aptx.codewordsPerPacket, (672 - 12) / 6, "110 codewords: 660 bytes + the RTP header = 672")
        let ldac = try XCTUnwrap(try CodecKind.ldac.makeEncoder(sampleRate: .hz48000, quality: .hq, mtu: 1017) as? LDACEncoder)
        XCTAssertEqual(ldac.quality, .hq)
    }

    func testAptXHDPacketsFillThe672ByteTransportMTU() throws {
        let h = try Harness()
        h.session.mtu = 672
        var mtus: [Int] = []
        let streamer = Streamer(session: h.session, codec: .aptxHD, sampleRate: .hz48000, quality: .hq,
                                makeCodec: { kind, rate, q, mtu in mtus.append(mtu); return try kind.makeEncoder(sampleRate: rate, quality: q, mtu: mtu) })
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0.3))
        spin(1.2)
        streamer.stop()
        let packets = h.reader.finish()
        XCTAssertEqual(mtus, [672])
        XCTAssertGreaterThan(packets.count, 50)
        XCTAssertTrue(packets.allSatisfy { $0.count == 672 }, "12-byte RTP header + 110 codewords: \(Set(packets.map(\.count)))")
    }

    func testEncoderIsRemadeWhenTheTransportMTUIsKnown() throws {
        let h = try Harness()
        h.session.holdsInConnecting = true
        var mtus: [Int] = []
        let streamer = Streamer(session: h.session, codec: .aptxHD, sampleRate: .hz48000, quality: .hq,
                                makeCodec: { kind, rate, q, mtu in mtus.append(mtu); return try kind.makeEncoder(sampleRate: rate, quality: q, mtu: mtu) })
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0.3))
        XCTAssertEqual(mtus, [679], "the transport is not open yet: the fallback")
        h.session.mtu = 672                     // the transport came with its MTU
        h.session.move(to: .streaming)
        XCTAssertEqual(mtus, [679, 672], "remade for the transport before the first packet")
        spin(1.2)
        streamer.stop()
        let packets = h.reader.finish()
        XCTAssertGreaterThan(packets.count, 50)
        XCTAssertTrue(packets.allSatisfy { $0.count == 672 })
        let seqs = packets.map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertEqual(seqs, (0..<seqs.count).map { UInt16($0) })
    }

    func testSinkDelayReportSurvivesTheMTURefit() throws {
        let h = try Harness()
        h.session.holdsInConnecting = true
        let streamer = Streamer(session: h.session, codec: .aptxHD, sampleRate: .hz48000, quality: .hq)
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0.3))
        h.session.onSinkDelayReport?(1500)      // reported right after SET_CONFIGURATION, before Streaming
        h.session.mtu = 672
        h.session.move(to: .streaming)          // the encoder is remade for the MTU: same stream, same delay
        spin(1.2)
        streamer.stop()
        _ = h.reader.finish()
        XCTAssertEqual(reports.last?.sinkDelayMs, 150)
    }

    // MARK: - Codecs

    func testStreamerSendsAptXHDPacketsWithoutMediaHeader() throws {
        let h = try Harness()
        var kinds: [CodecKind] = []
        let streamer = Streamer(session: h.session, codec: .aptxHD, sampleRate: .hz48000, quality: .hq,
                                makeCodec: { kind, _, _, _ in kinds.append(kind); return FakeAptXCodec() })
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0.3))
        spin(1.3)
        streamer.stop()
        let packets = h.reader.finish()

        XCTAssertEqual(kinds, [.aptxHD])
        XCTAssertEqual(h.session.startedCodec?.isAptXHD, true, "the session negotiates aptX HD")
        XCTAssertEqual(h.session.startedBit, LDACSampleRate.hz48000.avdtpBit)
        XCTAssertGreaterThan(packets.count, 50)
        XCTAssertTrue(packets.allSatisfy { $0.count == 12 + 192 && $0[0] == 0x80 && $0[1] == 0x60 },
                      "12-byte RTP header, payload type 0x60, then the codewords")
        XCTAssertTrue(packets.allSatisfy { $0[12] == 0xAB }, "byte 12 is the first payload byte: no media payload header")
        let seqs = packets.map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertEqual(seqs, (0..<seqs.count).map { UInt16($0) })
        let stamps = packets.map { $0[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        XCTAssertEqual(Set(zip(stamps.dropFirst(), stamps).map { $0 &- $1 }), [UInt32(32 * 4)], "timestamp in samples")
        XCTAssertEqual(streamer.stats.codecName, "aptX HD")
        XCTAssertEqual(reports.last?.codec, .aptxHD)
        XCTAssertEqual(reports.last?.codecName, "aptX HD")
        XCTAssertEqual(reports.last?.nominalBitrateKbps, 576)
        XCTAssertEqual(reports.last?.autoQuality, false)
    }

    func testRealAptXHDEncoderFillsTheMediaPacket() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, codec: .aptxHD, sampleRate: .hz48000, quality: .hq)
        try streamer.start(source: SineSource(rate: 48000, seconds: 1.5, preroll: 0.3))
        spin(1.0)
        streamer.stop()
        let packets = h.reader.finish()
        XCTAssertGreaterThan(packets.count, 30)
        XCTAssertTrue(packets.allSatisfy { $0.count == 12 + 111 * 6 }, "111 codewords after the RTP header")
        let stamps = packets.map { $0[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        XCTAssertEqual(Set(zip(stamps.dropFirst(), stamps).map { $0 &- $1 }), [UInt32(111 * 4)])
    }

    func testAptXHDRateIsCappedTo48k() throws {
        let h = try Harness()
        var rates: [LDACSampleRate] = []
        let streamer = Streamer(session: h.session, codec: .aptxHD, sampleRate: .hz96000, quality: .hq,
                                makeCodec: { _, rate, _, _ in rates.append(rate); return FakeAptXCodec() })
        XCTAssertEqual(streamer.sampleRate, .hz48000, "aptX HD runs at 44.1/48 kHz only")
        try streamer.start(source: SineSource(rate: 48000, seconds: 3, preroll: 0.3))
        XCTAssertEqual(h.session.startedBit, LDACSampleRate.hz48000.avdtpBit)
        spin(0.3)
        streamer.reconfigure(sampleRate: .hz88200)
        streamer.reconfigure(sampleRate: .hz96000)
        XCTAssertEqual(streamer.sampleRate, .hz48000)
        XCTAssertEqual(h.session.reconfiguredBits, [], "already at 48 kHz: nothing to renegotiate")
        streamer.reconfigure(sampleRate: .hz44100)
        XCTAssertEqual(h.session.reconfiguredBits, [LDACSampleRate.hz44100.avdtpBit])
        XCTAssertEqual(streamer.sampleRate, .hz44100)
        spin(0.5)
        streamer.reconfigure(sampleRate: .hz96000)                 // back up: capped to 48 kHz, which aptX HD can do
        XCTAssertEqual(h.session.reconfiguredBits, [LDACSampleRate.hz44100.avdtpBit, LDACSampleRate.hz48000.avdtpBit])
        XCTAssertEqual(streamer.sampleRate, .hz48000)
        streamer.stop()
        _ = h.reader.finish()
        XCTAssertEqual(rates, [.hz48000, .hz44100, .hz48000])
    }

    func testCodecSwitchWhileBusyRevertsAndRetriesOnce() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq, makeCodec: { kind, rate, q, _ in
            kind == .ldac ? try LDACEncoder(sampleRate: rate, quality: q) as any AudioCodec : FakeAptXCodec()
        })
        streamer.codecRetryDelay = 0.5
        var changes: [CodecKind] = []
        streamer.onCodecChange = { changes.append($0) }
        try streamer.start(source: SineSource(rate: 44100, seconds: 3, preroll: 0.3))
        spin(0.3)
        streamer.reconfigure(sampleRate: .hz44100)          // the session is busy for 0.3 s
        streamer.switchCodec(to: .aptxHD)
        XCTAssertEqual(streamer.codec, .ldac, "not started: reverted at once")
        XCTAssertEqual(changes, [.ldac])
        XCTAssertEqual(h.session.switchedCodecs.count, 0)
        spin(0.8)
        XCTAssertEqual(h.session.switchedCodecs.map(\.isAptXHD), [true], "one retry once the session is free")
        XCTAssertEqual(streamer.codec, .aptxHD)
        XCTAssertEqual(changes, [.ldac, .aptxHD])
        streamer.stop()
        _ = h.reader.finish()
    }

    func testCodecSwitchThatNeverStartsStaysReverted() throws {
        let h = try Harness()
        h.session.refusesCodecSwitch = true
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq, makeCodec: { kind, rate, q, _ in
            kind == .ldac ? try LDACEncoder(sampleRate: rate, quality: q) as any AudioCodec : FakeAptXCodec()
        })
        streamer.codecRetryDelay = 0.2
        var changes: [CodecKind] = []
        streamer.onCodecChange = { changes.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0.3))
        spin(0.3)
        streamer.switchCodec(to: .aptxHD)
        spin(0.6)
        XCTAssertEqual(streamer.codec, .ldac)
        XCTAssertEqual(changes, [.ldac], "one revert, no second report after the failed retry")
        XCTAssertEqual(streamer.stats.codec, .ldac)
        streamer.stop()
        _ = h.reader.finish()
    }

    func testCodecSwitchMidStreamRenegotiatesWithoutStopping() throws {
        let h = try Harness()
        h.session.reopensTransport = true
        var kinds: [CodecKind] = []
        let streamer = Streamer(session: h.session, sampleRate: .hz96000, quality: .hq, makeCodec: { kind, rate, q, _ in
            kinds.append(kind)
            return kind == .ldac ? try LDACEncoder(sampleRate: rate, quality: q) : FakeAptXCodec()
        })
        streamer.qualityMode = .auto
        var states: [HBSessionState] = []
        streamer.onStateChange = { state, _ in states.append(state) }
        let source = SineSource(rate: 96000, seconds: 4, preroll: 0.3)
        try streamer.start(source: source)
        spin(1.0)
        XCTAssertTrue(streamer.isAutoQualityActive)
        let before = h.reader.count
        XCTAssertGreaterThan(before, 50)

        source.switchRate(to: 48000)                        // as the capture does once limited to aptX HD's rates
        streamer.switchCodec(to: .aptxHD)
        XCTAssertEqual(h.session.switchedCodecs.map(\.isAptXHD), [true])
        XCTAssertEqual(streamer.codec, .aptxHD)
        XCTAssertEqual(streamer.sampleRate, .hz48000, "capped for aptX HD")
        XCTAssertFalse(streamer.isAutoQualityActive, "Auto is LDAC-only")
        XCTAssertEqual(streamer.qualityMode, .auto, "the mode is kept for a switch back")
        spin(1.5)
        XCTAssertFalse(h.session.stopCalled, "the session is never stopped")
        streamer.stop()
        let old = h.reader.finish()
        let new = h.session.reopenedReader?.finish() ?? []
        XCTAssertEqual(kinds, [.ldac, .aptxHD])
        XCTAssertEqual(h.session.negotiatedSampleRateBit, LDACSampleRate.hz48000.avdtpBit)
        XCTAssertEqual(states, [.streaming, .suspended, .streaming, .closed])
        XCTAssertGreaterThan(new.count, 50, "aptX HD packets go to the new transport")
        XCTAssertTrue(new.allSatisfy { $0.count == 12 + 192 && $0[12] == 0xAB })
        let seqs = (old + new).map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertEqual(seqs, (0..<seqs.count).map { UInt16($0) }, "the RTP sequence continues")
        XCTAssertEqual(streamer.stats.codecName, "aptX HD")
        XCTAssertEqual(streamer.stats.sampleRate, 48000)
    }

    // MARK: - Engine on a fake clock

    func testPrerollRestartsAfterDrop() throws {
        let rig = try EngineRig(encoder: OneFrameCodec())
        for _ in 0..<500 { rig.tick() }   // 2 s: the pre-roll, then steady state
        XCTAssertEqual(rig.engine.queuedSeconds, 0.25, accuracy: 0.02, "steady state: preroll − lead queued")

        // the send timer stalls for 1 s while the source keeps delivering; the next tick finds the sender 1 s late
        rig.clock.t += 1.0
        rig.deliverDue()
        rig.engine.pump()
        let dropAt = rig.clock.t
        XCTAssertEqual(rig.stats.dropEvents, 1, "the pacer dropped the backlog")
        let packetsAtDrop = rig.stats.packets

        var peakBeforeResume = 0.0
        var resumeAt: Double?
        for _ in 0..<750 {   // 3 s
            rig.tick()
            if resumeAt == nil {
                if rig.stats.packets == packetsAtDrop {
                    peakBeforeResume = max(peakBeforeResume, rig.engine.queuedSeconds)
                } else {
                    resumeAt = rig.clock.t
                }
            }
        }
        guard let resumeAt else { return XCTFail("sending never resumed") }
        XCTAssertGreaterThanOrEqual(resumeAt - dropAt, 0.49, "nothing goes out until the pre-roll has refilled")
        XCTAssertGreaterThanOrEqual(peakBeforeResume, 0.49, "the queue refills to the 0.5 s pre-roll first")
        XCTAssertLessThan(peakBeforeResume, 0.52)
        // the sink's cushion: audio sent since the resume minus the time since
        let sentSinceDrop = Double(rig.stats.packets - packetsAtDrop) * 128 / 48000
        XCTAssertEqual(sentSinceDrop - (rig.clock.t - resumeAt), 0.25, accuracy: 0.02, "the sink is 0.25 s ahead again")
        XCTAssertEqual(rig.engine.queuedSeconds, 0.25, accuracy: 0.02, "and preroll − lead is queued again")
        XCTAssertEqual(rig.stats.dropEvents, 1)

        let discarded = rig.stats.discardedFrames
        XCTAssertGreaterThan(discarded, Int(0.9 * 48000), "the dropped second is counted")
        let packets = rig.finish()
        let seqs = packets.map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        let gap = seqs.indices.first { seqs[$0] != UInt16(truncatingIfNeeded: $0) }
        XCTAssertNil(gap, "the RTP sequence continues across the drop (\(gap.map { "packet \($0): seq \(seqs[$0])" } ?? ""))")
        // timestamps follow the frames, except one jump by exactly the discarded audio
        let stamps = packets.map { $0[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        let jumps = stamps.indices.dropFirst().filter { stamps[$0] != stamps[$0 - 1] &+ 128 }
        XCTAssertEqual(jumps.count, 1)
        if let j = jumps.first {
            XCTAssertEqual(Int(stamps[j] &- stamps[j - 1]) - 128, discarded, "the timestamp skips the discarded audio")
        }
    }

    func testAutoStepsDownOnADropDespiteThePrerollRestart() throws {
        // the re-armed pre-roll restarts Auto's runs before the next link sample: the drop must still count
        // (the fallback controller; ABR: testABRStepsDownOnADropDespiteThePrerollRestart)
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq), makeABR: { _ in throw NoABR() })
        rig.engine.setMode(.auto)
        XCTAssertFalse(rig.engine.isABRActive)
        for _ in 0..<1000 { rig.tick() }   // 4 s
        XCTAssertEqual(rig.engine.autoCurrent, .hq)
        rig.clock.t += 1.0
        rig.deliverDue()
        rig.engine.pump()
        for _ in 0..<250 { rig.tick() }   // 1 s
        XCTAssertEqual(rig.stats.dropEvents, 1)
        XCTAssertEqual(rig.engine.autoCurrent, .sq, "the drop stepped down")
        XCTAssertEqual(rig.engine.currentQuality, .sq)
        _ = rig.finish()
    }

    // MARK: - Auto on Sony's ABR

    func testAutoUsesABRForLDAC() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        XCTAssertTrue(rig.engine.isABRActive, "LDAC's encoder: ABR, not the controller")
        XCTAssertTrue(rig.engine.isAutoQualityActive)
        for _ in 0..<1000 { rig.tick() }   // 4 s on a healthy link: nothing queued past due
        XCTAssertEqual(rig.engine.overduePackets, 0)
        XCTAssertEqual(rig.engine.currentQuality, .hq)

        rig.extra.overduePackets = 10   // the TX queue backs up: critical depth
        for _ in 0..<25 { rig.tick() }  // one 100 ms sample
        XCTAssertEqual(rig.engine.currentQuality, .q0, "ABR: two steps from hq at once, to 492 kbps")
        XCTAssertEqual(rig.engine.autoCurrent, .q0)
        XCTAssertEqual(rig.stats.quality, .q0)
        XCTAssertEqual(rig.stats.nominalBitrateKbps, 492)
        XCTAssertTrue(rig.stats.autoQuality)

        rig.extra.overduePackets = 0    // the queue drains: back up one step at a time (sq for the 60 s ceiling)
        var seen: [LDACQuality] = []
        for _ in 0..<(250 * 90) {       // 90 s
            rig.tick()
            if seen.last != rig.engine.currentQuality { seen.append(rig.engine.currentQuality) }
        }
        XCTAssertEqual(seen.last, .hq, "recovered: \(seen)")
        XCTAssertEqual(Array(seen.suffix(3)), [.q0, .sq, .hq])

        rig.engine.setMode(.manual(.sq))
        XCTAssertFalse(rig.engine.isAutoQualityActive, "manual turns ABR off")
        XCTAssertEqual(rig.engine.currentQuality, .sq)
        _ = rig.finish()
    }

    func testAutoFallsBackToTheControllerWhenABRFails() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq), makeABR: { _ in throw NoABR() })
        rig.engine.setMode(.auto)
        XCTAssertFalse(rig.engine.isABRActive)
        XCTAssertTrue(rig.engine.isAutoQualityActive, "the controller runs instead")
        for _ in 0..<500 { rig.tick() }
        rig.extra.overduePackets = 10   // the controller does not read the TX depth
        for _ in 0..<250 { rig.tick() }
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        _ = rig.finish()
    }

    func testABRStepsDownOnADropDespiteThePrerollRestart() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        rig.clock.t += 1.0                 // the send timer stalls: the pacer drops the backlog
        rig.deliverDue()
        rig.engine.pump()
        for _ in 0..<250 { rig.tick() }    // 1 s: the pre-roll refills, sending restarts (warm-up)
        XCTAssertEqual(rig.stats.dropEvents, 1)
        XCTAssertEqual(rig.engine.currentQuality, .q0, "the drop reads as a critical queue (+6) despite the warm-up")
        var seen: Set<LDACQuality> = []
        for _ in 0..<(250 * 3) {
            rig.tick()
            seen.insert(rig.engine.currentQuality)
        }
        XCTAssertEqual(seen, [.q0], "one drop costs the immediate steps only: no further step down, none up in 3 s")
        _ = rig.finish()
    }

    func testABRRespectsDropCeiling() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s at hq
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        rig.clock.t += 1.0                 // a pacer drop while hq was playing
        rig.deliverDue()
        rig.engine.pump()
        let dropAt = rig.clock.t
        var seen: [LDACQuality] = []
        while rig.clock.t < dropAt + 59 {  // a clean link from now on: ABR alone climbs back to hq within seconds
            rig.tick()
            if seen.last != rig.engine.currentQuality { seen.append(rig.engine.currentQuality) }
        }
        XCTAssertEqual(rig.stats.dropEvents, 1)
        let afterDrop = Array(seen.drop { $0 == .hq })   // hq until the sample that sees the drop
        XCTAssertEqual(afterDrop.first, .q0, "the drop's immediate steps: \(seen)")
        XCTAssertFalse(afterDrop.contains(.hq), "held at most one step below hq for 60 s: \(seen)")
        XCTAssertEqual(seen.last, .sq, "up to the ceiling: \(seen)")
        while rig.clock.t < dropAt + 90 { rig.tick() }
        XCTAssertEqual(rig.engine.currentQuality, .hq, "the ceiling is lifted after 60 s")
        _ = rig.finish()
    }

    func testABRSeesEverySampleDuringTheWarmUp() throws {
        // libldac wants ldac_ABR_Proc every interval: during the warm-up the depth is recorded (enabled false), so
        // a sustained backlog that started during the warm-up acts at once when it ends.
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<(125 + 100) { rig.tick() }   // pre-roll, then 0.4 s of the 1 s warm-up
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        rig.extra.overduePackets = 2              // a shallow, steady queue: only ABR's 0.5 s average (> 1.5) catches it
        for _ in 0..<175 { rig.tick() }           // to 0.1 s past the warm-up: one enabled sample
        XCTAssertEqual(rig.engine.currentQuality, .sq,
                       "the warm-up's samples are in ABR's history: the average applies at the first enabled sample")
        _ = rig.finish()
    }

    /// A link stall as the XM4 shows it: overdue packets for 0.3 s (ABR steps down within it), then a clean link.
    private func overdueBurst(_ rig: EngineRig) {
        rig.extra.overduePackets = 10
        for _ in 0..<75 { rig.tick() }   // three 100 ms samples
        rig.extra.overduePackets = 0
    }

    /// Ticks until the quality is `q` (or `limit` seconds pass); the clock time it got there, nil if it did not.
    private func ticks(_ rig: EngineRig, until q: LDACQuality, within limit: Double) -> Double? {
        let end = rig.clock.t + limit
        while rig.clock.t < end {
            rig.tick()
            if rig.engine.currentQuality == q { return rig.clock.t }
        }
        return nil
    }

    func testABRCeilingAfterAnOverdueBurst() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s at hq
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        let burstAt = rig.clock.t
        overdueBurst(rig)
        XCTAssertGreaterThanOrEqual(rig.engine.currentQuality.ladderIndex, LDACQuality.q0.ladderIndex, "the burst's steps")
        XCTAssertEqual(rig.stats.dropEvents, 0, "no pacer drop: the ceiling comes from ABR's own step down")
        var seen: [LDACQuality] = []
        while rig.clock.t < burstAt + 59 {   // a clean link: Sony's cadence alone would be back at hq within ~30 s
            rig.tick()
            if seen.last != rig.engine.currentQuality { seen.append(rig.engine.currentQuality) }
        }
        XCTAssertFalse(seen.contains(.hq), "held one step below hq for 60 s: \(seen)")
        XCTAssertEqual(seen.last, .sq, "climbs to the ceiling, the burst's later steps did not lower it: \(seen)")
        while rig.clock.t < burstAt + 90 { rig.tick() }
        XCTAssertEqual(rig.engine.currentQuality, .hq, "the ceiling is lifted after 60 s")
        _ = rig.finish()
    }

    func testABRBacksOffAfterRepeatedCollapses() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s at hq
        var holds: [Double] = []
        for _ in 0..<3 {
            for _ in 0..<1250 { rig.tick() }   // 5 s at hq: well within 120 s of the previous lift
            XCTAssertEqual(rig.engine.currentQuality, .hq)
            let burstAt = rig.clock.t
            overdueBurst(rig)
            guard let back = ticks(rig, until: .hq, within: 300) else { return XCTFail("no hq again after \(holds)") }
            holds.append(back - burstAt)
        }
        XCTAssertEqual(holds.count, 3)
        for (hold, expected) in zip(holds, [60.0, 120, 240]) {
            XCTAssertGreaterThanOrEqual(hold, expected, "held for the doubled time: \(holds)")
            XCTAssertLessThan(hold, expected + 30, "lifted after it: \(holds)")
        }
        // The fourth collapse at hq, minutes after the last lift: hq is retired for the session's maximum hold.
        for _ in 0..<(250 * 130) { rig.tick() }
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        let burstAt = rig.clock.t
        overdueBurst(rig)
        let back = try XCTUnwrap(ticks(rig, until: .hq, within: 700))
        XCTAssertGreaterThanOrEqual(back - burstAt, 600, "hq collapsed three times already: held out for 10 min")
        XCTAssertLessThan(back - burstAt, 630)
        _ = rig.finish()
    }

    func testABRBackoffWindowCoversMinutesBetweenCollapses() throws {
        // The XM4 near the Mac stall at hq every few minutes (4 min apart on 2026-10-19): a collapse that far after
        // the last lift must keep doubling the hold, not start over at 60 s.
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s at hq
        overdueBurst(rig)                  // hold 60 s
        XCTAssertNotNil(ticks(rig, until: .hq, within: 100))
        for _ in 0..<(250 * 240) { rig.tick() }   // 4 min at hq after the lift
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        let burstAt = rig.clock.t
        overdueBurst(rig)
        let back = try XCTUnwrap(ticks(rig, until: .hq, within: 300))
        XCTAssertGreaterThanOrEqual(back - burstAt, 120, "the hold doubled: the collapse is within the backoff window")
        XCTAssertLessThan(back - burstAt, 150)
        _ = rig.finish()
    }

    func testABRRetiresHQAfterThreeCollapsesThere() throws {
        // Three collapses at hq in one session: the link cannot carry 990 kbps here, and ABR cannot tell while it
        // plays garbage with an empty queue (4 min of it on 2026-10-19). From then on hq is held out for the maximum.
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s at hq
        for _ in 0..<3 {
            XCTAssertEqual(rig.engine.currentQuality, .hq)
            overdueBurst(rig)
            XCTAssertNotNil(ticks(rig, until: .hq, within: 700), "lifted again")
            for _ in 0..<1250 { rig.tick() }   // 5 s at hq
        }
        for _ in 0..<(250 * 650) { rig.tick() }   // 650 s at hq: beyond any backoff window
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        let burstAt = rig.clock.t
        overdueBurst(rig)
        let back = try XCTUnwrap(ticks(rig, until: .hq, within: 700))
        XCTAssertGreaterThanOrEqual(back - burstAt, 600, "hq is distrusted for the session, not merely backed off")
        XCTAssertLessThan(back - burstAt, 630)
        _ = rig.finish()
    }

    func testManualPickClearsTheHQRetirement() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s at hq
        for _ in 0..<3 {
            overdueBurst(rig)
            XCTAssertNotNil(ticks(rig, until: .hq, within: 700))
            for _ in 0..<1250 { rig.tick() }
        }
        rig.engine.setMode(.manual(.hq))   // the user's pick: a fresh session for Auto
        rig.engine.setMode(.auto)
        for _ in 0..<(250 * 5) { rig.tick() }
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        let burstAt = rig.clock.t
        overdueBurst(rig)
        let back = try XCTUnwrap(ticks(rig, until: .hq, within: 300))
        XCTAssertGreaterThanOrEqual(back - burstAt, 60)
        XCTAssertLessThan(back - burstAt, 90, "a fresh 60 s hold: the hq collapses were forgotten")
        _ = rig.finish()
    }

    func testABRCeilingLowersWhenCollapsingAtTheCeiling() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s at hq
        overdueBurst(rig)                  // ceiling sq
        XCTAssertNotNil(ticks(rig, until: .sq, within: 50), "climbed to the ceiling")
        overdueBurst(rig)                  // at sq, the ceiling: it lowers to q0 (and the hold doubles to 120 s)
        let burstAt = rig.clock.t
        var seen: [LDACQuality] = []
        while rig.clock.t < burstAt + 100 {
            rig.tick()
            if seen.last != rig.engine.currentQuality { seen.append(rig.engine.currentQuality) }
        }
        XCTAssertFalse(seen.contains(.sq) || seen.contains(.hq), "held at most at q0: \(seen)")
        XCTAssertEqual(seen.last, .q0, "climbs to the new ceiling: \(seen)")
        _ = rig.finish()
    }

    func testManualPickClearsTheBackoff() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        for _ in 0..<1000 { rig.tick() }   // 4 s at hq
        overdueBurst(rig)                  // hold 60 s
        XCTAssertNotNil(ticks(rig, until: .hq, within: 100))
        for _ in 0..<1250 { rig.tick() }
        overdueBurst(rig)                  // within 120 s of the lift: hold 120 s, ceiling sq
        for _ in 0..<(250 * 10) { rig.tick() }
        rig.engine.setMode(.manual(.hq))   // the user's pick clears the ceiling and the backoff
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        rig.engine.setMode(.auto)
        for _ in 0..<(250 * 5) { rig.tick() }
        XCTAssertEqual(rig.engine.currentQuality, .hq, "no ceiling left to force it down")
        let burstAt = rig.clock.t
        overdueBurst(rig)
        let back = try XCTUnwrap(ticks(rig, until: .hq, within: 300))
        XCTAssertGreaterThanOrEqual(back - burstAt, 60)
        XCTAssertLessThan(back - burstAt, 90, "a fresh 60 s hold, not 240 s")
        _ = rig.finish()
    }

    func testABRIgnoresThePrerollBurstButNotLaterBackpressure() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.setMode(.auto)
        rig.extra.overduePackets = 10      // during the pre-roll and the burst after it: recorded, not acted on
        for _ in 0..<(125 + 100) { rig.tick() }   // 0.5 s pre-roll, then 0.4 s of sending
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        rig.extra.overduePackets = 0       // the burst is over well before the warm-up ends: out of ABR's 0.5 s window
        for _ in 0..<350 { rig.tick() }
        XCTAssertEqual(rig.engine.currentQuality, .hq)
        rig.extra.backpressureTicks += 6   // six writes refused within one interval: critical
        for _ in 0..<25 { rig.tick() }
        XCTAssertEqual(rig.engine.currentQuality, .q0)
        _ = rig.finish()
    }

    func testSinkDelayReportReachesTheStats() throws {
        let h = try Harness()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq)
        var reports: [StreamStats] = []
        streamer.onStats = { reports.append($0) }
        try streamer.start(source: SineSource(rate: 48000, seconds: 2, preroll: 0.3))
        spin(1.2)
        XCTAssertEqual(reports.last?.sinkDelayMs, 0, "unknown until the sink reports it")
        h.session.onSinkDelayReport?(1500)   // as the session calls it on the main queue: 150.0 ms
        spin(1.1)
        streamer.stop()
        _ = h.reader.finish()
        XCTAssertEqual(reports.last?.sinkDelayMs, 150)
        XCTAssertEqual(streamer.stats.sinkDelayMs, 150)
        XCTAssertEqual(streamer.stats.sinkDelayReporting, false, "the fake session configured no Delay Reporting")
    }

    func testRateSwitchClearsTheSinkDelay() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        rig.engine.sinkDelayMs = 150
        XCTAssertEqual(rig.stats.sinkDelayMs, 150)
        rig.engine.switchEncoder(try LDACEncoder(sampleRate: .hz96000, quality: .hq), sampleRate: 96000)
        XCTAssertEqual(rig.stats.sinkDelayMs, 0, "the renegotiated stream's delay is reported anew")
        _ = rig.finish()
    }

    func testOverduePacketsCountOnlyTheBacklog() throws {
        let rig = try EngineRig(encoder: OneFrameCodec())
        XCTAssertEqual(rig.engine.overduePackets, 0, "before the first send")
        for _ in 0..<500 { rig.tick() }
        XCTAssertEqual(rig.engine.queuedSeconds, 0.25, accuracy: 0.02, "the lead stays queued by design")
        XCTAssertEqual(rig.engine.overduePackets, 0, "none of it is overdue")
        rig.clock.t += 0.050               // 50 ms without a send tick
        XCTAssertEqual(rig.engine.overduePackets, 15, "40 ms past the grace: 15 one-frame (2.67 ms) packets")
        rig.engine.pump()
        XCTAssertEqual(rig.engine.overduePackets, 0, "sent")
        _ = rig.finish()
    }

    func testVirtualQueueDepthMapping() {
        var m = ABRQueueDepth()
        func sample(overdue: Int = 0, backlog: Int = 0, ticks: Int = 0, drops: Int = 0, delay: Int = 0) -> LinkSample {
            LinkSample(backlogBytes: backlog, writeErrors: 0, backpressureTicks: ticks, dropEvents: drops,
                       overduePackets: overdue, sinkDelayMs: delay, at: 0)
        }
        XCTAssertEqual(m.depth(for: sample(ticks: 40, drops: 2, delay: 150)), 0, "first sample: a baseline")
        XCTAssertEqual(m.depth(for: sample(overdue: 3, ticks: 40, drops: 2, delay: 150)), 3, "overdue packets: each")
        XCTAssertEqual(m.depth(for: sample(backlog: 2000, ticks: 40, drops: 2, delay: 150)), 3, "SO_NWRITE ÷ 660 B")
        XCTAssertEqual(m.depth(for: sample(ticks: 45, drops: 2, delay: 150)), 5, "new backpressure ticks: each")
        XCTAssertEqual(m.depth(for: sample(ticks: 45, drops: 2, delay: 160)), 0, "delay +10 ms: not yet")
        XCTAssertEqual(m.depth(for: sample(ticks: 45, drops: 2, delay: 175)), 5, "delay ≥ 20 ms over its floor: +5")
        XCTAssertEqual(m.depth(for: sample(ticks: 45, drops: 2, delay: 175)), 0, "only when it rises")
        XCTAssertFalse(m.lastSampleDropped)
        XCTAssertEqual(m.depth(for: sample(ticks: 45, drops: 3, delay: 175)), 6, "a pacer drop: +6 (critical)")
        XCTAssertTrue(m.lastSampleDropped)
        XCTAssertEqual(m.depth(for: sample(overdue: 1, backlog: 700, ticks: 47, drops: 4, delay: 200)), 1 + 1 + 2 + 6 + 5)
        m.reset()
        XCTAssertEqual(m.depth(for: sample(ticks: 90, drops: 9, delay: 140)), 0, "after a reset: a baseline again")
        XCTAssertEqual(m.depth(for: sample(ticks: 90, drops: 9, delay: 165)), 5, "the floor survives a reset (150 → 140)")
        m.resetDelayFloor()   // a rate reconfigure or codec switch
        XCTAssertEqual(m.depth(for: sample(ticks: 90, drops: 9, delay: 200)), 0, "a baseline, and a new floor")
        XCTAssertEqual(m.depth(for: sample(ticks: 90, drops: 9, delay: 215)), 0, "15 ms over the new floor (200)")
        XCTAssertEqual(m.depth(for: sample(ticks: 90, drops: 9, delay: 220)), 5)
    }

    func testLDACPacketsStayWellFormedAcrossQualitySwitches() throws {
        let rig = try EngineRig(encoder: try LDACEncoder(sampleRate: .hz48000, quality: .hq))
        let cycle: [LDACQuality] = [.hq, .sq, .mq]   // 990 → 660 → 330 → 990 → …
        for i in 0..<1000 {   // 4 s; a switch every 10 ticks (≈ 15 blocks)
            if i % 10 == 0 { rig.engine.setQuality(cycle[(i / 10) % cycle.count]) }
            rig.tick()
        }
        let packets = rig.finish()
        XCTAssertGreaterThan(packets.count, 300)
        var rateField: UInt8?
        for (i, p) in packets.enumerated() {
            guard p.count > 13 else { return XCTFail("packet \(i): \(p.count) bytes") }
            let payload = Array(p[13...])
            let headerFrames = Int(p[12] & 0x0f)
            XCTAssertEqual(p[12] & 0xf0, 0, "packet \(i): media header has only the frame count")
            XCTAssertLessThanOrEqual(payload.count, 661, "packet \(i): payload over 2-DH5")
            var offset = 0, frames = 0
            while offset < payload.count {
                guard offset + 3 <= payload.count else { return XCTFail("packet \(i): truncated frame header") }
                guard payload[offset] == 0xAA else { return XCTFail("packet \(i) frame \(frames): no sync byte") }
                let rate = payload[offset + 1] >> 5
                if rateField == nil { rateField = rate }
                XCTAssertEqual(rate, rateField, "packet \(i) frame \(frames): sampling rate field")
                XCTAssertEqual((payload[offset + 1] >> 3) & 0x03, 2, "packet \(i) frame \(frames): stereo")
                let frameLength = (Int(payload[offset + 1] & 0x07) << 6 | Int(payload[offset + 2] >> 2)) + 1
                offset += 3 + frameLength
                frames += 1
            }
            XCTAssertEqual(offset, payload.count, "packet \(i): frames fill the payload exactly")
            XCTAssertEqual(frames, headerFrames, "packet \(i): media header frame count")
            XCTAssertTrue((1...15).contains(frames), "packet \(i): \(frames) frames")
        }
        let seqs = packets.map { UInt16($0[2]) << 8 | UInt16($0[3]) }
        XCTAssertEqual(seqs, (0..<seqs.count).map { UInt16($0) })
        assertTimestampsFollowFrames(packets)
    }

    private func peakSeenByEncoder(gain: Float) throws -> Float {
        let h = try Harness()
        let spy = SpyEncoder()
        let streamer = Streamer(session: h.session, sampleRate: .hz48000, quality: .hq, makeCodec: { _, _, _, _ in spy })
        streamer.gain = gain
        try streamer.start(source: SineSource(rate: 48000, seconds: 0.2, preroll: 0.2))
        spin(0.3)
        streamer.stop()
        _ = h.reader.finish()
        XCTAssertGreaterThan(spy.blocks, 50)
        return spy.peak
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }
}

/// A socketpair standing in for the transport channel, a fake session handing out one end, a reader on the other.
@MainActor
private struct Harness {
    let session: FakeSession
    let reader: PacketReader

    init(receiveBuffer: Int32 = 4 << 20, readerDelay: TimeInterval = 0) throws {
        var sv: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &sv) == 0 else { throw POSIXError(.EIO) }
        var size = receiveBuffer
        setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        session = FakeSession(transportFD: sv[0])
        reader = PacketReader(fd: sv[1], startDelay: readerDelay)
    }
}

/// Goes straight to Streaming on start and to Closed on stop; owns the transport fd.
private final class FakeSession: HBAVDTPSession {
    private let fd: Int32
    private let signalingPeer: Int32
    private var fakeState = HBSessionState.idle
    private(set) var startedBit: UInt8 = 0
    private(set) var stopCalled = false

    init(transportFD: Int32) {
        fd = transportFD
        var sv: [Int32] = [-1, -1]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &sv)
        signalingPeer = sv[1]   // kept open: EOF on the signaling channel would fail the session
        super.init(signaling: HBL2CAPChannel(socketFD: sv[0], name: "fake-signaling")!, transportProvider: { _ in })
    }

    deinit {
        close(fd)
        close(signalingPeer)
    }

    override var state: HBSessionState { fakeState }
    override var transportFD: Int32 { fakeState == .streaming || fakeState == .suspended ? fd : -1 }
    /// The transport's outgoing MTU (0 = unknown, as with a bare fd).
    var mtu: UInt16 = 0
    override var transportMTU: UInt16 { mtu }

    private(set) var reconfiguredBits: [UInt8] = []
    private var negotiatedBit: UInt8 = 0
    private var busy = false
    /// start stays in Connecting until the test moves the session on.
    var holdsInConnecting = false
    override var negotiatedSampleRateBit: UInt8 { negotiatedBit }
    override var reconfiguring: Bool { busy }

    private(set) var startedCodec: HBCodecConfig?
    private(set) var switchedCodecs: [HBCodecConfig] = []

    override func start(withCodec codec: HBCodecConfig, sampleRateBit sfBit: UInt8) {
        startedCodec = codec
        startedBit = sfBit
        negotiatedBit = sfBit
        move(to: holdsInConnecting ? .connecting : .streaming)
    }

    /// As the real session: Suspended at once (CLOSE), Streaming 0.3 s later on the new codec — on a new socket under
    /// the same fd number when `reopensTransport` is set.
    /// The session never starts a codec switch (as when it is stuck busy).
    var refusesCodecSwitch = false

    override func switchCodec(to codec: HBCodecConfig, sampleRateBit sfBit: UInt8) {
        guard fakeState == .streaming, !busy, !refusesCodecSwitch else { return }
        switchedCodecs.append(codec)
        busy = true
        pendingBit = sfBit
        move(to: .suspended)
        perform(#selector(finishReconfigure), with: nil, afterDelay: 0.3)
    }

    /// As the real session: Suspended at once (SUSPEND), Streaming 0.3 s later at the new rate.
    override func reconfigure(withSampleRateBit sfBit: UInt8) {
        guard fakeState == .streaming, !busy, sfBit != negotiatedBit else { return }
        reconfiguredBits.append(sfBit)
        busy = true
        pendingBit = sfBit
        move(to: .suspended)
        perform(#selector(finishReconfigure), with: nil, afterDelay: 0.3)
    }

    private var pendingBit: UInt8 = 0
    /// The reconfigure "reopens": a fresh (blocking) socketpair lands on the same fd number, read by `reopenedReader`.
    var reopensTransport = false
    private(set) var reopenedReader: PacketReader?

    @objc private func finishReconfigure() {
        guard fakeState == .suspended else { return }
        if reopensTransport {
            var sv: [Int32] = [-1, -1]
            socketpair(AF_UNIX, SOCK_DGRAM, 0, &sv)
            var size: Int32 = 4 << 20
            setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            dup2(sv[0], fd)   // replaces the old socket under the same number
            close(sv[0])
            reopenedReader = PacketReader(fd: sv[1])
        }
        negotiatedBit = pendingBit
        busy = false
        move(to: .streaming)
    }

    override func stopAndRestoreSystemAudio() {
        stopCalled = true
        move(to: .closed)
    }

    func move(to state: HBSessionState) {
        fakeState = state
        delegate?.session(self, didChange: state, error: nil)
    }
}

/// Collects every datagram from the far end of the transport socketpair on a background thread.
private final class PacketReader: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var packets: [[UInt8]] = []
    private var arrivedAt: [Date] = []
    private var firstAt: Date?
    private var stopped = false
    private let done = DispatchSemaphore(value: 0)

    init(fd: Int32, startDelay: TimeInterval = 0) {
        self.fd = fd
        var timeout = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        Thread.detachNewThread { [self] in
            Thread.sleep(forTimeInterval: startDelay)
            loop()
        }
    }

    var count: Int { lock.withLock { packets.count } }
    var firstArrival: Date? { lock.withLock { firstAt } }
    var arrivals: [Date] { lock.withLock { arrivedAt } }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 4096)
        while !lock.withLock({ stopped }) {
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 {
                lock.withLock {
                    if firstAt == nil { firstAt = Date() }
                    packets.append(Array(buf[0..<n]))
                    arrivedAt.append(Date())
                }
            }
        }
        close(fd)
        done.signal()
    }

    /// Stops reading (after draining what is buffered), closes its end, and returns all packets in arrival order.
    /// Idempotent.
    func finish() -> [[UInt8]] {
        if !lock.withLock({ stopped }) {
            Thread.sleep(forTimeInterval: 0.1)
            lock.withLock { stopped = true }
            done.wait()
        }
        return lock.withLock { packets }
    }
}

/// Link evidence a test injects into `EngineRig`'s samples.
private final class LinkExtra: @unchecked Sendable {
    var overduePackets = 0
    var backpressureTicks = 0
    var sinkDelayMs: Int?
}

private struct NoABR: Error {}

private final class EngineClock: @unchecked Sendable {
    var t = 100.0
}

/// A `StreamEngine` on a fake clock, no timers: each `tick()` advances the clock 4 ms, has a real-time source deliver
/// what is due (1 kHz sine, 48 kHz stereo) into the engine's input, and pumps once. The transport is a socketpair
/// read by a `PacketReader`.
@MainActor
private final class EngineRig {
    let clock = EngineClock()
    let engine: StreamEngine
    private let reader: PacketReader
    private let fd: Int32
    private let start: Double
    private var delivered = 0

    /// Added to what the engine reports in the default link sampler's samples.
    let extra = LinkExtra()

    init(encoder: any AudioCodec, linkSampler: LinkSamplerFactory? = nil, makeABR: ABRFactory? = nil) throws {
        var sv: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &sv) == 0 else { throw POSIXError(.EIO) }
        var size: Int32 = 4 << 20
        setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        fd = sv[0]
        reader = PacketReader(fd: sv[1])
        let clock = clock, extra = extra
        start = clock.t
        engine = StreamEngine(encoder: encoder, quality: .hq, sampleRate: 48000,
                              makeLinkSampler: linkSampler ?? { _ in { c in
                                  LinkSample(backlogBytes: 0, writeErrors: c.writeErrors,
                                             backpressureTicks: c.backpressureTicks + extra.backpressureTicks,
                                             queuedSeconds: c.queuedSeconds, dropEvents: c.dropEvents,
                                             overduePackets: c.overduePackets + extra.overduePackets,
                                             sinkDelayMs: extra.sinkDelayMs ?? c.sinkDelayMs, at: clock.t)
                              } },
                              makeABR: makeABR,
                              now: { clock.t })
        engine.start(fd: fd, timers: false)
    }

    var stats: StreamStats { engine.snapshot(at: clock.t) }

    /// The source hands over everything due by now, without a pump.
    func deliverDue() {
        let due = Int((clock.t - start) * 48000)
        guard due > delivered else { return }
        var block = [Float](repeating: 0, count: (due - delivered) * 2)
        for i in 0..<(due - delivered) {
            let v = Float(0.5 * sin(2 * Double.pi * 1000 * Double(delivered + i) / 48000))
            block[2 * i] = v
            block[2 * i + 1] = v
        }
        delivered = due
        block.withUnsafeBufferPointer { engine.input.write($0) }
    }

    /// One 4 ms send tick; every 25th also samples the link (100 ms).
    func tick() {
        clock.t += 0.004
        deliverDue()
        engine.pump()
        ticks += 1
        if ticks % 25 == 0 { engine.checkLink() }
    }

    private var ticks = 0

    func finish() -> [[UInt8]] {
        engine.stop()
        let packets = reader.finish()
        close(fd)
        return packets
    }
}

/// LDAC-shaped: one 128-sample frame per block, 100 bytes, behind a media payload header.
private final class OneFrameCodec: AudioCodec, @unchecked Sendable {
    let kind = CodecKind.ldac
    let samplesPerFrame = 128
    let nominalBitrateKbps = 990

    func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> EncodedPacket? {
        EncodedPacket(frames: 1, bytes: [UInt8](repeating: 0x11, count: 100))
    }

    func flush() throws -> EncodedPacket? { nil }
}

/// 1 kHz stereo sine at amplitude 0.5: `preroll` seconds at once, then wall-clock pace, `seconds` in total.
private final class SineSource: PCMSource, @unchecked Sendable {
    private var rate: Double
    private var total: Int
    private var preroll: Double
    private let queue = DispatchQueue(label: "test.sine")
    private var timer: DispatchSourceTimer?
    private var delivered = 0
    private var t0 = Date()

    /// From now on delivers at `newRate` (a fresh `preroll` burst first), for the rest of the total duration.
    func switchRate(to newRate: Double) {
        queue.sync {
            let left = Double(total - delivered) / rate
            rate = newRate
            total = Int(left * newRate)
            delivered = 0
            t0 = Date()
        }
    }

    init(rate: Double, seconds: Double, preroll: Double) {
        self.rate = rate
        total = Int(seconds * rate)
        self.preroll = preroll
    }

    func start(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void) {
        nonisolated(unsafe) let sink = sink
        queue.sync { t0 = Date() }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(10))
        t.setEventHandler { [self] in
            let due = min(total, Int((Date().timeIntervalSince(t0) + preroll) * rate))
            guard due > delivered else { return }
            var block = [Float](repeating: 0, count: (due - delivered) * 2)
            for i in 0..<(due - delivered) {
                let v = Float(0.5 * sin(2 * Double.pi * 1000 * Double(delivered + i) / rate))
                block[2 * i] = v
                block[2 * i + 1] = v
            }
            delivered = due
            block.withUnsafeBufferPointer { sink($0) }
        }
        queue.sync { timer = t }
        t.resume()
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }
}

/// Calls the sink back to back from its own thread with 10 s of silence in 10 ms blocks.
private final class FloodSource: PCMSource, @unchecked Sendable {
    func start(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void) {
        nonisolated(unsafe) let sink = sink
        Thread.detachNewThread {
            let block = [Float](repeating: 0, count: 960)
            block.withUnsafeBufferPointer { for _ in 0..<1000 { sink($0) } }
        }
    }

    func stop() {}
}

/// Fails to start (when given a start error), or later on `fail`; delivers nothing.
private final class BrokenSource: PCMSource {
    let startError: (any Error)?
    private var handler: (@MainActor (any Error) -> Void)?

    init(startError: (any Error)?) { self.startError = startError }

    func start(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void) {}
    func stop() {}
    func onFailure(_ handler: @escaping @MainActor (any Error) -> Void) { self.handler = handler }

    @MainActor func fail(_ error: Error) { handler?(error) }
}

/// Records the loudest sample it was given; never produces a packet.
private final class SpyEncoder: AudioCodec, QualityAdjustable, @unchecked Sendable {
    let kind = CodecKind.ldac
    let samplesPerFrame = 128
    let nominalBitrateKbps = 990
    func flush() throws -> EncodedPacket? { nil }
    private(set) var quality = LDACQuality.hq
    private let lock = NSLock()
    private var blockCount = 0
    private var maxSample: Float = 0

    var blocks: Int { lock.withLock { blockCount } }
    var peak: Float { lock.withLock { maxSample } }

    func setQuality(_ q: LDACQuality) throws { quality = q }

    func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> LDACPacket? {
        lock.withLock {
            blockCount += 1
            maxSample = max(maxSample, pcm.map(abs).max() ?? 0)
        }
        return nil
    }
}

/// aptX HD-shaped: every 128-frame block becomes one packet of 32 codewords (192 bytes, first byte 0xAB).
private final class FakeAptXCodec: AudioCodec, @unchecked Sendable {
    let kind = CodecKind.aptxHD
    let samplesPerFrame = 4
    let nominalBitrateKbps = 576

    func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> EncodedPacket? {
        let codewords = pcm.count / 8
        return EncodedPacket(frames: codewords, bytes: [0xAB] + [UInt8](repeating: 0x11, count: codewords * 6 - 1),
                             hasMediaHeader: false)
    }

    func flush() throws -> EncodedPacket? { nil }
}
