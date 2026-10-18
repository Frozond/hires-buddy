import AptXEncoder
import BTStream
import Foundation
import LDACEncoder

public enum CodecKind: String, Codable, CaseIterable, Sendable {
    case ldac, aptxHD

    /// For the status line and logs: «LDAC», «aptX HD».
    public var displayName: String {
        switch self {
        case .ldac: return "LDAC"
        case .aptxHD: return "aptX HD"
        }
    }

    /// The sample rates (Hz) the codec runs at in A2DP: LDAC 44.1–96 kHz, aptX HD 44.1/48 kHz.
    public var supportedRates: Set<Int> {
        switch self {
        case .ldac: return [44_100, 48_000, 88_200, 96_000]
        case .aptxHD: return [44_100, 48_000]
        }
    }

    /// `rate` if the codec can run at it, else 48 kHz (aptX HD under an 88.2/96 kHz source).
    public func cappedRate(_ rate: LDACSampleRate) -> LDACSampleRate {
        supportedRates.contains(rate.rawValue) ? rate : .hz48000
    }

    /// Stereo, for `HBAVDTPSession.startWithCodec:sampleRateBit:` / `switchToCodec:sampleRateBit:`.
    public var config: HBCodecConfig {
        switch self {
        case .ldac: return HBCodecConfig.ldac
        case .aptxHD: return HBCodecConfig.aptxHD
        }
    }

    /// A new encoder for this codec (quality is LDAC's; aptX HD has none), its packets sized for `mtu` bytes on the
    /// wire (RTP header included): aptX HD fills it ((mtu − 12) / 6 codewords); LDAC needs at least 679.
    public func makeEncoder(sampleRate: LDACSampleRate, quality: LDACQuality, mtu: Int = 679) throws -> any AudioCodec {
        switch self {
        case .ldac: return try LDACEncoder(sampleRate: sampleRate, quality: quality, mtu: mtu)
        case .aptxHD: return try AptXHDEncoder(sampleRate: sampleRate, mtu: mtu)
        }
    }
}

/// What a sink offered in GET_CAPABILITIES, per codec: A2DP sample-rate masks (LDAC 0x20 44.1, 0x10 48, 0x08 88.2,
/// 0x04 96 kHz; aptX HD 0x20 44.1, 0x10 48 kHz) and aptX HD channel modes (0x02 stereo, 0x01 mono). 0 = not offered.
public struct CodecCapabilities: Codable, Equatable, Sendable {
    public var ldacRates: UInt8
    public var aptxHDRates: UInt8
    public var aptxHDChannels: UInt8

    public init(ldacRates: UInt8 = 0, aptxHDRates: UInt8 = 0, aptxHDChannels: UInt8 = 0) {
        self.ldacRates = ldacRates
        self.aptxHDRates = aptxHDRates
        self.aptxHDChannels = aptxHDChannels
    }

    /// From `HBAVDTPSession.discoveredCapabilities` (keys ldacRates, aptxHDRates, aptxHDChannels); missing keys = 0.
    public init(discovered: [String: NSNumber]) {
        self.init(ldacRates: discovered["ldacRates"]?.uint8Value ?? 0,
                  aptxHDRates: discovered["aptxHDRates"]?.uint8Value ?? 0,
                  aptxHDChannels: discovered["aptxHDChannels"]?.uint8Value ?? 0)
    }

    /// Codecs offered, in preference order (LDAC first). aptX HD counts only with stereo.
    public var available: [CodecKind] {
        var kinds: [CodecKind] = []
        if ldacRates != 0 { kinds.append(.ldac) }
        if aptxHDRates != 0 && aptxHDChannels & 0x02 != 0 { kinds.append(.aptxHD) }
        return kinds
    }
}

/// A Bluetooth audio encoder the stream pipeline can drive.
public protocol AudioCodec: AnyObject {
    var kind: CodecKind { get }
    /// Samples per channel in one `EncodedPacket.frames` unit: LDAC 128/256 per frame, aptX HD 4 per codeword.
    var samplesPerFrame: Int { get }
    var nominalBitrateKbps: Int { get }
    func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> EncodedPacket?
    func flush() throws -> EncodedPacket?
}

/// A codec whose quality can be switched mid-stream (LDAC: 990/660/330, and Auto on top of it).
public protocol QualityAdjustable: AnyObject {
    var quality: LDACQuality { get }
    func setQuality(_ quality: LDACQuality) throws
}

extension LDACEncoder: QualityAdjustable {}

extension LDACEncoder: AudioCodec {
    public var kind: CodecKind { .ldac }
    public var nominalBitrateKbps: Int { Self.nominalBitrate(quality: quality, sampleRate: sampleRate) }
}

extension AptXHDEncoder: AudioCodec {
    public var kind: CodecKind { .aptxHD }
}
