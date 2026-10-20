import BTStream
import Foundation
import LDACEncoder
import os

public struct StreamStats: Sendable {
    public var packets: Int
    public var dropEvents: Int
    public var bitrateKbps: Int
    public var sampleRate: Int
    public var quality: LDACQuality
    public var uptime: TimeInterval
    public var bufferSeconds: Double
    /// Packets lost to failed or short writes.
    public var writeErrors: Int
    /// Send ticks cut short because the transport was full (the packet stays queued).
    public var backpressureTicks: Int
    /// Source blocks dropped because the input ring was full (the source delivered faster than it is drained).
    public var inputOverflows: Int
    /// PCM frames (per channel) thrown away: drained unencoded while suspended, trimmed from the head of the send
    /// queue by its cap, or the queue dropped by the pacer (the sender stalled), on resume, or by a rate/codec switch.
    public var discardedFrames: Int
    /// The same audio in seconds (each discard at the rate it was captured at).
    public var discardedSeconds: Double = 0
    /// The part of `discardedFrames` that was lost to the listener: everything but what was drained while the sink
    /// had suspended the stream (nothing plays then anyway). What the panel shows as «Выброшено».
    public var lostFrames: Int = 0
    public var lostSeconds: Double = 0
    /// The codec being streamed.
    public var codec: CodecKind = .ldac
    /// For the status line: «LDAC», «aptX HD».
    public var codecName: String { codec.displayName }
    /// The codec's nominal bitrate: aptX HD's fixed rate (576 kbps at 48 kHz), LDAC's for the quality in use.
    public var nominalBitrateKbps: Int = 0
    /// Quality is picked by the stream (`QualityMode.auto`: Sony's ABR, or `AutoQualityController` without it).
    public var autoQuality: Bool = false
    /// The transport's send backlog (SO_NWRITE) at the last link sample; 0 when the socket does not report it.
    public var backlogBytes: Int = 0
    /// The headphones' playback delay from their last AVDTP Delay Report, in ms; 0 while unknown.
    public var sinkDelayMs: Int = 0
    /// The stream was configured with Delay Reporting (`HBAVDTPSession.delayReportingConfigured`): only then can
    /// `sinkDelayMs` ever be known. Not on the XM4.
    public var sinkDelayReporting: Bool = false
}

/// Delivers interleaved stereo Float32 in blocks of any size, from any thread (also a real-time one: the
/// Streamer's sink neither allocates nor locks), until `stop`. Blocks larger than 2 s at 96 kHz are dropped.
public protocol PCMSource: AnyObject {
    func start(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void)
    func stop()
    /// Why the last `start` delivers nothing (`start` cannot throw); nil after a successful start.
    var startError: (any Error)? { get }
    /// `handler` is called on the main queue if the source fails after a successful start (nothing more comes).
    func onFailure(_ handler: @escaping @MainActor (any Error) -> Void)
}

/// A source whose sample rate can change while it runs (the capture device follows the player's rate).
public protocol RateFollowingSource: AnyObject {
    /// The rate the source delivers now, in Hz (one of 44.1/48/88.2/96 kHz): the stream starts at it.
    var sampleRate: Int { get }
    /// Called on the main queue with the new rate in Hz (one of 44.1/48/88.2/96 kHz).
    var onRateChange: ((Int) -> Void)? { get set }
    /// Keeps the source within `rates` (Hz) — the codec's: a rate outside them is brought back to 48 kHz (aptX HD
    /// under an 88.2/96 kHz player), reported through `onRateChange` when it changes the source's rate.
    /// Throws when the source cannot be brought within them before it starts.
    func limitRates(to rates: Set<Int>) throws
}

public extension PCMSource {
    var startError: (any Error)? { nil }
    func onFailure(_ handler: @escaping @MainActor (any Error) -> Void) {}
}

/// Makes the encoder for a codec, rate, (LDAC) quality and transport MTU (bytes per media packet, RTP header
/// included; see `Streamer.encoderMTU`); injectable for tests.
typealias CodecFactory = (CodecKind, LDACSampleRate, LDACQuality, Int) throws -> any AudioCodec

/// Sets up Sony's ABR on an LDAC encoder for Auto; injectable for tests (a throwing one forces the fallback).
typealias ABRFactory = @Sendable (LDACEncoder) throws -> LDACABR

/// PCM source → gain → codec (LDAC / aptX HD) → RTP → session transport fd, paced in real time.
/// Single-use: the session only starts from Idle, so stream again with a new session and a new Streamer.
/// The codec can be switched mid-stream (`switchCodec(to:)`): the session closes the stream and renegotiates it on the
/// same link, the headphones never go back to macOS in between.
@MainActor
public final class Streamer {
    /// The user's quality. Setting it switches to `.manual(quality)`; under `.auto` it keeps the last manual
    /// choice and `stats.quality` shows what is being encoded.
    public var quality: LDACQuality {
        didSet {
            if qualityMode != .manual(quality) { qualityMode = .manual(quality) }
            let q = quality
            engine?.queue.async { [engine] in engine?.setQuality(q) }
        }
    }

    /// `.auto`: the stream picks the quality itself from the link's health, sampled every 100 ms — by Sony's LDAC ABR
    /// (`LDACABR`, fed `ABRQueueDepth`; it may pick the intermediate 492/396 kbps steps), or by
    /// `AutoQualityController` when ABR cannot be set up — starting at hq when set before `start` and at the current
    /// quality when switched on mid-stream. Never both at once.
    /// LDAC only: under aptX HD (no quality levels) the mode is kept but not acted on until the stream is LDAC again.
    public var qualityMode: QualityMode {
        didSet {
            guard qualityMode != oldValue else { return }
            if case .manual(let q) = qualityMode, quality != q { quality = q }
            let mode = qualityMode
            engine?.queue.async { [engine] in engine?.setMode(mode) }
        }
    }

    /// The transport's send backlog at the last link sample, as of the last stats report (once per second).
    public var backlogBytes: Int { stats.backlogBytes }

    /// Test seam: runs between making the new-rate encoder and installing it (`reconfigure(sampleRate:)`).
    var beforeEncoderInstall: (() -> Void)?

    /// Test seam: makes the Auto controller step down now, as a write error would.
    func forceAutoStepDown() {
        guard let engine else { return }
        engine.queue.sync { engine.forceAutoStepDown() }
    }

    /// What the engine's encoder and Auto controller are at (for tests).
    var engineQualities: (encoder: LDACQuality, auto: LDACQuality?)? {
        engine.map { e in e.queue.sync { (e.currentQuality, e.autoCurrent) } }
    }

    /// The engine runs Auto: ABR or the fallback controller (for tests).
    var isAutoQualityActive: Bool { engine.map { e in e.queue.sync { e.isAutoQualityActive } } ?? false }

