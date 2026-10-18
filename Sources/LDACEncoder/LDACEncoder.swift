import CLDAC

/// Encode quality mode; raw values match `LDACBT_EQMID_*`. Cases are in bitrate order (990 → 330 kbps at 48 kHz).
/// `q0` (492) and `q1` (396) are libldac's intermediate steps between sq and mq: only Sony's ABR picks them
/// (`LDACABR`); the user chooses among `manualCases`.
public enum LDACQuality: Int, CaseIterable, Sendable, Codable {
    case hq = 0, sq = 1, q0 = 3, q1 = 4, mq = 2

    /// The qualities offered for a manual choice: 990 / 660 / 330.
    public static let manualCases: [LDACQuality] = [.hq, .sq, .mq]

    /// Steps below sq on libldac's connection-priority ladder (hq, sq, q0, q1, mq): 0 for hq/sq/mq, which
    /// `ldacBT_set_eqmid` accepts directly; q0/q1 are reached from sq with `ldacBT_alter_eqmid_priority`.
    var stepsBelowSQ: Int {
        switch self {
        case .q0: return 1
        case .q1: return 2
        default: return 0
        }
    }
}

public enum LDACSampleRate: Int, Sendable {
    case hz44100 = 44100, hz48000 = 48000, hz88200 = 88200, hz96000 = 96000

    /// A2DP LDAC codec-information sampling-frequency bit.
    public var avdtpBit: UInt8 {
        switch self {
        case .hz44100: return 0x20
        case .hz48000: return 0x10
        case .hz88200: return 0x08
        case .hz96000: return 0x04
        }
    }
}

/// One encoded media packet's payload (LDAC, aptX HD). Lives here so every encoder module can return it.
public struct EncodedPacket: Sendable, Equatable {
    /// Codec frames in `bytes`: LDAC frames, or aptX HD codewords (4 samples per channel each).
    public let frames: Int
    /// Payload after the RTP header, without any media payload header.
    public let bytes: [UInt8]
    /// Whether the RTP payload starts with a 1-byte media payload header carrying `frames` (LDAC); aptX HD has none.
    public let hasMediaHeader: Bool

    /// `hasMediaHeader` defaults to true, the LDAC framing (what `LDACPacket(frames:bytes:)` callers expect);
    /// aptX HD and any other codec without a media payload header must pass `false`.
    public init(frames: Int, bytes: [UInt8], hasMediaHeader: Bool = true) {
        self.frames = frames
        self.bytes = bytes
        self.hasMediaHeader = hasMediaHeader
    }
}

/// An LDAC packet: `frames` LDAC frames, sent after a 1-byte media payload header.
public typealias LDACPacket = EncodedPacket

public enum LDACEncoderError: Error, Equatable {
    case handleAllocationFailed
    case initFailed(code: Int)
    case setQualityFailed(code: Int)
    case wrongBlockSize(samples: Int)
    case encodeFailed(code: Int)
}

public final class LDACEncoder {
    /// Stereo frames per `encode` call (`LDACBT_ENC_LSU`).
    public static let framesPerBlock = Int(LDACBT_ENC_LSU)
    private static let channels = 2

    public let sampleRate: LDACSampleRate
    /// Shared with `LDACABR`, which changes the handle's EQMID itself.
    let handle: HANDLE_LDAC_BT
    private var currentQuality: LDACQuality
    private var out: [UInt8]

    public init(sampleRate: LDACSampleRate, quality: LDACQuality, mtu: Int = 679) throws {
        guard let h = ldacBT_get_handle() else { throw LDACEncoderError.handleAllocationFailed }
        let base = quality.stepsBelowSQ > 0 ? LDACQuality.sq : quality
        let rc = ldacBT_init_handle_encode(
            h, Int32(mtu), Int32(base.rawValue), Int32(LDACBT_CHANNEL_MODE_STEREO),
            LDACBT_SMPL_FMT_F32, Int32(sampleRate.rawValue))
        guard rc == 0, Self.stepDown(h, quality.stepsBelowSQ) else {
            let code = Int(ldacBT_get_error_code(h))
            ldacBT_free_handle(h)
            throw LDACEncoderError.initFailed(code: code)
        }
        handle = h
        self.sampleRate = sampleRate
        currentQuality = quality
        out = [UInt8](repeating: 0, count: max(mtu, 1024) * 2)
    }

