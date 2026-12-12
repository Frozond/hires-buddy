import Darwin
import XCTest
@testable import HiResBuddyCore

final class SocketBacklogTests: XCTestCase {
    func testAFullSocketReportsWhatWaitsInIt() throws {
        let (writer, peer) = try tcpLoopbackPair()
        defer { close(writer); close(peer) }
        XCTAssertEqual(socketBacklog(of: writer), 0)
        let written = fill(writer)
        let waiting = socketBacklog(of: writer)
        XCTAssertGreaterThan(waiting, 0)
        XCTAssertLessThan(waiting, written, "the rest is in the peer's receive buffer")
    }

    func testAUnixSocketAndAClosedOneReadAsEmpty() throws {
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM, 0, &sv), 0)
        defer { close(sv[1]) }
        XCTAssertEqual(Darwin.write(sv[0], [1, 2, 3] as [UInt8], 3), 3)
        XCTAssertEqual(socketBacklog(of: sv[0]), 0, "it went straight into the peer's receive buffer")
        close(sv[0])
        XCTAssertEqual(socketBacklog(of: sv[0]), 0)
        XCTAssertEqual(socketBacklog(of: -1), 0)
    }
}

/// A connected pair of TCP sockets on the loopback: the one local kind with a send queue that `SO_NWRITE` reports.
func tcpLoopbackPair() throws -> (Int32, Int32) {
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

/// Writes until `fd` has taken nothing for 0.1 s: with a peer that does not read, its send queue then stays full.
/// Returns the bytes written.
@discardableResult
func fill(_ fd: Int32) -> Int {
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    let chunk = [UInt8](repeating: 0xAB, count: 4096)
    var written = 0, refused = 0
    while refused < 20 {
        let n = write(fd, chunk, chunk.count)
        if n > 0 {
            written += n
            refused = 0
        } else {
            refused += 1
            usleep(5000)
        }
    }
    return written
}
