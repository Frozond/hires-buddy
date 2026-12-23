import Foundation
import LDACEncoder

/// A link or sender hiccup observed within a 1-second stats window.
public enum LinkIssue: Sendable, Equatable {
    /// Socket backpressure (`backpressureTicks`) or write error (`writeErrors`), without a full pacer drop.
    case backpressure
    /// Pacer drop (`dropEvents`) or audio lost to the listener (`lostFrames`) at the same sample rate.
    case drop
}

/// One 1-second point in the rolling LDAC bitrate chart.
public struct BitrateSample: Sendable, Equatable, Identifiable {
    public let id: Int
    /// Stream uptime in seconds when this sample was captured.
    public let uptime: TimeInterval
    /// Measured payload bitrate written to the transport over the window, in kbps.
    public let measuredKbps: Int
    /// Encoder's nominal target bitrate for the active LDAC step, in kbps.
    public let targetKbps: Int
    /// Stream sample rate in Hz (44.1/48/88.2/96 kHz).
    public let sampleRate: Int
    /// Highest-severity link hiccup observed during this second, if any.
    public let issue: LinkIssue?
}

/// Rolling 60-second history of LDAC bitrate and link hiccups, buffered in `SessionController` so closing and
/// reopening the menu bar panel keeps the full minute.
public struct BitrateHistory: Sendable, Equatable {
    public static let windowSeconds: TimeInterval = 60
    private static let maxSamples = 65

    private struct Counters: Sendable, Equatable {
        var dropEvents = 0
        var lostFrames = 0
        var backpressureTicks = 0
        var writeErrors = 0
        var sampleRate: Int?
    }

    public private(set) var samples: [BitrateSample] = []
    private var counters: Counters?
    private var nextID = 0

    public init() {}

    public var latestUptime: TimeInterval { samples.last?.uptime ?? 0 }
    public var hasBackpressure: Bool { samples.contains { $0.issue == .backpressure } }
    public var hasDrop: Bool { samples.contains { $0.issue == .drop } }

    /// Records a 1-second `StreamStats` snapshot. Non-LDAC ticks clear the displayed samples while still advancing
    /// the cumulative counter baseline so switching back to LDAC does not flag earlier stream totals as fresh issues.
    public mutating func record(_ stats: StreamStats) {
        let prev = counters ?? Counters()
        let sameRate = prev.sampleRate == nil || prev.sampleRate == stats.sampleRate
        let hadDrop = stats.dropEvents > prev.dropEvents || (sameRate && stats.lostFrames > prev.lostFrames)
        let hadBackpressure = stats.backpressureTicks > prev.backpressureTicks || stats.writeErrors > prev.writeErrors
        counters = Counters(
            dropEvents: stats.dropEvents,
            lostFrames: stats.lostFrames,
            backpressureTicks: stats.backpressureTicks,
            writeErrors: stats.writeErrors,
            sampleRate: stats.sampleRate)

        guard stats.codec == .ldac else {
            if !samples.isEmpty { samples.removeAll(keepingCapacity: true) }
            return
        }

        let rate = LDACSampleRate(rawValue: stats.sampleRate) ?? .hz48000
        let target = stats.nominalBitrateKbps > 0
            ? stats.nominalBitrateKbps
            : LDACEncoder.nominalBitrate(quality: stats.quality, sampleRate: rate)
        let issue: LinkIssue? = hadDrop ? .drop : (hadBackpressure ? .backpressure : nil)

        nextID += 1
        samples.append(BitrateSample(
            id: nextID,
            uptime: stats.uptime,
            measuredKbps: stats.bitrateKbps,
            targetKbps: target,
            sampleRate: stats.sampleRate,
            issue: issue))

        let cutoff = stats.uptime - Self.windowSeconds
        samples.removeAll { $0.uptime < cutoff }
        if samples.count > Self.maxSamples {
            samples.removeFirst(samples.count - Self.maxSamples)
        }
    }

    /// Clears all buffered samples and resets the counter baseline for a new stream.
    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        counters = nil
    }

    /// The three user-selectable LDAC bitrate tiers (`mq`, `sq`, `hq`) for `sampleRate`, ascending:
    /// `[330, 660, 990]` at 48/96 kHz, `[303, 606, 909]` at 44.1/88.2 kHz.
    public static func referenceTiers(sampleRate: Int) -> [Int] {
        let rate = LDACSampleRate(rawValue: sampleRate) ?? .hz48000
        return LDACQuality.manualCases.reversed().map { LDACEncoder.nominalBitrate(quality: $0, sampleRate: rate) }
    }
}
