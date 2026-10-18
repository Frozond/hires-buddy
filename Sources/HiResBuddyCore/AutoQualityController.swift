import Foundation
import LDACEncoder

/// LDAC quality: chosen by the user, or picked from the link's health by `AutoQualityController`.
public enum QualityMode: Equatable, Hashable, Codable, Sendable {
    case manual(LDACQuality)
    case auto
}

/// Steps the LDAC quality down when the link cannot keep up and back up after a quiet minute.
///
/// Down one step (hq → sq → mq) when any of these shows a struggling link:
/// - the send backlog (`SO_NWRITE`) is above 16 384 bytes (≈130 ms at 990 kbps) in ≥ 3 samples within the last 2 s;
/// - the backpressure-tick count (EAGAIN/ENOBUFS from `write()`) grew in ≥ 3 samples within the last 2 s;
/// - the write-error count grew;
/// - the audio queued in the sender stayed above the pre-roll target + 0.25 s for ≥ 2 s.
/// SO_NWRITE may always read 0 on the production transport (a unix socket reports nothing), so the other three
/// signals carry the decision there.
///
/// Up one step after 60 s in a row of quiet samples (backlog under 4 096 bytes, no new backpressure or write errors,
/// queue under its threshold); at most one step up per 60 s, and none within 20 s of a step down.
///
/// Feed it the samples of one stream in time order (`LinkSample.at` on the same clock as `now`). Not thread-safe.
public final class AutoQualityController {
    static let highBacklogBytes = 16_384
    static let badSamplesToStepDown = 3
    static let badSampleWindow: TimeInterval = 2
    static let queueMargin: TimeInterval = 0.25
    static let queueHighFor: TimeInterval = 2
    static let quietBacklogBytes = 4_096
    static let quietFor: TimeInterval = 60
    static let minUpInterval: TimeInterval = 60
    static let holdAfterDown: TimeInterval = 20

    public private(set) var current: LDACQuality

    /// The clock `LinkSample.at` is taken from; decisions use the samples' own times.
    private let now: () -> TimeInterval
    /// Queued audio above `queueTarget + queueMargin` counts as a link falling behind.
    private let queueTarget: TimeInterval
    /// Times of recent samples over `highBacklogBytes` / with new backpressure ticks, within `badSampleWindow`.
    private var highBacklogAt: [TimeInterval] = []
    private var backpressureAt: [TimeInterval] = []
    private var last: LinkSample?
    /// Start of the current run of samples with the queue over its threshold.
    private var queueHighSince: TimeInterval?
    /// Start of the current run of quiet samples.
    private var quietSince: TimeInterval?
    private var lastDownAt = -TimeInterval.infinity
    private var lastUpAt = -TimeInterval.infinity

    /// `queueTarget`: the sender's pre-roll target in seconds (the queue it holds when the link keeps up, plus slack).
    public init(now: @escaping () -> TimeInterval, start: LDACQuality = .hq, queueTarget: TimeInterval = 0.5) {
        self.now = now
        self.queueTarget = queueTarget
        current = start
    }

    /// Returns the new quality if it should change, nil to keep `current`.
    public func observe(_ s: LinkSample) -> LDACQuality? {
        // Counters are cumulative: the first sample is only a baseline (e.g. auto switched on mid-stream).
        let errorsRose = last.map { s.writeErrors > $0.writeErrors } ?? false
        let backpressureRose = last.map { s.backpressureTicks > $0.backpressureTicks } ?? false
        last = s

        highBacklogAt.removeAll { s.at - $0 > Self.badSampleWindow }
        backpressureAt.removeAll { s.at - $0 > Self.badSampleWindow }
        if s.backlogBytes > Self.highBacklogBytes { highBacklogAt.append(s.at) }
        if backpressureRose { backpressureAt.append(s.at) }
        let queueHigh = s.queuedSeconds > queueTarget + Self.queueMargin
        if queueHigh { queueHighSince = queueHighSince ?? s.at } else { queueHighSince = nil }

        if errorsRose
            || highBacklogAt.count >= Self.badSamplesToStepDown
            || backpressureAt.count >= Self.badSamplesToStepDown
            || queueHighSince.map({ s.at - $0 >= Self.queueHighFor }) == true {
            quietSince = nil
            guard let lower = Self.step(current, by: 1) else { return nil }
            current = lower
            lastDownAt = s.at
            // only what the link does at the new bitrate counts towards the next step
            highBacklogAt.removeAll()
            backpressureAt.removeAll()
            queueHighSince = queueHigh ? s.at : nil
            return lower
        }

        guard s.backlogBytes < Self.quietBacklogBytes, !backpressureRose, !queueHigh else {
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

    /// `by` 1 = one step lower quality (hq → sq → mq), -1 = one step higher; nil past either end.
    private static func step(_ q: LDACQuality, by delta: Int) -> LDACQuality? {
        LDACQuality(rawValue: q.rawValue + delta)
    }
}