    /// The engine's Auto runs on Sony's ABR (for tests).
    var isABRActive: Bool { engine.map { e in e.queue.sync { e.isABRActive } } ?? false }

    /// 0…1, applied to the PCM before encoding.
    public var gain: Float = 1 {
        didSet {
            let g = max(0, min(1, gain))
            engine?.queue.async { [engine] in engine?.gain = g }
        }
    }

    public private(set) var stats: StreamStats
    /// Once per second while streaming.
    public var onStats: ((StreamStats) -> Void)?
    /// Every session state change; `error` is set for `.failed`. The pipeline is already stopped for Failed/Closed.
    /// When the Streamer ends the stream itself — the source did not start or failed, or the transport died — it
    /// stops the session (giving the headphones back) and reports `.failed` with that cause instead of `.closed`
    /// (`StreamFailure`, or HBErrorDomain/HBErrorSinkDisconnected for a dead transport); a `.streaming` that the
    /// failure cut short is not reported.
    public var onStateChange: ((HBSessionState, Error?) -> Void)?
    /// The codec changed without a `switchCodec(to:)` call returning it: a switch the session could not start was
    /// reverted (the old codec), or its one retry worked (the new codec).
    public var onCodecChange: ((CodecKind) -> Void)?
    /// How long a switch the session could not start waits before its one retry.
    var codecRetryDelay: TimeInterval = 1

    private let session: HBAVDTPSession
    /// The codec the stream should run: the start codec, then whatever `switchCodec(to:)` last asked for.
    public private(set) var codec: CodecKind
    /// The rate the stream should run at: the start rate, then whatever `reconfigure(sampleRate:)` last asked for —
    /// capped to what the codec can run at (aptX HD: 44.1/48 kHz, so 88.2/96 kHz become 48 kHz).
    public private(set) var sampleRate: LDACSampleRate
    private let makeCodec: CodecFactory
    /// Test seam: link sampler for a transport fd (default: `LinkBacklogMonitor`).
    private let makeLinkSampler: LinkSamplerFactory?
    /// Test seam: Sony's ABR for an LDAC encoder (default: `LDACABR(encoder:)`).
    private let makeABR: ABRFactory?
    private var delegateProxy: SessionDelegateProxy?
    private var source: PCMSource?
    private var engine: StreamEngine?
    private var activity: NSObjectProtocol?
    /// Why the Streamer ended the stream itself; nil otherwise.
    private var failure: Error?
    /// The MTU the engine's encoder was made for (`encoderMTU`); re-checked against the transport at every Streaming.
    private var encoderMTU = Streamer.defaultMTU
    /// A transport MTU too small for LDAC was logged once.
    private var loggedSmallMTU = false

    /// The packet size encoders use while the transport's MTU is unknown: LDAC's minimum (one 2-DH5 packet).
    static let defaultMTU = 679

    /// The MTU to size `codec`'s packets for on a transport whose outgoing MTU is `transportMTU` (0 = unknown:
    /// `defaultMTU`). aptX HD fills it: (mtu − 12) / 6 codewords. LDAC always gets 679: libldac refuses a smaller
    /// MTU and packs for 679 (tx_size = LDACBT_MTU_REQUIRED, 661 payload bytes) whatever larger MTU it is given,
    /// so its encoder is never remade for the MTU alone.
    static func encoderMTU(transportMTU: UInt16, codec: CodecKind) -> Int {
        guard transportMTU > 0, codec == .aptxHD else { return defaultMTU }
        return Int(transportMTU)
    }
    private let log = Logger(subsystem: "HiResBuddy", category: "stream")

    public convenience init(session: HBAVDTPSession, codec: CodecKind = .ldac, sampleRate: LDACSampleRate,
                            quality: LDACQuality) {
        self.init(session: session, codec: codec, sampleRate: sampleRate, quality: quality,
                  makeCodec: { try $0.makeEncoder(sampleRate: $1, quality: $2, mtu: $3) })
    }

    init(session: HBAVDTPSession, codec: CodecKind = .ldac, sampleRate: LDACSampleRate, quality: LDACQuality,
         makeCodec: @escaping CodecFactory, makeLinkSampler: LinkSamplerFactory? = nil, makeABR: ABRFactory? = nil) {
        self.session = session
        self.codec = codec
        self.sampleRate = codec.cappedRate(sampleRate)
        self.quality = quality
        qualityMode = .manual(quality)
        self.makeCodec = makeCodec
        self.makeLinkSampler = makeLinkSampler
        self.makeABR = makeABR
        stats = StreamStats(packets: 0, dropEvents: 0, bitrateKbps: 0, sampleRate: self.sampleRate.rawValue,
                            quality: quality, uptime: 0, bufferSeconds: 0, writeErrors: 0,
                            backpressureTicks: 0, inputOverflows: 0, discardedFrames: 0, codec: codec)
        if self.sampleRate != sampleRate {
            log.info("\(codec.displayName, privacy: .public) cannot run at \(sampleRate.rawValue) Hz: starting at \(self.sampleRate.rawValue) Hz")
        }
    }

