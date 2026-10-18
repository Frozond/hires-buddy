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
/// | sink delay report rose to ≥ 20 ms over its lowest this stream     | + 4 (ABR's "dangerous trend")  |
/// | new `dropEvents` (the pacer dropped a stalled backlog)           | + 10 (above "critical", 6)     |
///
/// Overdue packets and the socket backlog are levels (they are the queue); backpressure, delay and drops count only
/// in the sample where they grew, so a sink that settles at a higher delay does not pin the quality down. The first
/// sample after `reset()` is a baseline for the counters. Thresholds are ABR's defaults (critical 6, dangerous 4,
/// hq/sq safety 2).
struct ABRQueueDepth {
    static let packetBytes = 660
    static let delayRiseMs = 20
    static let delayRisePackets = 4
    static let dropPackets = 10

    private var last: LinkSample?
    /// Lowest delay the sink reported this stream (kept across `reset()`: it is the sink's, not the queue's).
    private var delayFloorMs: Int?
    /// The last sample showed a new pacer drop.
    private(set) var lastSampleDropped = false

    /// Counters start over at the next sample (the stream paused, resumed or restarted its queue).
    mutating func reset() { last = nil }

    mutating func depth(for s: LinkSample) -> Int {
        var depth = max(0, s.overduePackets) + max(0, s.backlogBytes) / Self.packetBytes
        lastSampleDropped = false
        if let last {
            depth += max(0, s.backpressureTicks - last.backpressureTicks)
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
