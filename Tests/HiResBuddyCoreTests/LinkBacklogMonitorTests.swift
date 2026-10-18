import Darwin
import XCTest
@testable import HiResBuddyCore

final class LinkBacklogMonitorTests: XCTestCase {
    func testSampleCarriesTheCountersAndTheClock() throws {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM, 0, &sv), 0)
        defer { close(sv[0]); close(sv[1]) }
        var t: TimeInterval = 7
        let monitor = LinkBacklogMonitor(fd: sv[0], now: { t })
        let a = monitor.sample(writeErrors: 3, backpressureTicks: 11, queuedSeconds: 0.4)
        XCTAssertEqual(a, LinkSample(backlogBytes: 0, writeErrors: 3, backpressureTicks: 11, queuedSeconds: 0.4, at: 7),
                       "a unix socket reports no SO_NWRITE backlog")
        t = 7.1
        XCTAssertEqual(monitor.sample(writeErrors: 4).at, 7.1)
        XCTAssertEqual(monitor.sample(writeErrors: 4).backpressureTicks, 0)
    }

    func testClosedOrInvalidFDReadsAsNoBacklog() throws {
        XCTAssertEqual(LinkBacklogMonitor(fd: -1, now: { 0 }).sample(writeErrors: 0).backlogBytes, 0)
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        close(sv[0]); close(sv[1])
        XCTAssertEqual(LinkBacklogMonitor(fd: sv[0], now: { 0 }).sample(writeErrors: 0).backlogBytes, 0)
    }

    /// TCP loopback is the one local socket with a real send queue; SO_NWRITE there is only briefly non-zero, so the
    /// sample is taken right after the writes and only checked for sanity.
    func testTCPLoopbackSampleRightAfterWritesIsSane() throws {
        let (writer, reader) = try tcpLoopbackPair()
        defer { close(writer); close(reader) }
        _ = fcntl(writer, F_SETFL, fcntl(writer, F_GETFL) | O_NONBLOCK)
        let monitor = LinkBacklogMonitor(fd: writer, now: { 0 })
        let chunk = [UInt8](repeating: 0xAB, count: 4096)
        var written = 0
        for _ in 0..<64 {
            let n = chunk.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            written += n
        }
        let backlog = monitor.sample(writeErrors: 0).backlogBytes
        XCTAssertGreaterThan(written, 0)
        XCTAssertGreaterThanOrEqual(backlog, 0)
        XCTAssertLessThanOrEqual(backlog, written)
    }

    private func tcpLoopbackPair() throws -> (Int32, Int32) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        defer { close(listener) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &addr) { p in
            try p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                guard Darwin.bind(listener, sa, len) == 0, listen(listener, 1) == 0,
                      getsockname(listener, sa, &len) == 0 else { throw POSIXError(.EIO) }
            }
        }
        let client = socket(AF_INET, SOCK_STREAM, 0)
        let ok = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, len) == 0 }
        }
        guard ok else { close(client); throw POSIXError(.ECONNREFUSED) }
        let server = accept(listener, nil, nil)
        guard server >= 0 else { close(client); throw POSIXError(.EIO) }
        return (client, server)
    }
}