    /// Starts the session; the source is started once the session reports Streaming.
    public func start(source: PCMSource) throws {
        guard self.source == nil else { return }
        let startQuality = qualityMode == .auto ? LDACQuality.hq : quality
        encoderMTU = Self.encoderMTU(transportMTU: session.transportMTU, codec: codec)
        let engine = StreamEngine(encoder: try makeCodec(codec, sampleRate, startQuality, encoderMTU), quality: quality,
                                  sampleRate: sampleRate.rawValue, makeLinkSampler: makeLinkSampler,
                                  makeABR: makeABR)
        engine.sinkDelayMs = Int(session.sinkDelayTenthsMs / 10)
        engine.setMode(qualityMode)
        engine.gain = max(0, min(1, gain))
        engine.onStats = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.publish(s) } }
        }
        engine.onTransportDead = { [weak self] why in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.fail(NSError(domain: HBErrorDomain, code: HBSessionError.errorSinkDisconnected.rawValue,
                                       userInfo: [NSLocalizedDescriptionKey: why]))
                }
            }
        }
        self.engine = engine
        self.source = source
        // keeps App Nap from coalescing the 4 ms send timer while streaming in the background
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                         reason: "\(codec.displayName) streaming")
        // The sink's Delay Report (after SET_CONFIGURATION, and whenever its delay changes) is link evidence for ABR.
        session.onSinkDelayReport = { [weak engine] tenths in
            guard let engine else { return }
            engine.queue.async { engine.sinkDelayMs = Int(tenths / 10) }
        }
        let proxy = SessionDelegateProxy { [weak self] state, err in self?.sessionChanged(state, err) }
        delegateProxy = proxy
        session.delegate = proxy
        session.start(withCodec: codec.config, sampleRateBit: sampleRate.avdtpBit)
    }

    /// Follows a new source sample rate: pauses sending, drops the queue, makes a new encoder at `rate` (same quality,
    /// Auto kept), restarts the pre-roll, and has the session renegotiate the stream (`reconfigureWithSampleRateBit:`);
    /// sending resumes when the session is Streaming again (RTP sequence numbers continue). Before Streaming, or
    /// while the session is busy, the rate is stored and applied at the next Streaming.
    /// A rate the codec cannot run at is capped (aptX HD: 88.2/96 kHz → 48 kHz, logged); the source must then be
    /// brought to that rate too (`AudioCapture.limitRates`), or the audio plays at the wrong speed.
    public func reconfigure(sampleRate requested: LDACSampleRate) {
        let rate = codec.cappedRate(requested)
        if rate != requested {
            log.info("\(self.codec.displayName, privacy: .public) cannot run at \(requested.rawValue) Hz: using \(rate.rawValue) Hz")
        }
        guard rate != sampleRate else { return }
        log.info("source rate \(self.sampleRate.rawValue) → \(rate.rawValue) Hz")
        sampleRate = rate
        applyIfNeeded()
    }

    /// Switches the stream to another codec, at the current rate capped to what it can run at: pauses sending, drops
    /// the queue, makes the new encoder (LDAC at hq under Auto, else at the manual quality), and has the session close
    /// and renegotiate the stream on the same link (`switchToCodec:sampleRateBit:` — no takeover, no restore); sending
    /// resumes on the new transport when the session is Streaming again (RTP sequence numbers and timestamps continue).
    /// Before the stream has started the codec is stored and applied at the first Streaming. Once streaming, a session
    /// that cannot start the switch now (busy renegotiating, suspended) reverts `codec` at once (`onCodecChange`) and
    /// the switch is tried once more after `codecRetryDelay`; if that works, `onCodecChange` reports the new codec.
    /// The sink not offering the codec fails the session (HBErrorNoHiResCodec).
    public func switchCodec(to kind: CodecKind) {
        switchCodec(to: kind, retryLeft: true)
    }

    private func switchCodec(to kind: CodecKind, retryLeft: Bool) {
        guard kind != codec, failure == nil else { return }
        log.info("codec \(self.codec.displayName, privacy: .public) → \(kind.displayName, privacy: .public)")
        let (previous, previousRate) = (codec, sampleRate)
        codec = kind
        sampleRate = kind.cappedRate(sampleRate)
        guard let engine, engine.isRunning else { return }   // not streaming yet: applied at the first Streaming
        if applyIfNeeded() {
            if !retryLeft { onCodecChange?(kind) }            // the retry worked: the caller had seen the revert
            return
        }
        codec = previous
        sampleRate = previousRate
        guard retryLeft else {
            log.error("codec switch to \(kind.displayName, privacy: .public) still not possible: staying on \(previous.displayName, privacy: .public)")
            return
        }
        log.info("session busy: codec stays \(previous.displayName, privacy: .public), retrying in \(self.codecRetryDelay) s")
        onCodecChange?(previous)
        DispatchQueue.main.asyncAfter(deadline: .now() + codecRetryDelay) { [weak self] in
            MainActor.assumeIsolated { self?.switchCodec(to: kind, retryLeft: false) }
        }
    }

    /// Brings the engine and the session to `codec` and `sampleRate` when the session can take it now. NO only when a
    /// codec change is due and the session cannot start it now (a rate change is then simply applied at the next
    /// Streaming).
    @discardableResult
    private func applyIfNeeded() -> Bool {
        guard failure == nil, let engine, engine.isRunning else { return true }
        let codecDue = engine.queue.sync { engine.codecKind } != codec
        guard session.state == .streaming, !session.reconfiguring else { return !codecDue }
        let target = sampleRate, kind = codec
        let (currentKind, currentRate, currentQuality) = engine.queue.sync {
            (engine.codecKind, engine.sampleRate, engine.currentQuality)
        }
        guard kind != currentKind || target.rawValue != currentRate else { return true }
        let newCodec = kind != currentKind
        let encoder: any AudioCodec
        // The current transport's MTU; a reopen brings a new transport, re-checked at its Streaming.
        let mtu = Self.encoderMTU(transportMTU: session.transportMTU, codec: kind)
        do {
            let q = newCodec ? (qualityMode == .auto ? LDACQuality.hq : quality) : currentQuality
            encoder = try makeCodec(kind, target, q, mtu)
        } catch {
            fail(StreamFailure.encoderFailed(error))
            return true
        }
        beforeEncoderInstall?()
        let bit = target.avdtpBit
        if newCodec {
            session.switchCodec(to: kind.config, sampleRateBit: bit)
            guard session.reconfiguring else { return false }   // not started: the caller reverts
        } else if session.negotiatedSampleRateBit != bit {
            session.reconfigure(withSampleRateBit: bit)
            guard session.reconfiguring || session.negotiatedSampleRateBit == bit else { return true }   // busy: next time
        }
        // The session pauses us (Suspended) and resumes us (Streaming); pausing here already keeps old packets from
        // reaching the sink after SUSPEND/CLOSE, and new ones from going out before it is renegotiated.
        engine.queue.sync { engine.switchEncoder(encoder, sampleRate: target.rawValue) }
        encoderMTU = mtu
        if !session.reconfiguring { engine.queue.sync { engine.setPaused(false) } }   // nothing to renegotiate
        stats.sampleRate = target.rawValue
        stats.codec = kind
        return true
    }

    /// Remakes the engine's encoder (same codec, rate and quality) when the transport's MTU calls for another packet
    /// size than the one it was made for: at every Streaming, since the transport (and so its MTU) is only known
    /// after OPEN and changes on a reopen. YES when the encoder was replaced (the engine is then paused).
    @discardableResult
    private func fitEncoderToTransport(_ engine: StreamEngine) -> Bool {
        let (kind, hz, q) = engine.queue.sync { (engine.codecKind, engine.sampleRate, engine.currentQuality) }
        let transportMTU = session.transportMTU
        if kind == .ldac, transportMTU > 0, Int(transportMTU) < Self.defaultMTU, !loggedSmallMTU {
            loggedSmallMTU = true
            log.error("transport MTU \(transportMTU) is below LDAC's minimum \(Self.defaultMTU): packets may not fit")
        }
        let mtu = Self.encoderMTU(transportMTU: transportMTU, codec: kind)
        guard mtu != encoderMTU, let rate = LDACSampleRate(rawValue: hz) else { return false }
        let encoder: any AudioCodec
        do { encoder = try makeCodec(kind, rate, q, mtu) } catch {
            log.error("cannot size \(kind.displayName, privacy: .public) for MTU \(mtu): \(String(describing: error), privacy: .public); keeping \(self.encoderMTU)")
            return false
        }
        log.info("transport MTU \(transportMTU): \(kind.displayName, privacy: .public) packets sized for \(mtu) bytes")
        engine.queue.sync { engine.switchEncoder(encoder, sampleRate: hz, renegotiated: false) }
        encoderMTU = mtu
        return true
    }

    /// Stops the source and the writer, then hands the headphones back to macOS (Closed arrives via onStateChange).
    public func stop() {
        stopPipeline()
        session.stopAndRestoreSystemAudio()
    }

    private func sessionChanged(_ state: HBSessionState, _ err: Error?) {
        switch state {
        case .streaming:
            guard failure == nil else { return }
            guard let engine, let source else { break }
            if engine.isRunning {
                // back from Suspended; a reconfigure's reopen fallback brings a new transport
                let fd = session.transportFD
                fitEncoderToTransport(engine)
                engine.queue.sync { engine.resume(fd: fd) }
                applyIfNeeded()   // a rate or codec change that came while the session was busy
            } else {
                let refitted = fitEncoderToTransport(engine)
                engine.queue.sync {
                    engine.start(fd: session.transportFD)
                    if refitted { engine.setPaused(false) }   // the switch paused it
                }
                let ring = engine.input
                source.onFailure { [weak self] error in self?.fail(StreamFailure.sourceFailed(error)) }
                source.start { block in ring.write(block) }   // drained by the engine's send timer
                if let error = source.startError {
                    fail(StreamFailure.captureFailed(error))
                    return   // not streaming after all: the session stop above reports the failure
                }
                applyIfNeeded()   // the rate or codec changed while connecting
            }
        case .suspended:
            if let engine { engine.queue.sync { engine.setPaused(true) } }
        case .failed, .closed:
            stopPipeline()   // synchronously: the transport fd is closed right after this callback
            if let failure {
                onStateChange?(.failed, failure)
                return
            }
        default:
            if failure != nil { return }
        }
        onStateChange?(state, err)
    }

    /// Ends the stream from this side: stops the pipeline and the session (which gives the headphones back); the
    /// session's Closed is then reported as `.failed` with `error`. Once per stream; ignored after it ended.
    private func fail(_ error: Error) {
        guard failure == nil, source != nil else { return }
        failure = error
        log.error("stream failed: \(String(describing: error), privacy: .public)")
        stopPipeline()
        session.stopAndRestoreSystemAudio()
    }

    private func stopPipeline() {
        source?.stop()
        source = nil
        if let engine { engine.queue.sync { engine.stop() } }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func publish(_ s: StreamStats) {
        var s = s
        s.sinkDelayReporting = session.delayReportingConfigured
        stats = s
        onStats?(s)
    }
}

