import LDACEncoder
import os

/// The quality an LDAC stream plays at: the user's pick or, under `.auto`, what the link carries.
///
/// The engine gathers the evidence (`LinkSample`) and this module judges it: the mode, the pick, Sony's ABR and
/// everything Auto remembers of the link are in here. It changes the encoder itself (ABR works on the encoder's own
/// handle), so use it only on the queue that encodes. A codec without quality levels (aptX HD) is left alone; the mode
/// is kept for the next LDAC encoder.
///
/// Auto runs Sony's ABR (`LDACABR`) on the depth of the transmit queue (`ABRQueueDepth`), under a ceiling:
/// - A collapse — ABR stepping down, or a pacer drop — sets the ceiling one step below the quality that was playing
///   when it began. Sony's cadence alone climbs back to that quality within ~30 s, and a link that could not carry it
///   collapses there again. A collapse never raises a ceiling that is already lower.
/// - The ceiling holds for `firstHold`; the hold doubles, up to `longestHold`, with every collapse under a ceiling or
///   within `recurrenceWindow` after one lifted. A later collapse starts over.
/// - hq is retired after `hqCollapsesBeforeRetirement` collapses there: each further one holds for `longestHold`. A
///   link that keeps collapsing at 990 kbps also plays it as garbage with an empty transmit queue (4 min of it on the
///   XM4, 2026-10-19), which ABR's queue depth cannot see.
/// - Below hq a short block (`ABRQueueDepth.shortBlock`) is forgiven: nobody hears it. At hq it counts, because it is
///   all the warning there may be of that garbage.
/// - A manual pick forgets all of it. Another encoder or codec does not: the link is the same.
final class StreamQuality {
    /// `judge` is due this often while sending; ABR counts its times in these samples.
    static let sampleIntervalMs = 100
    /// No decision until this long after the pre-roll has gone out as a burst, or after Auto was switched on.
    private static let warmUp = 1.0
    /// The burst after the pre-roll does not count while it is on course to be out within this time: at 990 kbps it can
    /// take more than 2 s on a link that keeps up (XM3, 2026-12-23).
    private static let burstTime = 4.0
    /// ABR's further steps down within this time belong to the collapse that began them.
    private static let collapseDuration = 1.0
    private static let firstHold = 60.0
    private static let longestHold = 600.0
    private static let recurrenceWindow = 600.0
    private static let hqCollapsesBeforeRetirement = 3
    private static let linkReportInterval = 5.0

    /// What Auto remembers of the link since the last manual pick.
    private struct Collapses {
        /// The highest quality ABR may use, until `ceilingUntil`.
        var ceiling: LDACQuality?
        var ceilingUntil = -Double.infinity
        var liftedAt = -Double.infinity
        /// How long the last ceiling was set to hold.
        var hold = StreamQuality.firstHold
        var lastBeganAt = -Double.infinity
        var atHQ = 0
    }

    private let log = Logger(subsystem: "HiResBuddy", category: "stream")
    private let now: () -> Double
    private var encoder: any AudioCodec
    private var mode: QualityMode
    /// The last quality set, by hand or by Auto: what `current` says while the encoder has none of its own.
    private var stored: LDACQuality
    /// Set while Auto decides; drives `encoder`.
    private var abr: LDACABR?
    private var queueDepth = ABRQueueDepth()
    private var warmUntil = -Double.infinity
    /// The burst after the pre-roll, until it has gone out or has fallen off course.
    private var burst: (seconds: Double, from: Double)?
    private var collapses = Collapses()
    private var linkReportAt = -Double.infinity

    /// Starts at the encoder's quality, as a manual pick; `quality` stands in when the codec has none. `now` is the
    /// clock the samples' `at` is taken from.
    init(encoder: any AudioCodec, quality: LDACQuality, now: @escaping () -> Double) {
        self.encoder = encoder
        self.now = now
        stored = (encoder as? LDACEncoder)?.quality ?? quality
        mode = .manual(stored)
    }

