import CoreAudio
import Foundation
import os

/// Reads what the system plays into the "HiRes Buddy" virtual device: the driver mirrors its output to its input,
/// and an IOProc on the input side hands the interleaved stereo Float32 blocks to the sink as the HAL delivers them.
///
/// Volume: the driver applies its own volume control (what the Mac volume keys set, dB taper, mute included) to the
/// mirrored audio, so captured PCM is already at the user's volume — keep the Streamer's gain at 1.0, or the volume
/// is applied twice. `deviceVolume`/`onVolumeChange` are for display only.
///
/// Reading the input side needs Microphone permission for the responsible process (NSMicrophoneUsageDescription);
/// without it the HAL delivers silence, not an error.
///
/// Sample rate: the device runs at all of the driver's rates (44.1–96 kHz), and players with automatic rate switching
/// (VOX, Audirvana, Music with lossless) change it per track. While capturing, a listener on the nominal rate follows
/// it: `onRateChange` gets the new rate (the stream reconfigures to it). Only a rate the stream cannot carry is
/// changed by us: above 96 kHz the device is set to 96 000, any other rate outside 44.1/48/88.2/96 kHz to 48 000; if
/// that fails, `lastError` is set and the `onFailure` handler is called. `limitRates` narrows the set for a codec that
/// cannot carry them all (aptX HD: 44.1/48 kHz — 88.2/96 kHz and above are set to 48 000).
public final class AudioCapture: PCMSource, RateFollowingSource {
    public static let deviceName = "HiRes Buddy"

    private let device: AudioDeviceID
    /// The rate the captured PCM is at (last one reported through `onRateChange`).
    public private(set) var sampleRate: Int
    /// Main queue: the device's rate changed to this (already one of 44.1/48/88.2/96 kHz) while capturing.
    public var onRateChange: ((Int) -> Void)?
    static let streamableRates: Set<Int> = [44_100, 48_000, 88_200, 96_000]
    /// The rates the stream can carry now (`limitRates`).
    private var allowedRates = AudioCapture.streamableRates
    /// A device rate the stream could carry but the codec limit could not (e.g. 96 kHz under aptX HD), and the rate set
    /// instead: put back when the limit is lifted, and on `stop`, if the device is still at the forced rate.
    private var limitOverride: (original: Float64, forced: Float64)?
    private var rateListener: AudioObjectPropertyListenerBlock?
    private var failureHandler: (@MainActor (any Error) -> Void)?
    private var ioProcID: AudioDeviceIOProcID?
    private var sinkBox: Unmanaged<SinkBox>?
    private var volumeListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let log = Logger(subsystem: "HiResBuddy", category: "capture")

    /// Why the last `start` delivered nothing (`PCMSource.start` cannot throw); nil after a successful start.
    public private(set) var lastError: HBError?

    public var startError: (any Error)? { lastError }

    public func onFailure(_ handler: @escaping @MainActor (any Error) -> Void) { failureHandler = handler }

    private static var rateAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// Finds the device. `sampleRate` nil: capture at the device's current rate, set only when the stream cannot carry
    /// it (`followRate`); `sampleRate` given: the device is set to it.
    public init(deviceName: String = AudioCapture.deviceName, sampleRate: Int? = nil) throws {
        guard let id = OutputDeviceSwitcher(directory: CoreAudioDeviceDirectory()).deviceID(named: deviceName) else { throw HBError.deviceNotInstalled }
        device = id
        try Self.requireStereoFloatInput(id)
        let rate: Int
        let setDevice: Bool
        if let sampleRate {
            (rate, setDevice) = (sampleRate, true)
        } else {
            guard let current = Self.nominalRate(id) else { throw HBError.coreAudio(kAudioHardwareUnspecifiedError) }
            (rate, setDevice) = Self.followRate(deviceRate: current)
        }
        self.sampleRate = rate
        if setDevice, Self.nominalRate(id) != Float64(rate) {
            let status = Self.setNominalRate(id, Float64(rate))
            if status != noErr { throw HBError.coreAudio(status) }
        }
    }