/// HBAVDTPSessionDelegate needs an NSObject; Streamer stays a plain class.
private final class SessionDelegateProxy: NSObject, HBAVDTPSessionDelegate, @unchecked Sendable {
    private let handler: @MainActor (HBSessionState, Error?) -> Void

    init(_ handler: @escaping @MainActor (HBSessionState, Error?) -> Void) {
        self.handler = handler
    }

    func session(_ s: HBAVDTPSession, didChange state: HBSessionState, error err: Error?) {
        MainActor.assumeIsolated { handler(state, err) }
    }
}

/// The sender's counters handed to the link sampler.
struct LinkCounters {
    var writeErrors: Int
    var backpressureTicks: Int
    var queuedSeconds: Double
    var dropEvents: Int
    var overduePackets: Int = 0
    var sinkDelayMs: Int = 0
}

/// Makes the link sampler for a transport fd; the sampler is called on the stream queue.
typealias LinkSamplerFactory = @Sendable (Int32) -> (LinkCounters) -> LinkSample

/// Everything below runs on `queue` only (state is not locked). Internal for tests, which drive it on a fake clock
/// (`now`, `start(fd:timers: false)`, `pump()`, `checkLink()`).
final class StreamEngine: @unchecked Sendable {
    let queue = DispatchQueue(label: "hiresbuddy.stream", qos: .userInteractive)
    var gain: Float = 1
    var onStats: (@Sendable (StreamStats) -> Void)?
    /// Called on `queue`, once, when writes show the transport is gone; the engine has already stopped.
    var onTransportDead: (@Sendable (String) -> Void)?
    private(set) var isRunning = false

    /// 128 stereo frames: LDAC's block, and a whole number of aptX HD codewords (32).
    private static let blockSamples = LDACEncoder.framesPerBlock * 2
    private static let leadSeconds = 0.25
    private static let prerollSeconds = 2 * leadSeconds
    /// Cap on queued audio in every state: the pre-roll target plus 2×lead. (Steady state holds preroll − lead; the
    /// pacer itself drops the backlog once the sender is 2×lead late, but it is not consulted while suspended or
    /// before the first send.)
    private static let maxQueuedSeconds = prerollSeconds + 2 * leadSeconds
    private static let drainSamples = 4096
    /// errno values after which a write can never succeed again.
    private static let deadTransportErrors: Set<Int32> = [EPIPE, ECONNRESET, EBADF, ENOTCONN, ECONNREFUSED]
    /// Back-to-back failed writes for this long also count as a dead transport.
    private static let deadAfterFailingFor = 1.0

    /// Written by the source (any thread, lock-free), drained on `queue` every send tick: 2 s of stereo at 96 kHz.
    let input = PCMRingBuffer(capacity: 2 * 96_000 * 2)
    private var drainBuffer: [Float]

