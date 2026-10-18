import CAptX
import Foundation
import LDACEncoder
import XCTest
@testable import AptXEncoder

final class AptXHDEncoderTests: XCTestCase {
    /// L: 1 kHz at 0.5, R: 3 kHz at 0.25, 48 kHz, interleaved Float32 (same float values as the reference input).
    private func sine(frames: Int) -> [Float] {
        var pcm = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            pcm[2 * i] = Float(0.5 * sin(2 * Double.pi * 1000 * Double(i) / 48000))
            pcm[2 * i + 1] = Float(0.25 * sin(2 * Double.pi * 3000 * Double(i) / 48000))
        }
        return pcm
    }

    private func hex(_ s: String) -> [UInt8] {
        stride(from: 0, to: s.count, by: 2).map {
            let a = s.index(s.startIndex, offsetBy: $0)
            return UInt8(s[a..<s.index(a, offsetBy: 2)], radix: 16)!
        }
    }

    /// Encodes `pcm` in 128-frame blocks (as the streamer feeds LDAC) and returns every codeword byte in order.
    private func encodeAll(_ enc: AptXHDEncoder, _ pcm: [Float]) throws -> [UInt8] {
        var bytes: [UInt8] = []
        for start in stride(from: 0, to: pcm.count, by: 256) {
            let block = Array(pcm[start..<min(start + 256, pcm.count)])
            if let p = try block.withUnsafeBufferPointer({ try enc.encode($0) }) { bytes += p.bytes }
        }
        if let p = try enc.flush() { bytes += p.bytes }
        return bytes
    }

    /// Reference from the FFmpeg 8.1 CLI on the same input:
    /// `ffmpeg -f f32le -ar 48000 -ac 2 -i sine.raw -c:a aptx_hd -f aptx_hd out.aptxhd` (2048 frames -> 3072 bytes);
    /// `xxd -p -l 24 out.aptxhd` and `xxd -p -s 600 -l 24 out.aptxhd`.
    func testAptXHDEncodesKnownVector() throws {
        let enc = try AptXHDEncoder(sampleRate: .hz48000)
        let bytes = try encodeAll(enc, sine(frames: 2048))
        XCTAssertEqual(bytes.count, 3072)
        XCTAssertEqual(Array(bytes[0..<24]), hex("73beff73befff80000f80000f78000f78000f78000f47e00"))
        XCTAssertEqual(Array(bytes[600..<624]), hex("f77424f7824a06f3f80093fb0775ce07ffad007bac0eee00"))
    }

    func testAptXHDBitrateIs576kbps() throws {
        let enc = try AptXHDEncoder(sampleRate: .hz48000)
        XCTAssertEqual(enc.nominalBitrateKbps, 576)
        XCTAssertEqual(try AptXHDEncoder(sampleRate: .hz44100).nominalBitrateKbps, 529)
        // Measured: 1 s of audio -> 72 000 bytes = 576 kbit/s.
        let bytes = try encodeAll(enc, sine(frames: 48000))
        XCTAssertEqual(bytes.count * 8, 576_000)
    }

    func testPacketsFillTheMTUWithoutMediaHeader() throws {
        let enc = try AptXHDEncoder(sampleRate: .hz48000)
        XCTAssertEqual(enc.codewordsPerPacket, 111)          // (679 - 12) / 6
        XCTAssertEqual(enc.samplesPerFrame, 4)
        let block = sine(frames: 128)
        var packets: [EncodedPacket] = []
        for _ in 0..<10 {
            if let p = try block.withUnsafeBufferPointer({ try enc.encode($0) }) { packets.append(p) }
        }
        // 10 × 32 codewords = 320 -> two full packets, 98 left for flush.
        XCTAssertEqual(packets.count, 2)
        for p in packets {
            XCTAssertEqual(p.frames, 111)
            XCTAssertEqual(p.bytes.count, 666)
            XCTAssertFalse(p.hasMediaHeader)
            XCTAssertLessThanOrEqual(12 + p.bytes.count, 679)
        }
        let rest = try XCTUnwrap(try enc.flush())
        XCTAssertEqual(rest.frames, 98)
        XCTAssertEqual(rest.bytes.count, 98 * 6)
        XCTAssertNil(try enc.flush())
    }

    func testRejectsHiResRatesAndBadBlocks() throws {
        XCTAssertThrowsError(try AptXHDEncoder(sampleRate: .hz96000)) {
            XCTAssertEqual($0 as? AptXEncoderError, .unsupportedSampleRate(96000))
        }
        XCTAssertThrowsError(try AptXHDEncoder(sampleRate: .hz88200))
        let enc = try AptXHDEncoder(sampleRate: .hz44100)
        let odd = [Float](repeating: 0, count: 6)               // 3 frames
        XCTAssertThrowsError(try odd.withUnsafeBufferPointer { try enc.encode($0) }) {
            XCTAssertEqual($0 as? AptXEncoderError, .wrongBlockSize(samples: 6))
        }
        let tooBig = [Float](repeating: 0, count: (111 + 1) * 8)
        XCTAssertThrowsError(try tooBig.withUnsafeBufferPointer { try enc.encode($0) })
    }

    /// Encodes `value` on every sample for 4 blocks of 128 frames on a fresh encoder; returns all codeword bytes.
    private func constant(_ value: Float) throws -> [UInt8] {
        try encodeAll(AptXHDEncoder(sampleRate: .hz48000), [Float](repeating: value, count: 4 * 256))
    }

    func testFullScaleInputIsClippedNotWrapped() throws {
        let fullScale = try constant(1.0)
        XCTAssertEqual(try constant(1.5), fullScale, "over full scale clips to full scale")
        XCTAssertEqual(try constant(-1.5), try constant(-1.0))
        XCTAssertNotEqual(fullScale, try constant(-1.0), "a wrapped +1.5 would look negative")
    }

    func testNaNAndInfinityEncodeAsSilenceWithoutTrapping() throws {
        let silence = try constant(0)
        XCTAssertEqual(try constant(.nan), silence)
        XCTAssertEqual(try constant(.infinity), silence)
        XCTAssertEqual(try constant(-.infinity), silence)
        XCTAssertEqual(try constant(.signalingNaN), silence)
    }

    /// The C API directly, over more than one 1024-frame chunk inside the shim: same bytes as the FFmpeg CLI.
    func testCAPIEncodesAcrossShimChunks() throws {
        let pcm = sine(frames: 2048)
        let s32 = pcm.map { Int32(clamping: Int64(($0 * 2_147_483_648).rounded(.toNearestOrEven))) }
        let ctx = try XCTUnwrap(aptx_hd_encoder_create(48000))
        defer { aptx_hd_encoder_destroy(ctx) }
        XCTAssertNil(aptx_hd_encoder_create(96000))
        var out = [UInt8](repeating: 0, count: 3072)
        XCTAssertEqual(aptx_hd_encode_block(ctx, s32, 2048, &out, Int32(out.count)), 3072)
        XCTAssertEqual(Array(out[0..<24]), hex("73beff73befff80000f80000f78000f78000f78000f47e00"))
        XCTAssertEqual(Array(out[600..<624]), hex("f77424f7824a06f3f80093fb0775ce07ffad007bac0eee00"))
        let encoder = try AptXHDEncoder(sampleRate: .hz48000)
        XCTAssertEqual(out, try encodeAll(encoder, pcm), "C API in one call == Swift wrapper in 128-frame blocks")
        XCTAssertEqual(aptx_hd_encode_block(ctx, s32, 6, &out, Int32(out.count)), -1, "not a multiple of 4")
        XCTAssertEqual(aptx_hd_encode_block(ctx, s32, 2048, &out, 3071), -1, "output too small")
    }
}