    var current: LDACQuality { (encoder as? LDACEncoder)?.quality ?? stored }

    /// Auto is deciding now: the mode is `.auto`, the codec has quality levels, and ABR could be set up.
    var isAuto: Bool { abr != nil }

    /// `.manual` applies the pick and forgets what Auto remembers. `.auto` goes on from the current quality; asking
    /// for it again changes nothing.
    func setMode(_ mode: QualityMode) {
        self.mode = mode
        switch mode {
        case .manual(let pick):
            abr = nil
            collapses = Collapses()
            apply(pick)
        case .auto:
            startABR()
        }
    }

    /// The stream encodes with `encoder` from now on. The same codec goes on at the current quality, whatever the new
    /// encoder was made at; another codec at the pick or, under `.auto`, from the new encoder's own quality.
    /// `renegotiated`: the session set the stream up anew, so the sink's delay reports start over.
    func use(_ encoder: any AudioCodec, renegotiated: Bool) {
        let sameCodec = encoder.kind == self.encoder.kind
        let playing = current
        self.encoder = encoder
        abr = nil   // it drives the old encoder's handle
        if renegotiated { queueDepth.resetDelayFloor() }
        if sameCodec, current != playing { apply(playing) }
        setMode(mode)
    }

    /// The first packet after a (re)start is about to go out, with `preroll` seconds of audio behind it: that burst
    /// fills the transmit queue without saying anything about the link. The first `burst` seconds of it go out at once.
    func sendingStarts(preroll: Double, burst: Double) {
        let from = now() + preroll
        warmUntil = from + Self.warmUp
        self.burst = (burst, from)
    }

    /// The stream resumes after a pause with an empty queue: what came before is no longer evidence.
    func queueCleared() {
        abr?.reset()
        queueDepth.reset()
    }

    /// One look at the link, every `sampleIntervalMs` while sending: under Auto, ABR takes its step on it.
    ///
    /// libldac wants its Proc at every interval, so a sample that may not change the quality is still recorded
    /// (`enabled: false`): during the warm-up, unless it shows a pacer drop, and at the ceiling with nothing queued,
    /// when ABR could only step up. The starting burst is recorded as an empty queue, to stay out of ABR's average.
    func judge(_ sample: LinkSample) {
        guard let abr else { return }
        let before = current
        let depth = queueDepth.depth(for: sample, forgivingShortBlocks: before != .hq)
        let dropped = queueDepth.lastSampleDropped
        func evidence() -> String {
            "TX depth \(depth): overdue \(sample.overduePackets), backlog \(sample.backlogBytes) B, backpressure \(sample.backpressureTicks), drops \(sample.dropEvents), sink delay \(sample.sinkDelayMs) ms, behind \(Int((sample.furthestBehind * 1000).rounded())) ms"
        }

        if sample.at - linkReportAt >= Self.linkReportInterval {
            // what the depth sensor sees even when ABR decides nothing: garbage at an empty queue leaves a trace
            linkReportAt = sample.at
            let atMost = collapses.ceiling.map { ", at most \($0)" } ?? ""
            log.notice("link (ABR): \(String(describing: before), privacy: .public), \(evidence(), privacy: .public)\(atMost, privacy: .public)")
        }
        if collapses.ceiling != nil, sample.at >= collapses.ceilingUntil {
            collapses.ceiling = nil
            collapses.liftedAt = sample.at
            log.notice("auto quality (ABR): ceiling lifted")
        }
        if dropped { collapse(at: sample.at, playing: before, pacerDrop: true) }

        let bursting = isBurstGoingOut(sample, depth: depth) && !dropped
        let warming = (sample.at < warmUntil || bursting) && !dropped
        let atCeiling = collapses.ceiling.map { before.ladderIndex <= $0.ladderIndex } ?? false
        if let next = abr.process(txQueueDepth: bursting ? 0 : min(depth, ABRQueueDepth.critical), enabled: !warming && !(atCeiling && depth == 0)) {
            stored = next
            log.notice("auto quality (ABR): \(String(describing: before), privacy: .public) → \(String(describing: next), privacy: .public) (\(evidence(), privacy: .public))")
            if next.ladderIndex > before.ladderIndex { collapse(at: sample.at, playing: before, pacerDrop: false) }
        }
        // an LDAC encoder fresh from an aptX HD stretch starts at hq, ceiling or not
        if let ceiling = collapses.ceiling, current.ladderIndex < ceiling.ladderIndex {
            let above = current
            apply(ceiling)
            log.notice("auto quality (ABR): \(String(describing: above), privacy: .public) → \(String(describing: ceiling), privacy: .public) (held at the ceiling)")
        }
    }