    private let log = Logger(subsystem: "HiResBuddy", category: "stream")
    private var encoder: any AudioCodec
    /// The last quality set (manual or by Auto): kept across an aptX HD stretch, which has no quality of its own.
    private var storedQuality: LDACQuality
    private var mode: QualityMode = .manual(.hq)
    private(set) var sampleRate: Int
    private var pacer: StreamPacer
    /// Pacer drop events of the pacers replaced by rate switches (stats and the link sampler see the total).
    private var earlierDropEvents = 0
    private var dropEvents: Int { earlierDropEvents + pacer.dropEvents }
    private var packetizer = RTPPacketizer()
    private var fd: Int32 = -1
    private var pending: [Float] = []
    private var scratch: [Float]
    private var queued: [(rtp: [UInt8], frames: Int, payload: Int)] = []
    private var queuedFrames = 0
    /// RTP timestamp clock: samples per channel packetized so far (continues across rate switches).
    private var samplesPacketized = 0
    private var framesSent = 0
    private var pacerStarted = false
    private var framesAtPacerStart = 0
    private var paused = false
    private var sendTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var startTime = 0.0
    private var packets = 0
    private var writeErrors = 0
    private var backpressureTicks = 0
    private var loggedWriteError = false
    private var loggedEncodeError = false
    private var discardedFrames = 0
    private var discardedSeconds = 0.0
    private var lostFrames = 0
    private var lostSeconds = 0.0
    private var failingSince: Double?   // first of the current run of failed writes
    private var windowBytes = 0
    private var windowStart = 0.0
    private let makeLinkSampler: LinkSamplerFactory
    /// The engine's clock (seconds): pacing, warm-ups, stats.
    private let now: @Sendable () -> Double
    private var sampleLink: ((LinkCounters) -> LinkSample)?
    private var linkTimer: DispatchSourceTimer?
    private var lastBacklog = 0
    /// Under `.auto` with LDAC: Sony's ABR, driven by `abrDepth` every link sample.
    private var abr: LDACABR?
    private var abrDepth = ABRQueueDepth()
    /// No ABR decision before this — the pre-roll and 1 s after its burst goes out, at every (re)start — except on a
    /// pacer drop. ABR still sees every sample (`enabled: false`): libldac wants its Proc every interval.
    private var abrWarmUntil = -Double.infinity
    /// After a collapse (ABR stepped down, or a pacer drop): the highest quality ABR may use until `ceilingUntil` —
    /// one step below the quality that was playing when it began. Sony's cadence alone climbs back to the quality
    /// that collapsed within ~30 s, and a stalling link collapses there again.
    private var ceiling: LDACQuality?
    private var ceilingUntil = -Double.infinity
    /// How long the next ceiling holds: `ceilingHoldSeconds`, doubled (up to `ceilingMaxHoldSeconds`) by each
    /// collapse under a ceiling or within `ceilingBackoffWindow` after one lifted.
    private var ceilingHold = StreamEngine.ceilingHoldSeconds
    private var ceilingLiftedAt = -Double.infinity
    /// Collapses that began at hq since the last manual pick. After `hqCollapsesBeforeRetire` of them, every later
    /// collapse at hq holds for `ceilingMaxHoldSeconds`: a link that keeps stalling at 990 kbps also plays it as garbage
    /// with an empty TX queue (4 min of it on the XM4, 2026-10-19), which ABR's queue depth cannot see.
    private var hqCollapses = 0
    /// Last periodic link line under ABR: every `linkReportInterval`, what the depth sensor sees even when ABR
    /// decides nothing, so a stretch of garbage at an empty queue leaves a trace in the log.
    private var linkReportAt = -Double.infinity
    static let linkReportInterval = 5.0
    /// When the current collapse began: its later steps within `collapseBurstSeconds` are the same collapse.
    private var collapseAt = -Double.infinity
    static let ceilingHoldSeconds = 60.0
    static let ceilingMaxHoldSeconds = 600.0
    static let ceilingBackoffWindow = 600.0
    static let hqCollapsesBeforeRetire = 3
    static let collapseBurstSeconds = 1.0
    private let makeABR: ABRFactory
    /// Set while the quality mode is `.auto` and ABR is not available (not LDAC's encoder, or ABR failed to set up).
    private var autoQuality: AutoQualityController?
    /// The sink's playback delay from its last Delay Report, in ms (0: unknown); set from the main queue's callback.
    var sinkDelayMs = 0
    private static let linkSampleIntervalMs = 100
    private static let linkSampleInterval = DispatchTimeInterval.milliseconds(linkSampleIntervalMs)
    /// Queued packets count as overdue (transport backlog, for ABR) once due for longer than this: more than two
    /// 4 ms send ticks, so timer jitter on a healthy link reads as an empty TX queue.
    private static let overdueGrace = 0.010

    init(encoder: any AudioCodec, quality: LDACQuality, sampleRate: Int, makeLinkSampler: LinkSamplerFactory? = nil,
         makeABR: ABRFactory? = nil,
         now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.encoder = encoder
        self.makeABR = makeABR ?? { try LDACABR(encoder: $0, intervalMs: StreamEngine.linkSampleIntervalMs) }
        storedQuality = (encoder as? QualityAdjustable)?.quality ?? quality
        self.sampleRate = sampleRate
        self.now = now
        self.makeLinkSampler = makeLinkSampler ?? { fd in
            let monitor = LinkBacklogMonitor(fd: fd, now: now)
            return { c in
                monitor.sample(writeErrors: c.writeErrors, backpressureTicks: c.backpressureTicks,
                               queuedSeconds: c.queuedSeconds, dropEvents: c.dropEvents,
                               overduePackets: c.overduePackets, sinkDelayMs: c.sinkDelayMs)
            }
        }
        // Transmission starts 2×lead after the first packet: lead goes out at once (the sink's cushion), and lead
        // stays queued here so that source/scheduling jitter below that is absorbed instead of reaching the sink.
        pacer = Self.makePacer(sampleRate: sampleRate, samplesPerFrame: encoder.samplesPerFrame, now: now)
        scratch = [Float](repeating: 0, count: Self.blockSamples)
        drainBuffer = [Float](repeating: 0, count: Self.drainSamples)
    }

    private static func makePacer(sampleRate: Int, samplesPerFrame: Int, now: @escaping () -> Double) -> StreamPacer {
        StreamPacer(sampleRate: sampleRate, samplesPerFrame: samplesPerFrame, leadSeconds: leadSeconds,
                    prerollSeconds: prerollSeconds, now: now)
    }

    var currentQuality: LDACQuality { (encoder as? QualityAdjustable)?.quality ?? storedQuality }
    var codecKind: CodecKind { encoder.kind }
    var autoCurrent: LDACQuality? { abr != nil ? currentQuality : autoQuality?.current }

    /// Test seam: Auto steps down one level — ABR: a dangerous-trend depth (5 packets, growing); the controller: a
    /// write-error sample pair.
    func forceAutoStepDown() {
        if let abr {
            if let q = abr.process(txQueueDepth: 5, enabled: true) { storedQuality = q }
            return
        }
        guard let auto = autoQuality else { return }
        let t = now()
        _ = auto.observe(LinkSample(backlogBytes: 0, writeErrors: 0, backpressureTicks: 0, queuedSeconds: 0,
                                    dropEvents: 0, at: t))
        if let q = auto.observe(LinkSample(backlogBytes: 0, writeErrors: 1, backpressureTicks: 0, queuedSeconds: 0,
                                           dropEvents: 0, at: t)) {
            setQuality(q)
        }
    }

