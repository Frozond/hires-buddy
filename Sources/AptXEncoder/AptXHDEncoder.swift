import CAptX
import LDACEncoder

public enum AptXEncoderError: Error, Equatable {
    /// aptX HD in A2DP runs at 44.1 or 48 kHz only.
    case unsupportedSampleRate(Int)
    case createFailed
    /// `samples` is not a positive multiple of 8 (4 stereo frames) or exceeds one packet.
    case wrongBlockSize(samples: Int)
    case encodeFailed
}

/// aptX HD encoder (FFmpeg's, via CAptX): 24-bit stereo, every 4 frames become one 6-byte codeword (a big-endian
/// 24-bit codeword per channel, L then R). Codewords are gathered into packets that fill an A2DP media packet:
/// RTP header (12 bytes), no media payload header, then the codewords.
public final class AptXHDEncoder {
    /// Stereo frames per codeword.
    public static let framesPerCodeword = 4
    public static let bytesPerCodeword = 6
    /// RTP header in front of every aptX HD packet (no media payload header follows it).
    public static let rtpHeaderSize = 12

    public let sampleRate: LDACSampleRate
    /// Codewords per packet: (mtu - 12) / 6, e.g. 111 at the default 679-byte MTU (444 frames, 666 bytes).
    public let codewordsPerPacket: Int
    private let ctx: OpaquePointer
    private var scratch: [Int32]
    private var out: [UInt8]
    private var pending: [UInt8] = []

    public init(sampleRate: LDACSampleRate, mtu: Int = 679) throws {
        guard sampleRate == .hz44100 || sampleRate == .hz48000 else {
            throw AptXEncoderError.unsupportedSampleRate(sampleRate.rawValue)
        }
        guard let c = aptx_hd_encoder_create(Int32(sampleRate.rawValue)) else { throw AptXEncoderError.createFailed }
        ctx = c
        self.sampleRate = sampleRate
        codewordsPerPacket = max(1, (mtu - Self.rtpHeaderSize) / Self.bytesPerCodeword)
        scratch = [Int32](repeating: 0, count: codewordsPerPacket * Self.framesPerCodeword * 2)
        out = [UInt8](repeating: 0, count: codewordsPerPacket * Self.bytesPerCodeword)
        pending.reserveCapacity(2 * codewordsPerPacket * Self.bytesPerCodeword)
    }

    deinit { aptx_hd_encoder_destroy(ctx) }

    /// Samples per channel in one codeword (the `frames` unit of a packet).
    public var samplesPerFrame: Int { Self.framesPerCodeword }

    /// 24 bits per stereo frame on the wire: 576 kbit/s at 48 kHz, 529 at 44.1 kHz.
    public var nominalBitrateKbps: Int {
        sampleRate.rawValue * Self.bytesPerCodeword * 8 / Self.framesPerCodeword / 1000
    }

    /// `pcm`: interleaved stereo Float32, a multiple of 4 frames and at most one packet's worth
    /// (codewordsPerPacket × 4 frames). Returns a packet of exactly codewordsPerPacket codewords once enough have
    /// accumulated, else nil; the rest stays for the next call.
    public func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> EncodedPacket? {
        let samplesPerCodeword = Self.framesPerCodeword * 2
        guard pcm.count > 0, pcm.count % samplesPerCodeword == 0, pcm.count <= scratch.count else {
            throw AptXEncoderError.wrongBlockSize(samples: pcm.count)
        }
        let frames = pcm.count / 2
        // Same conversion as FFmpeg's flt -> s32 (swresample): llrintf(x * 2^31), clipped; the encoder keeps the
        // top 24 bits. NaN and ±inf become silence (Int32(_:) would trap on them; this runs on the realtime path).
        for i in 0..<pcm.count {
            let v = pcm[i]
            guard v.isFinite else { scratch[i] = 0; continue }
            let x = (v * 2_147_483_648).rounded(.toNearestOrEven)
            scratch[i] = x >= 2_147_483_648 ? .max : x <= -2_147_483_648 ? .min : Int32(x)
        }
        let wrote = scratch.withUnsafeBufferPointer { inp in
            out.withUnsafeMutableBufferPointer { o in
                aptx_hd_encode_block(ctx, inp.baseAddress, Int32(frames), o.baseAddress, Int32(o.count))
            }
        }
        guard wrote >= 0 else { throw AptXEncoderError.encodeFailed }
        pending.append(contentsOf: out[0..<Int(wrote)])
        let packetBytes = codewordsPerPacket * Self.bytesPerCodeword
        guard pending.count >= packetBytes else { return nil }
        let bytes = Array(pending[0..<packetBytes])
        pending.removeFirst(packetBytes)
        return EncodedPacket(frames: codewordsPerPacket, bytes: bytes, hasMediaHeader: false)
    }

    /// The codewords still waiting for a full packet (end of stream), or nil when there are none.
    public func flush() throws -> EncodedPacket? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll(keepingCapacity: true) }
        return EncodedPacket(frames: pending.count / Self.bytesPerCodeword, bytes: pending, hasMediaHeader: false)
    }
}
