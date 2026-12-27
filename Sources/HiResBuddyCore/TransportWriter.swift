import Darwin
import Dispatch

/// Hands packets to the transport channel so that each one goes out over the radio whole.
///
/// The socket bluetoothd hands over is a byte stream (`AF_UNIX`, `SOCK_STREAM`): bluetoothd takes up to the channel's
/// MTU (895 bytes) at a time and sends that as one Bluetooth packet, whatever the writes were. Two of our packets
/// waiting in it would be cut in the wrong places, and so would all that follow until it is empty: on a slow link the
/// headphones went all but silent (WF-1000XM5, 2026-12-27). So the socket never holds more than one; the others wait
/// here. Both count towards `capacity`, so the sender is refused as soon as the socket alone would have refused it.
///
/// Any other socket (the tests' datagram and TCP ones) is written to directly.
struct TransportWriter {
    enum Outcome: Equatable {
        case taken
        /// No room: keep the packet and try again later.
        case full
        case failed(errno: Int32, written: Int)
    }

    /// ~6 LDAC packets, 48 ms at 660 kbps. bluetoothd's own buffer (~32–40 KB) would hide 120–300 ms radio stalls from
    /// ABR until the headphones' ~250 ms cushion starves: `SO_NWRITE` always reports 0 on Unix sockets.
    static let capacity = 4096

    private var fd: Int32 = -1
    private(set) var isByteStream = false
    private var waiting: [(packet: [UInt8], frames: Int)] = []
    private var waitingBytes = 0
    /// Size of the last packet written: what the socket holds until bluetoothd has taken it.
    private var lastWritten = 0

    var hasWaiting: Bool { !waiting.isEmpty }

    /// Writes to `fd` from now on; what is waiting here goes there too.
    mutating func use(_ fd: Int32) {
        self.fd = fd
        isByteStream = Self.isUnixStream(fd)
        guard isByteStream else { return }
        // With the low-water mark at the full size, the socket is writable only when it is empty. Set once: resizing it
        // while it holds a packet would throw the kernel's count off, and it would pass for empty from then on.
        var lowWater: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_SNDLOWAT, &lowWater, &length) == 0, lowWater != Self.capacity else { return }
        var size = Int32(Self.capacity)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, length)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDLOWAT, &size, length)
    }

    /// `frames`: the codec frames in `packet`, for `discardWaiting()`.
    mutating func send(_ packet: [UInt8], frames: Int) -> Outcome {
        guard isByteStream else { return write(packet) }
        if case .failed(let errno, let written) = flush() { return .failed(errno: errno, written: written) }
        let inSocket = isSocketEmpty ? 0 : lastWritten
        guard inSocket + waitingBytes + packet.count <= Self.capacity else { return .full }
        waiting.append((packet, frames))
        waitingBytes += packet.count
        _ = flush()   // an error shows again at the next packet
        return .taken
    }

    /// Passes on what is waiting, as far as bluetoothd has taken what came before.
    @discardableResult
    mutating func flush() -> Outcome {
        while let next = waiting.first {
            guard isSocketEmpty else { return .full }
            let outcome = write(next.packet)
            guard outcome == .taken else { return outcome }
            lastWritten = next.packet.count
            waitingBytes -= next.packet.count
            waiting.removeFirst()
        }
        return .taken
    }

    /// Drops what is waiting here. Returns what that was; the socket keeps the packet it holds.
    mutating func discardWaiting() -> (packets: Int, frames: Int) {
        defer {
            waiting.removeAll()
            waitingBytes = 0
        }
        return (waiting.count, waiting.reduce(0) { $0 + $1.frames })
    }

    /// Also true when the peer is gone: the write then says so.
    private var isSocketEmpty: Bool {
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return poll(&p, 1, 0) > 0
    }

    private func write(_ packet: [UInt8]) -> Outcome {
        let written = packet.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        let err = written < 0 ? errno : 0
        if written < 0 && (err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS) { return .full }
        return written == packet.count ? .taken : .failed(errno: err, written: written)
    }

    private static func isUnixStream(_ fd: Int32) -> Bool {
        var address = sockaddr_un()
        var addressLength = socklen_t(MemoryLayout<sockaddr_un>.size)
        let gotName = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &addressLength) }
        }
        var type: Int32 = 0
        var typeLength = socklen_t(MemoryLayout<Int32>.size)
        return gotName == 0 && address.sun_family == sa_family_t(AF_UNIX)
            && getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &typeLength) == 0 && type == SOCK_STREAM
    }
}

/// Calls `onEmpty` once, on `queue`, when a socket set up by `TransportWriter` has become empty; `arm()` asks for the
/// next time. bluetoothd takes packets between two send ticks, and would wait for the next one with nothing to send.
final class TransportWatch {
    private let source: any DispatchSourceWrite
    private var isArmed = false

    /// Watches its own copy of `fd`, because Dispatch must not lose a descriptor it is watching and the session closes
    /// `fd` when it likes. The socket stays open until the copy is closed too, so let go of the watch before that.
    init?(fd: Int32, queue: DispatchQueue, onEmpty: @escaping () -> Void) {
        let copy = dup(fd)
        guard copy >= 0 else { return nil }
        source = DispatchSource.makeWriteSource(fileDescriptor: copy, queue: queue)
        source.setCancelHandler { close(copy) }
        source.setEventHandler { [weak self] in
            guard let self, isArmed else { return }
            isArmed = false
            source.suspend()
            onEmpty()
        }
    }

    func arm() {
        guard !isArmed else { return }
        isArmed = true
        source.resume()
    }

    deinit {
        source.cancel()
        if !isArmed { source.resume() }   // a suspended source never gets to its cancel handler
    }
}