    /// A new source rate or codec: paused until `resume(fd:)`; what is queued or pending (old encoder) is dropped,
    /// the pacer is rebuilt for the new rate and the pre-roll starts over on resume. Counters, the RTP sequence and
    /// timestamps carry on. Same codec: the quality (Auto's included) carries over. Another codec: Auto restarts on
    /// LDAC (from the new encoder's hq) and stops under aptX HD. `renegotiated` false (the same stream, only resized
    /// for the transport's MTU): the sink's delay and its floor are kept.
    func switchEncoder(_ encoder: any AudioCodec, sampleRate: Int, renegotiated: Bool = true) {
        setPaused(true)
        discardQueue()   // never sent (old encoder): counted, and the sink sees the sequence continue
        discard(pcmFrames: pending.count / 2)
        pending.removeAll(keepingCapacity: true)
        let sameCodec = encoder.kind == self.encoder.kind
        // The encoder was made on the main queue from a snapshot of the quality; Auto may have stepped since.
        let wanted = autoQuality?.current ?? currentQuality
        let hadABR = abr != nil
        self.encoder = encoder
        abr = nil   // it drives the old encoder's handle
        // the session renegotiates the stream: its Delay Reports start over (the session cleared its value too)
        if renegotiated {
            abrDepth.resetDelayFloor()
            sinkDelayMs = 0
        }
        if sameCodec {
            if (encoder as? QualityAdjustable)?.quality != wanted { setQuality(wanted) }
            if hadABR { setMode(mode) }   // ABR again, on the new encoder (the queue was cleared: fresh history)
        } else {
            autoQuality = nil
            setMode(mode)
        }
        self.sampleRate = sampleRate
        earlierDropEvents += pacer.dropEvents
        pacer = Self.makePacer(sampleRate: sampleRate, samplesPerFrame: encoder.samplesPerFrame, now: now)
        pacerStarted = false
    }

    /// Back to Streaming. The transport may be a new socket (a reconfigure that reopened the stream) even under the
    /// same fd number, so it is always set up again (non-blocking, no SIGPIPE) and the link sampler rebuilt.
    func resume(fd newFD: Int32) {
        if isRunning, newFD >= 0 {
            if newFD != fd { log.info("transport moved to fd \(newFD)") }
            prepare(newFD)
            sampleLink = makeLinkSampler(newFD)
            failingSince = nil
        }
        setPaused(false)
    }

