import AptXEncoder
import Foundation
import LDACEncoder

public enum CodecKind: String, Codable, CaseIterable, Sendable {
    case ldac, aptxHD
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

extension LDACEncoder: AudioCodec {
    public var kind: CodecKind { .ldac }
    public var nominalBitrateKbps: Int { Self.nominalBitrate(quality: quality, sampleRate: sampleRate) }
}

extension AptXHDEncoder: AudioCodec {
    public var kind: CodecKind { .aptxHD }
}
