import Foundation

/// Turns link samples (every 100 ms) into the transmit-queue depth Sony's LDAC ABR expects: the number of packets
/// waiting to go out, as Android reads it from its A2DP TX queue. Our own send queue always holds the pacer's lead
/// (0.25 s, dozens of packets) by design, so only its overdue part counts; the rest is evidence from the transport
/// and the sink, each converted into "packets that did not get through":
///
/// | evidence                                                         | packets                        |
/// |------------------------------------------------------------------|--------------------------------|
/// | `overduePackets`: due over a send tick ago, still queued here    | each one                       |
/// | `backlogBytes` (SO_NWRITE) in the transport socket               | ÷ 660 B (one 2-DH5 LDAC packet)|
/// | new `backpressureTicks` since the last sample (EAGAIN/ENOBUFS)   | each tick (one unwritten packet) |
/// | sink delay report rose to ≥ 20 ms over its lowest this stream     | + 5 (one step at any quality)  |
/// | new `dropEvents` (the pacer dropped a stalled backlog)           | + 6 (ABR's "critical")         |
///
/// Overdue packets and the socket backlog are levels (they are the queue); backpressure, delay and drops count only
/// in the sample where they grew, so a sink that settles at a higher delay does not pin the quality down. The first
/// sample after `reset()` is a baseline for the counters. Thresholds are ABR's defaults (critical 6, dangerous 4,
/// hq/sq safety 2), and the weights are chosen against them:
/// - a drop is exactly critical: two steps down at hq/sq, one below, at once. Not more: the sample stays in ABR's
///   0.5 s history (averaged over 5 samples), and 6 / 5 = 1.2 stays under its 1.5 average limit, so the same drop
///   does not cost a further step half a second later (10 would: 2.0).
/// - a delay rise is 5: above "dangerous" (4) and growing, so one step down at any quality (4 would act only at
///   hq/sq, through their safety margin of 2); 5 / 5 = 1.0 adds no step later either.
///
/// A short block (the sender never `shortBlock` behind since the last sample) can be forgiven: its overdue packets and
/// backpressure then count as nothing. The sink still has most of its 0.25 s cushion, and the link is catching up; on
/// the XM3 (2026-12-23) such blocks ended within 56 ms by themselves, while the stalls went on for 100 ms and more.
/// A block that goes on is seen one sample later, at the latest some 175 ms after it began.
///
/// The sink sends Delay Reports only if SET_CONFIGURATION enabled Delay Reporting (`HBAVDTPSession.
/// delayReportingConfigured`): on the XM4, whose LDAC endpoint does not offer it, that input stays at 0.
struct ABRQueueDepth {
    static let packetBytes = 660
    static let delayRiseMs = 20
    static let delayRisePackets = 5
    static let dropPackets = 6
    /// ABR's "critical" depth, and the most worth telling it (`StreamQuality.judge`): anything deeper steps down no
    /// further at once, but would stay in its average and cost one more step 0.5 s later, on a link long clear again.
    static let critical = 6
    static let shortBlock = 0.075

    private var last: LinkSample?
    /// Lowest delay the sink reported for this stream configuration (kept across `reset()`, a pause: it is the
    /// sink's, not the queue's; cleared by `resetDelayFloor()` on a rate or codec change).
    private var delayFloorMs: Int?
    /// The last sample showed a new pacer drop.
    private(set) var lastSampleDropped = false

    /// Counters start over at the next sample (the stream paused, resumed or restarted its queue).
    mutating func reset() { last = nil }

    /// A new stream configuration (rate reconfigure, codec switch): the sink's delay starts over too.
    mutating func resetDelayFloor() {
        last = nil
        delayFloorMs = nil
    }

    mutating func depth(for s: LinkSample, forgivingShortBlocks: Bool = false) -> Int {
        let forgiven = forgivingShortBlocks && s.furthestBehind < Self.shortBlock
        var depth = max(0, s.backlogBytes) / Self.packetBytes
        if !forgiven { depth += max(0, s.overduePackets) }
        lastSampleDropped = false
        if let last {
            if !forgiven { depth += max(0, s.backpressureTicks - last.backpressureTicks) }
            if s.dropEvents > last.dropEvents {
                depth += Self.dropPackets
                lastSampleDropped = true
            }
            if s.sinkDelayMs > last.sinkDelayMs, let floor = delayFloorMs, s.sinkDelayMs >= floor + Self.delayRiseMs {
                depth += Self.delayRisePackets
            }
        }
        if s.sinkDelayMs > 0 { delayFloorMs = min(delayFloorMs ?? s.sinkDelayMs, s.sinkDelayMs) }
        last = s
        return depth
    }
}