    deinit {
        ldacBT_close_handle(handle)
        ldacBT_free_handle(handle)
    }

    /// Best-effort convenience: a failed switch is silently ignored (the getter keeps
    /// reporting the previous quality). Use `setQuality(_:)` when the error matters.
    public var quality: LDACQuality {
        get { currentQuality }
        set { try? setQuality(newValue) }
    }

    /// Switches quality on the fly; throws with libldac's error code on failure.
    public func setQuality(_ newValue: LDACQuality) throws {
        guard newValue != currentQuality else { return }
        let base = newValue.stepsBelowSQ > 0 ? LDACQuality.sq : newValue
        guard ldacBT_set_eqmid(handle, Int32(base.rawValue)) == 0, Self.stepDown(handle, newValue.stepsBelowSQ) else {
            let code = Int(ldacBT_get_error_code(handle))
            syncQualityFromHandle()
            throw LDACEncoderError.setQualityFailed(code: code)
        }
        currentQuality = newValue
    }

    /// `steps` steps towards connection on libldac's EQMID ladder (sq → q0 → q1).
    private static func stepDown(_ h: HANDLE_LDAC_BT, _ steps: Int) -> Bool {
        (0..<steps).allSatisfy { _ in ldacBT_alter_eqmid_priority(h, LDACBT_EQMID_INC_CONNECTION) == 0 }
    }

    /// Re-reads the EQMID from the handle (after `ldac_ABR_Proc` changed it).
    func syncQualityFromHandle() {
        let eqmid = Int(ldacBT_get_eqmid(handle))
        if let q = LDACQuality(rawValue: eqmid) { currentQuality = q }
    }

    /// libldac's bitrate for the last frames encoded, in kbit/s (`ldacBT_get_bitrate`; set by `encode`, not by a
    /// quality switch).
    public var bitrateFromHandle: Int { Int(ldacBT_get_bitrate(handle)) }

    /// Samples per channel in one LDAC frame: 128 up to 48 kHz, 256 at 88.2/96 kHz.
    public var samplesPerFrame: Int {
        switch sampleRate {
        case .hz44100, .hz48000: return 128
        case .hz88200, .hz96000: return 256
        }
    }

    /// `pcm`: interleaved stereo Float32, exactly 128 frames (256 samples).
    /// Returns nil until enough blocks have accumulated for a packet.
    public func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> LDACPacket? {
        let expected = Self.framesPerBlock * Self.channels
        guard pcm.count == expected, let base = pcm.baseAddress else {
            throw LDACEncoderError.wrongBlockSize(samples: pcm.count)
        }
        return try run(pcm: UnsafeMutableRawPointer(mutating: base))
    }

    /// Drains the encoder's internal buffer at end of stream.
    public func flush() throws -> LDACPacket? {
        try run(pcm: nil)
    }

    private func run(pcm: UnsafeMutableRawPointer?) throws -> LDACPacket? {
        var used: Int32 = 0, wrote: Int32 = 0, frames: Int32 = 0
        let rc = out.withUnsafeMutableBufferPointer {
            ldacBT_encode(handle, pcm, &used, $0.baseAddress, &wrote, &frames)
        }
        guard rc == 0 else {
            throw LDACEncoderError.encodeFailed(code: Int(ldacBT_get_error_code(handle)))
        }
        guard wrote > 0 else { return nil }
        return LDACPacket(frames: Int(frames), bytes: Array(out[0..<Int(wrote)]), hasMediaHeader: true)
    }

    /// Nominal bitrate in kbit/s.
    public static func nominalBitrate(quality: LDACQuality, sampleRate: LDACSampleRate) -> Int {
        let highRate = sampleRate == .hz48000 || sampleRate == .hz96000
        switch quality {
        case .hq: return highRate ? 990 : 909
        case .sq: return highRate ? 660 : 606
        case .q0: return highRate ? 492 : 452
        case .q1: return highRate ? 396 : 363
        case .mq: return highRate ? 330 : 303
        }
    }
}