    /// What `sample` shows waiting is the starting burst. After the warm-up, only while no more of it is left than if
    /// it went out evenly over `burstTime`.
    private func isBurstGoingOut(_ sample: LinkSample, depth: Int) -> Bool {
        guard let burst, sample.at >= burst.from else { return false }
        let timeLeft = 1 - (sample.at - burst.from) / Self.burstTime
        let onCourse = timeLeft > 0 && (sample.at < warmUntil || sample.furthestBehind < burst.seconds * timeLeft)
        if !onCourse || depth == 0 { self.burst = nil }   // too slow, or all of it has gone
        return onCourse
    }

    /// The link could not carry `quality`: a new collapse, or the last one going on (then nothing changes).
    private func collapse(at t: Double, playing quality: LDACQuality, pacerDrop: Bool) {
        guard t - collapses.lastBeganAt >= Self.collapseDuration else { return }
        collapses.lastBeganAt = t
        let recurs = collapses.ceiling != nil || t - collapses.liftedAt <= Self.recurrenceWindow
        collapses.hold = recurs ? min(collapses.hold * 2, Self.longestHold) : Self.firstHold
        if quality == .hq { collapses.atHQ += 1 }
        let retired = quality == .hq && collapses.atHQ > Self.hqCollapsesBeforeRetirement
        if retired { collapses.hold = Self.longestHold }

        var ceiling = quality.ladderStepDown
        if let held = collapses.ceiling, held.ladderIndex > ceiling.ladderIndex { ceiling = held }
        collapses.ceiling = ceiling
        collapses.ceilingUntil = t + collapses.hold
        let what = pacerDrop ? "pacer drop" : "link stalled"
        let why = retired ? " (hq collapsed \(collapses.atHQ) times: retired)" : ""
        log.notice("auto quality (ABR): \(what, privacy: .public) at \(String(describing: quality), privacy: .public): at most \(String(describing: ceiling), privacy: .public) for \(Int(self.collapses.hold)) s\(why, privacy: .public)")
    }

    private func startABR() {
        guard abr == nil, let ldac = encoder as? LDACEncoder else { return }
        do {
            abr = try LDACABR(encoder: ldac, intervalMs: Self.sampleIntervalMs)
        } catch {
            log.error("LDAC ABR unavailable (\(String(describing: error), privacy: .public)): Auto holds \(String(describing: ldac.quality), privacy: .public)")
            return
        }
        queueDepth.reset()
        warmUntil = now() + Self.warmUp
    }

    private func apply(_ quality: LDACQuality) {
        do {
            try (encoder as? LDACEncoder)?.setQuality(quality)
            stored = quality
        } catch { log.error("quality switch to \(String(describing: quality)) failed: \(error)") }
    }
}

private extension LDACQuality {
    /// Position on libldac's ladder, best first: hq 0, sq 1, q0 2, q1 3, mq 4.
    var ladderIndex: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    /// One step towards connection on the ladder (mq stays mq).
    var ladderStepDown: LDACQuality { Self.allCases[min(ladderIndex + 1, Self.allCases.count - 1)] }
}
