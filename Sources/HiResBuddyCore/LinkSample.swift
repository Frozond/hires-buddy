import Darwin
import Foundation

/// One look at the link while sending: the evidence `StreamQuality` judges. The counts run since the stream began; what
/// each kind is worth is `ABRQueueDepth`'s business.
struct LinkSample {
    /// Bytes waiting in the transport's send buffer (`socketBacklog(of:)`).
    var backlogBytes = 0
    /// Send ticks cut short so far by EAGAIN/ENOBUFS (the stream's `backpressureTicks`).
    var backpressureTicks = 0
    /// Times so far that the pacer dropped the backlog because the sender stalled (the stream's `dropEvents`).
    var dropEvents = 0
    /// Packets in the sender's queue that the pacer wanted out more than a send tick ago and are still there (the
    /// transport did not take them): the part of the queue that is backlog, not the steady-state lead.
    var overduePackets = 0
    /// The furthest the sender was behind the pacing clock since the last sample, in seconds: about what the sink's
    /// cushion has lost, had the link caught up since or not.
    var furthestBehind: TimeInterval = 0
    /// The sink's playback delay from its last AVDTP Delay Report, in ms; 0 while unknown.
    var sinkDelayMs = 0
    /// When, on the stream's clock.
    var at: TimeInterval
}

/// Bytes still waiting in the send buffer of `fd` (`SO_NWRITE`); 0 when it cannot be read.
///
/// macOS only fills it for sockets with a real send queue: a unix-domain socket always reports 0 (writes go straight
/// into the peer's receive buffer). The production transport (an L2CAP socket handed over from bluetoothd) may well
/// read 0 too — it is exposed in `StreamStats.backlogBytes` so the hardware check can settle it — which is why
/// `ABRQueueDepth` also counts overdue packets, backpressure ticks and pacer drops.
func socketBacklog(of fd: Int32) -> Int {
    var bytes: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    guard fd >= 0, getsockopt(fd, SOL_SOCKET, SO_NWRITE, &bytes, &len) == 0 else { return 0 }
    return Int(max(bytes, 0))
}
