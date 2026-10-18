import Foundation
import LDACEncoder

/// LDAC quality: chosen by the user, or picked from the link's health — by Sony's ABR (`LDACABR`), or by
/// `AutoQualityController` where ABR is not available.
public enum QualityMode: Equatable, Hashable, Codable, Sendable {
    case manual(LDACQuality)
    case auto
}

/// Steps the LDAC quality down when the link cannot keep up and back up after a quiet minute. The fallback for Auto:
/// the stream runs Sony's ABR (`LDACABR`) instead whenever it can be set up for the LDAC encoder.
///
/// Down one step (hq → sq → mq) when any of these shows a struggling link:
/// - the pacer dropped the backlog (`dropEvents` grew: the sender stalled) — at once;
/// - the write-error count grew — at once;
/// - the send backlog (`SO_NWRITE`) is above 16 384 bytes (≈130 ms at 990 kbps) in ≥ 3 samples within the last 2 s;
/// - the backpressure-tick count (EAGAIN/ENOBUFS from `write()`) grew in ≥ 3 samples within the last 2 s;
/// - the audio queued in the sender stayed above `queueTarget` + 0.25 s for ≥ 2 s.
/// SO_NWRITE may always read 0 on the production transport (a unix socket reports nothing), so the other signals
/// carry the decision there.
///
/// After a step down, 5 s pass before the next one (packets encoded at the old bitrate are still queued and keep
/// the transport busy); only write-error growth cuts that hold short. For 1 s after `streamRestarted()` (sending
/// started or resumed) backlog and backpressure are not evidence: the pre-roll goes out as a burst.
///
/// Up one step after 60 s in a row of quiet samples (backlog under 4 096 bytes, no new backpressure, drops or write
/// errors, queue under its threshold); at most one step up per 60 s, and none within 20 s of a step down.
/// After a drop (`dropEvents` grew, or `streamDropped()`) no sample is quiet for 3 s, nor while the queue is still
/// below 50 % of `queueTarget` (the sender discarded its queue and is refilling it): an empty queue after a drop is
/// not a healthy link.
///
/// Samples more than 0.5 s apart (the stream was suspended, or the queue stalled) restart every run: a pause is
/// neither quiet nor congestion. Feed it the samples of one stream in time order (`LinkSample.at` on the clock of
/// `now`). Not thread-safe.
public final class AutoQualityController {
    static let highBacklogBytes = 16_384
    static let badSamplesToStepDown = 3
    static let badSampleWindow: TimeInterval = 2
    static let queueMargin: TimeInterval = 0.25
    static let queueHighFor: TimeInterval = 2
    static let holdBetweenDowns: TimeInterval = 5
    static let warmUp: TimeInterval = 1
    static let maxSampleGap: TimeInterval = 0.5
    static let quietBacklogBytes = 4_096
    static let quietFor: TimeInterval = 60
    static let minUpInterval: TimeInterval = 60
    /// Defence in depth: a step up already needs a quiet minute that a step down restarts, so this never binds
    /// today; it keeps the "no step up within 20 s of a step down" rule if the quiet rule is ever shortened.
    static let holdAfterDown: TimeInterval = 20
    static let notQuietAfterDrop: TimeInterval = 3
    static let refilledFraction = 0.5

    public private(set) var current: LDACQuality

    /// The clock `LinkSample.at` is taken from; used by `streamRestarted()` to start the warm-up.
    private let now: () -> TimeInterval
    /// Steady-state audio queued in the sender when the link keeps up; above it + `queueMargin` counts as falling behind.
    private let queueTarget: TimeInterval
    /// Times of recent samples over `highBacklogBytes` / with new backpressure ticks, within `badSampleWindow`.
    private var highBacklogAt: [TimeInterval] = []
    private var backpressureAt: [TimeInterval] = []
    /// The previous sample: baseline for the cumulative counters.
    private var last: LinkSample?
    /// Start of the current run of samples with the queue over its threshold.
    private var queueHighSince: TimeInterval?
    /// Start of the current run of quiet samples.
    private var quietSince: TimeInterval?
    private var warmUntil = -TimeInterval.infinity
    private var lastDownAt = -TimeInterval.infinity
    private var lastUpAt = -TimeInterval.infinity
    private var lastDropAt = -TimeInterval.infinity
    /// Set by a drop, cleared by the first later sample with the queue at ≥ 50 % of `queueTarget`.
    private var refillingAfterDrop = false
    /// `streamDropped()` was called: the next sample counts as a drop.
    private var dropReported = false

