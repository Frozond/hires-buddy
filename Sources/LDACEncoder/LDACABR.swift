import CLDAC

public enum LDACABRError: Error, Equatable {
    case handleAllocationFailed
    case initFailed(intervalMs: Int)
}

/// Sony's LDAC Adaptive Bit Rate (libldac `abr/`, the algorithm Android runs in `a2dp_vendor_ldac_encoder.cc`):
/// fed the depth of the transmit queue every `intervalMs`, it moves the encoder's EQMID along libldac's ladder
/// hq → sq → q0 (492) → q1 (396) → mq — down at once when the queue is deep (≥ 6 packets: two steps from hq/sq,
/// one below; > 4 and growing, or > 2 at hq/sq: one step; over 1.5 on average across 0.5 s: one step), and back up
/// one step after 2–6 s of an empty queue (longer after repeated drops: its penalty doubles up to ×4).
///
/// It changes the encoder's handle directly (`ldacBT_alter_eqmid_priority`); `process` keeps `encoder.quality` in
/// step. Holds the encoder (and so its handle) alive. Not thread-safe: use it where the encoder is used.
public final class LDACABR {
    public let encoder: LDACEncoder
    public let intervalMs: Int
    private let handle: HANDLE_LDAC_ABR
    private var thresholds: (critical: Int, dangerous: Int, safe: Int)?

    /// `intervalMs`: how often `process` is called, 1…500 ms (Android: about 100 ms).
    public init(encoder: LDACEncoder, intervalMs: Int = 100) throws {
        guard (1...500).contains(intervalMs) else { throw LDACABRError.initFailed(intervalMs: intervalMs) }
        guard let h = ldac_ABR_get_handle() else { throw LDACABRError.handleAllocationFailed }
        guard ldac_ABR_Init(h, UInt32(intervalMs)) == 0 else {
            ldac_ABR_free_handle(h)
            throw LDACABRError.initFailed(intervalMs: intervalMs)
        }
        self.encoder = encoder
        self.intervalMs = intervalMs
        handle = h
    }

    deinit { ldac_ABR_free_handle(handle) }

    /// Starts the queue history over (`ldac_ABR_Init`), as the header asks after the queue was cleared (a pause, a
    /// resume): the penalty resets and no step up comes in the first 3 s. Thresholds set earlier are kept.
    public func reset() {
        _ = ldac_ABR_Init(handle, UInt32(intervalMs))
        if let t = thresholds { _ = applyThresholds(t.critical, t.dangerous, t.safe) }
    }

    /// Depths (packets) for a critical queue, a dangerous trend, and the safety margin at hq/sq; defaults 6, 4, 2.
    /// Needs critical ≥ dangerous ≥ safe > 0; false (nothing changed) otherwise.
    @discardableResult
    public func setThresholds(critical: Int, dangerous: Int, safe: Int) -> Bool {
        guard safe > 0, applyThresholds(critical, dangerous, safe) else { return false }
        thresholds = (critical, dangerous, safe)
        return true
    }

    private func applyThresholds(_ critical: Int, _ dangerous: Int, _ safe: Int) -> Bool {
        ldac_ABR_set_thresholds(handle, UInt32(clamping: critical), UInt32(clamping: dangerous),
                                UInt32(clamping: safe)) == 0
    }

    /// One `ldac_ABR_Proc`: `txQueueDepth` packets wait to be transmitted now (capped at 255, ABR keeps it in a
    /// byte). With `enabled` false ABR only records the depth. Returns the new quality if ABR changed it.
    public func process(txQueueDepth: Int, enabled: Bool) -> LDACQuality? {
        let before = encoder.quality
        let depth = UInt32(min(max(txQueueDepth, 0), 255))
        let eqmid = ldac_ABR_Proc(encoder.handle, handle, depth, enabled ? 1 : 0)
        guard eqmid >= 0 else { return nil }
        encoder.syncQualityFromHandle()
        return encoder.quality != before ? encoder.quality : nil
    }
}