    private func prepare(_ fd: Int32) {
        self.fd = fd
        // Non-blocking: a full transport must not stall this queue (stop() and the session callbacks sync onto it).
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var one: Int32 = 1   // a dead transport must report EPIPE, not kill the process with SIGPIPE
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// `timers: false` (tests): nothing runs by itself; the caller drives `pump()` and `checkLink()`.
    func start(fd: Int32, timers: Bool = true) {
        prepare(fd)
        isRunning = true
        startTime = now()
        windowStart = startTime
        sampleLink = makeLinkSampler(fd)
        guard timers else { return }
        sendTimer = makeTimer(every: .milliseconds(4)) { $0.pump() }
        statsTimer = makeTimer(every: .seconds(1), firstAfter: .seconds(1)) { $0.reportStats() }
        linkTimer = makeTimer(every: Self.linkSampleInterval, firstAfter: Self.linkSampleInterval) { $0.checkLink() }
    }

    func stop() {
        isRunning = false
        sendTimer?.cancel()
        statsTimer?.cancel()
        linkTimer?.cancel()
        sendTimer = nil
        statsTimer = nil
        linkTimer = nil
        sampleLink = nil
        fd = -1
        queued.removeAll()
        queuedFrames = 0
    }

    /// Suspended: nothing is written or encoded; what the source keeps feeding is drained and discarded. On resume
    /// the backlog is dropped (it is stale) and pacing restarts with a fresh preroll.
    func setPaused(_ p: Bool) {
        guard p != paused else { return }
        paused = p
        if !p {
            discardQueue()
            discard(pcmFrames: pending.count / 2)
            pending.removeAll(keepingCapacity: true)
            pacerStarted = false
            autoQuality?.streamRestarted()   // the pause was neither quiet nor congestion (again at the next send)
            abr?.reset()                     // the TX queue was cleared: ABR's history starts over
            abrDepth.reset()
        }
    }

    /// `.auto` keeps an existing ABR or controller (and its history); `.manual` drops it and applies the quality.
    /// Auto on LDAC's encoder runs Sony's ABR; only when ABR cannot be set up (or the encoder is another adjustable
    /// codec) does `AutoQualityController` run instead. A codec without quality levels (aptX HD) runs neither; the
    /// mode is remembered for the next encoder.
    func setMode(_ mode: QualityMode) {
        self.mode = mode
        switch mode {
        case .auto:
            guard let adjustable = encoder as? QualityAdjustable else { autoQuality = nil; abr = nil; return }
            guard abr == nil, autoQuality == nil else { return }
            if let ldac = encoder as? LDACEncoder {
                do {
                    abr = try makeABR(ldac)
                    abrDepth.reset()
                    if pacerStarted { abrWarmUntil = now() + AutoQualityController.warmUp }   // mid-stream
                    return
                } catch {
                    log.error("LDAC ABR unavailable (\(String(describing: error), privacy: .public)): Auto falls back to its own controller")
                }
            }
            autoQuality = AutoQualityController(now: now,
                                                start: adjustable.quality,
                                                queueTarget: Self.prerollSeconds - Self.leadSeconds)
            if pacerStarted { autoQuality?.streamRestarted() }
        case .manual(let q):
            autoQuality = nil
            abr = nil
            clearCeiling()
            setQuality(q)
        }
    }

    var isAutoQualityActive: Bool { autoQuality != nil || abr != nil }
    var isABRActive: Bool { abr != nil }

    /// Every 100 ms while sending: samples the link and, under `.auto`, lets the controller switch the quality.
    /// Not while suspended or before the first send (nothing is written then, so the link says nothing).
    func checkLink() {
        guard isRunning, !paused, pacerStarted, let sampleLink else { return }
        let s = sampleLink(LinkCounters(writeErrors: writeErrors, backpressureTicks: backpressureTicks,
                                        queuedSeconds: queuedSeconds, dropEvents: dropEvents,
                                        overduePackets: overduePackets, sinkDelayMs: sinkDelayMs))
        lastBacklog = s.backlogBytes
        if let abr { return runABR(abr, s) }
        guard let auto = autoQuality, let q = auto.observe(s) else { return }
        log.notice("auto quality: \(String(describing: self.currentQuality), privacy: .public) → \(String(describing: q), privacy: .public) (backlog \(s.backlogBytes) B, backpressure \(self.backpressureTicks), drops \(s.dropEvents), write errors \(self.writeErrors), queued \(s.queuedSeconds, format: .fixed(precision: 2)) s)")
        setQuality(q)
    }

    /// One ABR step on a link sample. During the warm-up after a (re)start ABR only records the depth (`enabled:
    /// false`) — the pre-roll goes out as a burst — unless the sample shows a pacer drop.
    ///
    /// A collapse — ABR stepping down, or a pacer drop — sets a ceiling one step below the quality that was playing
    /// when it began (its later steps within `collapseBurstSeconds` are the same collapse). A collapse at or below an
    /// active ceiling lowers it one step below the quality playing. The ceiling holds `ceilingHoldSeconds`, doubled
    /// (up to `ceilingMaxHoldSeconds`) by every collapse under a ceiling or within `ceilingBackoffWindow` after the
    /// last one lifted; a later collapse starts over at `ceilingHoldSeconds`. A manual pick clears it all; a codec
    /// or encoder switch keeps it (the link is the same). At the ceiling a sample with nothing queued is only
    /// recorded (ABR could only step up on it); should ABR still end up above the ceiling, the quality is put back.
    private func runABR(_ abr: LDACABR, _ s: LinkSample) {
        let depth = abrDepth.depth(for: s)
        let before = currentQuality
        if s.at - linkReportAt >= Self.linkReportInterval {
            linkReportAt = s.at
            log.notice("link (ABR): \(String(describing: before), privacy: .public), TX depth \(depth): overdue \(s.overduePackets), backlog \(s.backlogBytes) B, backpressure \(self.backpressureTicks), drops \(s.dropEvents), sink delay \(s.sinkDelayMs) ms\(self.ceiling.map { ", at most \(String(describing: $0))" } ?? "", privacy: .public)")
        }
        if ceiling != nil, s.at >= ceilingUntil {
            ceiling = nil
            ceilingLiftedAt = s.at
            log.notice("auto quality (ABR): ceiling lifted")
        }
        if abrDepth.lastSampleDropped { collapse(at: s.at, playing: before, pacerDrop: true) }
        let warming = s.at < abrWarmUntil && !abrDepth.lastSampleDropped
        let atCeiling = ceiling.map { before.ladderIndex <= $0.ladderIndex } ?? false
        let enabled = !warming && !(atCeiling && depth == 0)
        if let q = abr.process(txQueueDepth: depth, enabled: enabled) {
            storedQuality = q
            log.notice("auto quality (ABR): \(String(describing: before), privacy: .public) → \(String(describing: q), privacy: .public) (TX depth \(depth): overdue \(s.overduePackets), backlog \(s.backlogBytes) B, backpressure \(self.backpressureTicks), drops \(s.dropEvents), sink delay \(s.sinkDelayMs) ms)")
            if q.ladderIndex > before.ladderIndex { collapse(at: s.at, playing: before, pacerDrop: false) }
        }
        if let ceiling, currentQuality.ladderIndex < ceiling.ladderIndex {
            let above = currentQuality
            setQuality(ceiling)
            log.notice("auto quality (ABR): \(String(describing: above), privacy: .public) → \(String(describing: ceiling), privacy: .public) (held at the ceiling)")
        }
    }

    /// A collapse began on this sample (or continues: then nothing changes) while `before` was playing.
    private func collapse(at t: Double, playing before: LDACQuality, pacerDrop: Bool) {
        guard t - collapseAt >= Self.collapseBurstSeconds else { return }   // the same burst
        collapseAt = t
        if ceiling != nil || t - ceilingLiftedAt <= Self.ceilingBackoffWindow {
            ceilingHold = min(ceilingHold * 2, Self.ceilingMaxHoldSeconds)
        } else {
            ceilingHold = Self.ceilingHoldSeconds
        }
        var retired = false
        if before == .hq {
            hqCollapses += 1
            if hqCollapses > Self.hqCollapsesBeforeRetire {
                ceilingHold = Self.ceilingMaxHoldSeconds
                retired = true
            }
        }
        var next = before.ladderStepDown
        if let held = ceiling, held.ladderIndex > next.ladderIndex { next = held }   // never raised by a collapse
        ceiling = next
        ceilingUntil = t + ceilingHold
        let what = pacerDrop ? "pacer drop" : "link stalled"
        let why = retired ? " (hq collapsed \(hqCollapses) times: retired)" : ""
        log.notice("auto quality (ABR): \(what, privacy: .public) at \(String(describing: before), privacy: .public): at most \(String(describing: next), privacy: .public) for \(Int(self.ceilingHold)) s\(why, privacy: .public)")
    }

    private func clearCeiling() {
        ceiling = nil
        ceilingUntil = -.infinity
        ceilingHold = Self.ceilingHoldSeconds
        ceilingLiftedAt = -.infinity
        collapseAt = -.infinity
        hqCollapses = 0
    }

    /// Packets queued here that the pacer wanted out more than `overdueGrace` ago (0 before the first send).
    var overduePackets: Int {
        guard pacerStarted else { return 0 }
        let late = pacer.overdueSeconds(framesAlreadySent: framesSent - framesAtPacerStart) - Self.overdueGrace
        guard late > 0 else { return 0 }
        let secondsPerFrame = Double(encoder.samplesPerFrame) / Double(sampleRate)
        var count = 0, ahead = 0.0
        for p in queued {
            guard ahead < late else { break }
            count += 1
            ahead += Double(p.frames) * secondsPerFrame
        }
        return count
    }

    func setQuality(_ q: LDACQuality) {
        guard let adjustable = encoder as? QualityAdjustable else { storedQuality = q; return }
        do {
            try adjustable.setQuality(q)
            storedQuality = q
        } catch { log.error("quality switch to \(String(describing: q)) failed: \(error)") }
    }

    /// Cuts the block into 128-frame chunks, applies gain, encodes, and queues RTP packets.
    func ingest(_ samples: UnsafeBufferPointer<Float>) {
        guard isRunning else { return }
        pending.append(contentsOf: samples)
        var offset = 0
        while pending.count - offset >= Self.blockSamples {
            for i in 0..<Self.blockSamples { scratch[i] = pending[offset + i] * gain }
            offset += Self.blockSamples
            let packet: EncodedPacket?
            do {
                packet = try scratch.withUnsafeBufferPointer { try encoder.encode($0) }
            } catch {
                if !loggedEncodeError { log.error("encode failed: \(error)") }
                loggedEncodeError = true
                continue
            }
            guard let packet else { continue }
            let rtp = packetizer.packet(for: packet, timestamp: UInt32(truncatingIfNeeded: samplesPacketized))
            samplesPacketized += packet.frames * encoder.samplesPerFrame
            queued.append((rtp, packet.frames, packet.bytes.count))
            queuedFrames += packet.frames
        }
        pending.removeFirst(offset)
        trimQueue()
    }

    /// Drops the oldest packets while more than maxQueuedSeconds of audio is queued. The packets still queued take
    /// over the dropped ones' sequence numbers (the sink sees the sequence continue); timestamps are kept.
    private func trimQueue() {
        let maxFrames = Int(Self.maxQueuedSeconds * Double(sampleRate)) / encoder.samplesPerFrame
        var dropped = 0
        while queuedFrames > maxFrames, let first = queued.first {
            queued.removeFirst()
            queuedFrames -= first.frames
            discard(pcmFrames: first.frames * encoder.samplesPerFrame)
            dropped += 1
        }
        guard dropped > 0 else { return }
        let shift = UInt16(truncatingIfNeeded: dropped)
        for i in queued.indices {
            let seq = (UInt16(queued[i].rtp[2]) << 8 | UInt16(queued[i].rtp[3])) &- shift
            queued[i].rtp[2] = UInt8(seq >> 8)
            queued[i].rtp[3] = UInt8(seq & 0xff)
        }
        packetizer.unsend(dropped)
    }

    /// Throws away everything queued (never sent). Their sequence numbers are taken back, so the sink sees the
    /// sequence continue; their timestamps are not: the RTP clock keeps running over the discarded audio, so the
    /// next packet's timestamp is ahead by exactly what was discarded and the sink's clock stays monotonic.
    private func discardQueue() {
        discard(pcmFrames: queuedFrames * encoder.samplesPerFrame)
        packetizer.unsend(queued.count)
        queued.removeAll()
        queuedFrames = 0
    }

    /// Counts audio thrown away, in PCM frames per channel at the current rate. `lost` false: drained while the
    /// sink had suspended the stream — counted as discarded only (nothing plays then anyway).
    private func discard(pcmFrames: Int, lost: Bool = true) {
        let seconds = Double(pcmFrames) / Double(sampleRate)
        discardedFrames += pcmFrames
        discardedSeconds += seconds
        if lost {
            lostFrames += pcmFrames
            lostSeconds += seconds
        }
    }

    /// Moves everything the source has delivered so far into the encoder; while paused it is discarded unencoded.
    private func drainInput() {
        while true {
            let n = drainBuffer.withUnsafeMutableBufferPointer { input.read(into: $0) }
            if n == 0 { return }
            if paused {
                discard(pcmFrames: n / 2, lost: false)
                continue
            }
            drainBuffer.withUnsafeBufferPointer { ingest(UnsafeBufferPointer(rebasing: $0[0..<n])) }
        }
    }

    func pump() {
        guard isRunning else { return }
        drainInput()
        guard !paused, fd >= 0 else { return }
        while let next = queued.first {
            if !pacerStarted {
                pacer.start()
                pacerStarted = true
                framesAtPacerStart = framesSent
                autoQuality?.streamRestarted()   // the pre-roll goes out as a burst: warm-up
                abrWarmUntil = now() + Self.prerollSeconds + AutoQualityController.warmUp   // 1 s after the burst
            }
            let drops = pacer.dropEvents
            let due = pacer.shouldSend(framesAlreadySent: framesSent - framesAtPacerStart)
            if pacer.dropEvents != drops {
                // The sender stalled: drop the backlog instead of bursting it (latency must not accumulate), and
                // re-arm the pre-roll. Without it sending would go on in real time with nothing queued and no lead
                // at the sink, so every later hiccup would be heard; this way the sink gets one ~0.5 s gap and
                // then its cushion back. Auto sees the drop and the refill (not quiet; warm-up at the restart).
                discardQueue()
                pacerStarted = false
                autoQuality?.streamDropped()
                return
            }
            guard due else { return }
            let written = next.rtp.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            let err = written < 0 ? errno : 0
            if written < 0 && (err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS) {
                backpressureTicks += 1   // transport full: keep the packet for the next tick
                return
            }
            if written == next.rtp.count {
                packets += 1
                windowBytes += next.payload
                failingSince = nil
            } else {
                writeErrors += 1
                if !loggedWriteError {
                    log.error("transport write \(written)/\(next.rtp.count) bytes, errno \(err)")
                    loggedWriteError = true
                }
                let t = now()
                if failingSince == nil { failingSince = t }
                if Self.deadTransportErrors.contains(err) {
                    return transportDied("transport write failed: \(String(cString: strerror(err))) (errno \(err))")
                }
                if let since = failingSince, t - since >= Self.deadAfterFailingFor {
                    return transportDied("transport writes failing for \(Self.deadAfterFailingFor) s (errno \(err))")
                }
            }
            queued.removeFirst()
            queuedFrames -= next.frames
            framesSent += next.frames
        }
    }

    private func transportDied(_ why: String) {
        log.error("\(why, privacy: .public): stopping the stream")
        stop()
        onTransportDead?(why)
    }

    /// Audio encoded and waiting to be sent, in seconds.
    var queuedSeconds: Double { Double(queuedFrames * encoder.samplesPerFrame) / Double(sampleRate) }

    private func reportStats() {
        let t = now()
        let s = snapshot(at: t)
        windowBytes = 0
        windowStart = t
        onStats?(s)
    }

    /// The stats as of `now` (the bitrate over the window since the last report).
    func snapshot(at now: Double) -> StreamStats {
        let elapsed = max(now - windowStart, 0.001)
        return StreamStats(
            packets: packets,
            dropEvents: dropEvents,
            bitrateKbps: Int((Double(windowBytes) * 8 / 1000 / elapsed).rounded()),
            sampleRate: sampleRate,
            quality: currentQuality,
            uptime: now - startTime,
            bufferSeconds: queuedSeconds,
            writeErrors: writeErrors,
            backpressureTicks: backpressureTicks,
            inputOverflows: input.overflows,
            discardedFrames: discardedFrames,
            discardedSeconds: discardedSeconds,
            lostFrames: lostFrames,
            lostSeconds: lostSeconds,
            codec: encoder.kind,
            nominalBitrateKbps: encoder.nominalBitrateKbps,
            autoQuality: isAutoQualityActive,
            backlogBytes: lastBacklog,
            sinkDelayMs: sinkDelayMs)
    }

    private func makeTimer(every interval: DispatchTimeInterval, firstAfter delay: DispatchTimeInterval = .never,
                           _ tick: @escaping (StreamEngine) -> Void) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: queue)
        let first: DispatchTime = delay == .never ? .now() : .now() + delay
        t.schedule(deadline: first, repeating: interval, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in if let self { tick(self) } }
        t.resume()
        return t
    }
}

extension LDACQuality {
    /// Position on libldac's ladder, best first: hq 0, sq 1, q0 2, q1 3, mq 4.
    var ladderIndex: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    /// One step towards connection on the ladder (mq stays mq).
    var ladderStepDown: LDACQuality { Self.allCases[min(ladderIndex + 1, Self.allCases.count - 1)] }
}