    /// `queueTarget`: the sender's steady-state queue in seconds (its pre-roll minus what goes out at once).
    public init(now: @escaping () -> TimeInterval, start: LDACQuality = .hq, queueTarget: TimeInterval = 0.25) {
        self.now = now
        self.queueTarget = queueTarget
        current = start
    }

    /// Sending (re)started — first packet, or back from Suspended: restarts every run, keeps `current` and the
    /// step timers, and ignores backlog/backpressure for the warm-up second.
    public func streamRestarted() {
        resetRuns()
        warmUntil = now() + Self.warmUp
    }

    /// The sender dropped its backlog (a pacer drop: it stalled more than 2×lead). Counts as a drop at the next
    /// sample even when `streamRestarted()` (the pre-roll re-armed after the drop) makes that sample a baseline.
    public func streamDropped() {
        dropReported = true
        lastDropAt = now()
        refillingAfterDrop = true
    }

    /// Returns the new quality if it should change, nil to keep `current`.
    public func observe(_ s: LinkSample) -> LDACQuality? {
        if let last, s.at - last.at > Self.maxSampleGap { resetRuns() }
        // Counters are cumulative: the first sample of a run is only a baseline (e.g. auto switched on mid-stream).
        let errorsRose = last.map { s.writeErrors > $0.writeErrors } ?? false
        let dropsRose = (last.map { s.dropEvents > $0.dropEvents } ?? false) || dropReported
        dropReported = false
        if dropsRose {
            lastDropAt = s.at
            refillingAfterDrop = true
        } else if s.queuedSeconds >= queueTarget * Self.refilledFraction {
            refillingAfterDrop = false
        }
        let afterDrop = s.at - lastDropAt < Self.notQuietAfterDrop || refillingAfterDrop
        let backpressureRose = last.map { s.backpressureTicks > $0.backpressureTicks } ?? false
        last = s

        let holding = s.at - lastDownAt < Self.holdBetweenDowns
        let warming = s.at < warmUntil
        highBacklogAt.removeAll { s.at - $0 > Self.badSampleWindow }
        backpressureAt.removeAll { s.at - $0 > Self.badSampleWindow }
        if !holding && !warming {
            if s.backlogBytes > Self.highBacklogBytes { highBacklogAt.append(s.at) }
            if backpressureRose { backpressureAt.append(s.at) }
        }
        let queueHigh = s.queuedSeconds > queueTarget + Self.queueMargin
        if queueHigh && !holding { queueHighSince = queueHighSince ?? s.at } else { queueHighSince = nil }

        let congested = dropsRose
            || highBacklogAt.count >= Self.badSamplesToStepDown
            || backpressureAt.count >= Self.badSamplesToStepDown
            || queueHighSince.map({ s.at - $0 >= Self.queueHighFor }) == true
        if errorsRose || (congested && !holding) {
            quietSince = nil
            guard let lower = Self.step(current, by: 1) else { return nil }
            current = lower
            lastDownAt = s.at
            // only what the link does at the new bitrate, after the hold, counts towards the next step
            highBacklogAt.removeAll()
            backpressureAt.removeAll()
            queueHighSince = nil
            return lower
        }

        let quiet = s.backlogBytes < Self.quietBacklogBytes && !backpressureRose && !dropsRose && !queueHigh
            && !afterDrop
        guard quiet else {
            quietSince = nil
            return nil
        }
        let since = quietSince ?? s.at
        quietSince = since
        guard let higher = Self.step(current, by: -1),
              s.at - since >= Self.quietFor,
              s.at - lastUpAt >= Self.minUpInterval,
              s.at - lastDownAt >= Self.holdAfterDown else { return nil }
        current = higher
        lastUpAt = s.at
        quietSince = s.at   // the next step up needs its own quiet minute
        return higher
    }

    private func resetRuns() {
        last = nil
        highBacklogAt.removeAll()
        backpressureAt.removeAll()
        queueHighSince = nil
        quietSince = nil
    }

    /// `by` 1 = one step lower quality (hq → sq → mq), -1 = one step higher; nil past either end. From ABR's
    /// intermediate q0/q1 (when Auto falls back to this controller mid-stream) down is mq, up is sq.
    private static func step(_ q: LDACQuality, by delta: Int) -> LDACQuality? {
        let ladder = LDACQuality.manualCases
        guard let i = ladder.firstIndex(of: q) else { return delta > 0 ? .mq : .sq }
        return ladder.indices.contains(i + delta) ? ladder[i + delta] : nil
    }
}