    private static func setNominalRate(_ id: AudioDeviceID, _ rate: Float64) -> OSStatus {
        var rate = rate
        var address = rateAddress
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &rate)
    }

    private static func nominalRate(_ id: AudioDeviceID) -> Float64? {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = rateAddress
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr ? rate : nil
    }

    /// What to stream for a device rate: the rate itself when the stream can carry it (`allowed`); else the rate the
    /// device has to be set to (`setDevice`): 96 000 above 96 kHz when allowed, 48 000 for anything else.
    static func followRate(deviceRate: Float64, allowed: Set<Int> = streamableRates) -> (streamRate: Int, setDevice: Bool) {
        let hz = Int(deviceRate.rounded())
        if Float64(hz) == deviceRate, allowed.contains(hz) { return (hz, false) }
        return (deviceRate > 96_000 && allowed.contains(96_000) ? 96_000 : 48_000, true)
    }

    /// The device rate to put back for `override` once the limit is `allowed`, given the device is at `deviceRate`:
    /// the original when it is allowed again and the device is still at the forced rate (else the player has moved on).
    static func rateToRestore(_ override: (original: Float64, forced: Float64)?, allowed: Set<Int>,
                              deviceRate: Float64) -> Float64? {
        guard let override, allowed.contains(Int(override.original)), deviceRate == override.forced else { return nil }
        return override.original
    }

    /// Keeps the captured rate within `rates` (Hz; the codec's, e.g. aptX HD's 44.1/48 kHz): a device rate outside
    /// them is set to 48 000 (96 000 above 96 kHz when allowed); a rate it replaced is put back when a later call lifts
    /// the limit (and on `stop`). While capturing the change goes through `onRateChange` as any rate change (a failure
    /// through `onFailure`); before `start`, `sampleRate` follows the device and a rate that cannot be set throws.
    public func limitRates(to rates: Set<Int>) throws {
        let allowed = rates.intersection(Self.streamableRates)
        allowedRates = allowed.isEmpty ? Self.streamableRates : allowed
        restoreOverriddenRate()
        if ioProcID != nil { return rateChanged() }
        guard let current = Self.nominalRate(device) else { throw HBError.coreAudio(kAudioHardwareUnspecifiedError) }
        let (rate, setDevice) = Self.followRate(deviceRate: current, allowed: allowedRates)
        if setDevice, current != Float64(rate) {
            log.info("device rate \(current) Hz cannot be streamed: setting \(rate) Hz")
            try force(rate, from: current)
        }
        sampleRate = rate   // only once the device is there
    }

    /// Sets the device to `rate` and checks it took; remembers `actual` when only the codec limit forced the change.
    private func force(_ rate: Int, from actual: Float64) throws {
        let status = Self.setNominalRate(device, Float64(rate))
        guard status == noErr, Self.nominalRate(device) == Float64(rate) else {
            let error = HBError.sampleRateChanged(expected: Float64(rate), actual: actual)
            log.error("cannot set the sample rate: \(String(describing: error), privacy: .public) (status \(status))")
            throw error
        }
        if !Self.followRate(deviceRate: actual).setDevice, limitOverride == nil {
            limitOverride = (actual, Float64(rate))
        }
    }

    /// Puts back the rate the codec limit replaced, when the limit allows it again (or `stop` passes everything).
    private func restoreOverriddenRate(allowing allowed: Set<Int>? = nil) {
        guard let override = limitOverride, let deviceRate = Self.nominalRate(device) else { return }
        guard let original = Self.rateToRestore(override, allowed: allowed ?? allowedRates, deviceRate: deviceRate) else {
            if deviceRate != override.forced || allowed != nil { limitOverride = nil }   // the player moved on, or stopped
            return
        }
        limitOverride = nil
        log.info("codec limit lifted: putting the device back to \(original) Hz")
        let status = Self.setNominalRate(device, original)
        if status != noErr { log.error("cannot put the sample rate back to \(original) Hz (status \(status))") }
        // capturing: the rate listener reports it (onRateChange); before start: limitRates re-reads the device
    }

    /// Main queue: the device's nominal rate changed (or may have, at start).
    private func rateChanged() {
        guard ioProcID != nil, let actual = Self.nominalRate(device) else { return }
        let (rate, setDevice) = Self.followRate(deviceRate: actual, allowed: allowedRates)
        if setDevice {
            log.info("device rate \(actual) Hz cannot be streamed: setting \(rate) Hz")
            do { try force(rate, from: actual) } catch {
                lastError = error as? HBError
                if let failureHandler { MainActor.assumeIsolated { failureHandler(error) } }
                return
            }
        }
        guard rate != sampleRate else { return }
        log.info("source rate \(self.sampleRate) → \(rate) Hz")
        sampleRate = rate
        onRateChange?(rate)
    }

    deinit {
        stop()
        for (address, block) in volumeListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(device, &address, DispatchQueue.main, block)
        }
    }

    /// `sink` is called on the HAL's real-time IO thread; the buffer is only valid during the call.
    public func start(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void) {
        guard ioProcID == nil else { return }
        let box = Unmanaged.passRetained(SinkBox(sink))
        var procID: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcID(device, captureIOProc, box.toOpaque(), &procID)
        guard status == noErr, let procID else {
            box.release()
            fail("AudioDeviceCreateIOProcID", status)
            return
        }
        status = AudioDeviceStart(device, procID)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(device, procID)
            box.release()
            fail("AudioDeviceStart", status)
            return
        }
        ioProcID = procID
        sinkBox = box
        lastError = nil
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.rateChanged() }
        var address = Self.rateAddress
        if AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, listener) == noErr {
            rateListener = listener
        } else {
            log.error("cannot watch the sample rate")
        }
        // the rate may have moved since init: follow it once the caller is done starting
        let ref = WeakCapture(self)   // dereferenced on the main queue only, like the listener's
        DispatchQueue.main.async { ref.capture?.rateChanged() }
    }

    private func fail(_ call: String, _ status: OSStatus) {
        lastError = .coreAudio(status)
        log.error("\(call, privacy: .public) failed: \(status)")
    }

    /// Returns once the IOProc has stopped; the sink is not called afterwards.
    public func stop() {
        restoreOverriddenRate(allowing: Self.streamableRates)
        if let listener = rateListener {
            var address = Self.rateAddress
            AudioObjectRemovePropertyListenerBlock(device, &address, DispatchQueue.main, listener)
            rateListener = nil
        }
        guard let procID = ioProcID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        ioProcID = nil
        sinkBox?.release()
        sinkBox = nil
    }

    /// The device's output volume scalar (0…1, what the Mac volume keys set); 1.0 if it has no volume control.
    /// Already applied to the captured PCM by the driver.
    public var deviceVolume: Float {
        guard var address = volumeAddress() else { return 1 }
        var volume: Float32 = 1
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr else { return 1 }
        return volume
    }

    /// Calls `f` with the new `deviceVolume` on the main queue whenever the volume changes.
    public func onVolumeChange(_ f: @escaping (Float) -> Void) {
        guard var address = volumeAddress() else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            f(self.deviceVolume)
        }
        guard AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block) == noErr else { return }
        volumeListeners.append((address, block))
    }

    /// Master element if the device has one, else channel 1.
    private func volumeAddress() -> AudioObjectPropertyAddress? {
        for element in [kAudioObjectPropertyElementMain, 1] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element)
            if AudioObjectHasProperty(device, &address) { return address }
        }
        return nil
    }

    private static func requireStereoFloatInput(_ id: AudioDeviceID) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var stream = AudioStreamID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioStreamID>.size)   // the first input stream is enough
        var status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &stream)
        guard status == noErr, size > 0 else { throw HBError.unsupportedFormat }
        address.mSelector = kAudioStreamPropertyVirtualFormat
        address.mScope = kAudioObjectPropertyScopeGlobal
        var format = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format)
        if status != noErr { throw HBError.coreAudio(status) }
        let flags = format.mFormatFlags
        guard format.mFormatID == kAudioFormatLinearPCM, format.mChannelsPerFrame == 2, format.mBitsPerChannel == 32,
              flags & kAudioFormatFlagIsFloat != 0, flags & kAudioFormatFlagIsNonInterleaved == 0
        else { throw HBError.unsupportedFormat }
    }
}

private struct WeakCapture: @unchecked Sendable {
    weak var capture: AudioCapture?
    init(_ capture: AudioCapture) { self.capture = capture }
}

private final class SinkBox {
    let sink: (UnsafeBufferPointer<Float>) -> Void
    init(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void) { self.sink = sink }
}

/// Real-time thread: no allocation, no locks — hand the input buffer straight to the sink.
private func captureIOProc(_ device: AudioObjectID, _ now: UnsafePointer<AudioTimeStamp>,
                           _ input: UnsafePointer<AudioBufferList>, _ inputTime: UnsafePointer<AudioTimeStamp>,
                           _ output: UnsafeMutablePointer<AudioBufferList>, _ outputTime: UnsafePointer<AudioTimeStamp>,
                           _ context: UnsafeMutableRawPointer?) -> OSStatus {
    guard let context, input.pointee.mNumberBuffers > 0 else { return noErr }
    let buffer = input.pointee.mBuffers   // stereo interleaved: one buffer
    guard let data = buffer.mData else { return noErr }
    let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
    let pcm = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count)
    Unmanaged<SinkBox>.fromOpaque(context)._withUnsafeGuaranteedRef { $0.sink(pcm) }   // no retain/release
    return noErr
}
