import Darwin
import Foundation

/// One look at the link: bytes still queued in the transport socket's send buffer, the sender's counters so far,
/// and how much audio waits in the sender's own queue.
public struct LinkSample: Sendable, Equatable {
    /// `SO_NWRITE` of the transport fd; 0 when the socket does not report it (see `LinkBacklogMonitor`).
    public let backlogBytes: Int
    /// Cumulative (the stream's `writeErrors`), not per sample.
    public let writeErrors: Int
    /// Cumulative send ticks cut short by EAGAIN/ENOBUFS (the stream's `backpressureTicks`).
    public let backpressureTicks: Int
    /// Audio queued in the sender, not yet written (the stream's `bufferSeconds`).
    public let queuedSeconds: Double
    /// Cumulative times the pacer dropped the backlog because the sender stalled (the stream's `dropEvents`).
    public let dropEvents: Int
    /// Packets in the sender's queue that the pacer wanted out more than a send tick ago and are still there (the
    /// transport did not take them): the part of the queue that is backlog, not the steady-state lead.
    public let overduePackets: Int
    /// The sink's playback delay from its last AVDTP Delay Report, in ms; 0 while unknown.
    public let sinkDelayMs: Int
    public let at: TimeInterval

    public init(backlogBytes: Int, writeErrors: Int, backpressureTicks: Int = 0, queuedSeconds: Double = 0,
                dropEvents: Int = 0, overduePackets: Int = 0, sinkDelayMs: Int = 0, at: TimeInterval) {
        self.backlogBytes = backlogBytes
        self.writeErrors = writeErrors
        self.backpressureTicks = backpressureTicks
        self.queuedSeconds = queuedSeconds
        self.dropEvents = dropEvents
        self.overduePackets = overduePackets
        self.sinkDelayMs = sinkDelayMs
        self.at = at
    }
}

/// Samples the transport for `AutoQualityController` / Sony's ABR (`ABRQueueDepth`): called on the stream queue every 100 ms; not thread-safe.
///
/// Caveat: the backlog is `getsockopt(fd, SOL_SOCKET, SO_NWRITE)`, which macOS only fills for sockets with a real
/// send queue. A unix-domain socket always reports 0 (writes go straight into the peer's receive buffer), and TCP
/// loopback only briefly. The production transport fd (an L2CAP socket handed over from bluetoothd) may well read
/// 0 too — it is exposed in `StreamStats.backlogBytes` so the hardware check can settle it — which is why the
/// controller also decides on backpressure ticks, write errors and the sender's queue. A failing getsockopt reads
/// as 0.
public final class LinkBacklogMonitor {
    private let fd: Int32
    private let now: () -> TimeInterval

    public init(fd: Int32, now: @escaping () -> TimeInterval) {
        self.fd = fd
        self.now = now
    }

    public func sample(writeErrors: Int, backpressureTicks: Int = 0, queuedSeconds: Double = 0,
                       dropEvents: Int = 0, overduePackets: Int = 0, sinkDelayMs: Int = 0) -> LinkSample {
        LinkSample(backlogBytes: Self.backlog(of: fd), writeErrors: writeErrors, backpressureTicks: backpressureTicks,
                   queuedSeconds: queuedSeconds, dropEvents: dropEvents, overduePackets: overduePackets,
                   sinkDelayMs: sinkDelayMs, at: now())
    }

    static func backlog(of fd: Int32) -> Int {
        var bytes: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard fd >= 0, getsockopt(fd, SOL_SOCKET, SO_NWRITE, &bytes, &len) == 0 else { return 0 }
        return Int(max(bytes, 0))
    }
}
