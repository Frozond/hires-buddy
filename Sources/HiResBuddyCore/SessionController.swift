import AppKit
import BTStream
import Combine
import Foundation
import IOBluetooth
import LDACEncoder
import os

/// The menu bar app's model: headphone list and selection, the Hi-Res toggle, codec (LDAC / aptX HD), quality and
/// stream stats.
///
/// Enabling makes "HiRes Buddy" the default output and streams what it captures to the selected headphones
/// (a new session and Streamer each time: they are single-use). Every way out — toggle off, session Failed/Closed,
/// quit — puts the previous output back at once, waits for the headphones to reconnect to macOS (the session's
/// restore hook drops and re-pages the link) and restores the output again, retrying while only the fallback
/// output exists; the same sequence as `hiresbuddy-cli system`. When the headphones left on their own (the session
/// failed with HBErrorSinkDisconnected and the link is down) nothing pages them back: the wait is short and the
/// error stays on screen. A session that failed before taking the link over (e.g. the private-API preflight) is not
/// waited for at all: the output is restored and the error shown at once.
/// Quitting never waits for headphones that left, and a second quit cuts any wait short.
///
/// Codec: per headphones, the user's choice (`codec.<addr>`) if they still offer it, else LDAC when the cached
/// capabilities (`codecCaps.<addr>`, learned from sessions: replaced by the complete discovery of a stream's start,
/// only added to by any other — a reopen, a codec switch, an incomplete sweep) have it, else aptX HD, else LDAC as a first try. A first
/// LDAC try on headphones that turn out to have only aptX HD falls back to aptX HD by itself (after the headphones
/// are back with macOS: the failed session gave them back). Switching the codec while streaming renegotiates the
/// stream on the same link (the session's CLOSE + reopen path): no restore, no new takeover, the output stays.
@MainActor
public final class SessionController: ObservableObject {
    public enum Phase: Equatable { case off, connecting, streaming, stopping, error(String) }

    /// Test seams; the defaults are the real timings.
    struct Timing {
        var reconnectPoll: TimeInterval = 0.25
        /// After Closed, or Failed after a takeover: the restore hook needs the link to drop, then re-pages it.
        /// A session that failed before any takeover is not waited for at all.
        var reconnectTimeout: TimeInterval = 80
        /// After the headphones left on their own (link down): nothing pages them back; only a quick return counts.
        var headphonesLeftTimeout: TimeInterval = 5
        /// The headphones' CoreAudio output appears a moment after the link is back.
        var restoreRetry: TimeInterval = 0.5
        var restoreTries = 10
        /// stop waits for SUSPEND and CLOSE answers, at most 1 s each.
        var closeTimeout: TimeInterval = 5
        /// While streaming, the default output leaving HiRes Buddy this soon after a device came or went is macOS's
        /// own "preferred device" pick (e.g. coreaudiod moving it to the speakers): HiRes Buddy is put back.
        var systemOutputSwitchWindow: TimeInterval = 2
        /// Automatic put-backs per stream; beyond that the change is shown to the user instead of fought.
        var maxAutoReapplies = 3
    }

    private enum Keys {
        static let address = "headphoneAddress"
        static let quality = "defaultQuality"
        static let qualityMode = "qualityMode"
        /// Spike knob, no UI: seconds (0…60) between the takeover's transport and START.
        static let startDelay = "startDelayAfterTakeover"
        /// LDAC sample-rate mask learned from a session, per address; 0 = the session found no LDAC.
        static func ldacRates(_ address: String) -> String { "ldacRates.\(address)" }
        /// The user's codec choice per address (`CodecKind` raw value).
        static func codec(_ address: String) -> String { "codec.\(address)" }
        /// `CodecCapabilities` (JSON) learned from sessions, per address.
        static func codecCaps(_ address: String) -> String { "codecCaps.\(address)" }
    }

    @Published public private(set) var phase: Phase = .off
    @Published public var headphones: [Headphones] = []
    /// Not persisted by itself: an automatic pick must not become the user's choice. See `selectHeadphones`.
    @Published public var selected: Headphones? {
        didSet { if selected?.id != oldValue?.id { loadCodecChoice() } }
    }
    /// The codec to stream with. Setting it is the user's choice: persisted for the selected headphones and, while
    /// streaming, applied at once (the stream is renegotiated on the same link). See the type's comment for the default.
    @Published public var codec: CodecKind = .ldac {
        didSet {
            guard codec != oldValue else { return }
            if !settingCodecInternally, let id = selected?.id { defaults.set(codec.rawValue, forKey: Keys.codec(id)) }
            applyCodecToStream()
        }
    }
    /// The codecs the selected headphones offered to an earlier session (LDAC first); empty while unknown.
    @Published public private(set) var availableCodecs: [CodecKind] = []
    /// The codec picker is worth showing: the headphones offer more than one.
    public var showsCodecPicker: Bool { availableCodecs.count >= 2 }
    /// The last manual quality (990/660/330). Setting it chooses `.manual(quality)`.
    @Published public var quality: LDACQuality {
        didSet {
            defaults.set(quality.rawValue, forKey: Keys.quality)
            if qualityMode != .manual(quality) { qualityMode = .manual(quality) }
            streamer?.quality = quality
        }
    }
    /// Manual quality or Auto (picked by the stream from the link's health); persisted, `.auto` by default.
    @Published public var qualityMode: QualityMode {
        didSet {
            guard qualityMode != oldValue else { return }
            if let data = try? JSONEncoder().encode(qualityMode) { defaults.set(data, forKey: Keys.qualityMode) }
            if case .manual(let q) = qualityMode, quality != q { quality = q }
            streamer?.qualityMode = qualityMode
        }
    }
    @Published public private(set) var stats: StreamStats?
    /// Rolling 60-second LDAC bitrate history (kept even while the panel popover is closed).
    @Published public private(set) var bitrateHistory = BitrateHistory()
    /// From the end of a stream until the headphones are back with macOS and the output is restored.
    @Published public private(set) var isReturningHeadphones = false
    /// The stream ended because the headphones went away (link down): shown as the error, not as "returning".
    @Published public private(set) var headphonesLeft = false
    @Published public private(set) var isInstallingDriver = false
    /// Why the last driver install failed; nil otherwise.
    @Published public private(set) var driverInstallError: String?

    /// While streaming: the name of the output that took over from HiRes Buddy by a manual switch (or after the
    /// automatic put-backs ran out); nil while HiRes Buddy is the output. See `reapplyOutput`.
    @Published public private(set) var outputDiverted: String?

    /// The "HiRes Buddy" virtual device is present (as of the last `recheckDriver`).
    @Published public private(set) var driverInstalled = false

    /// The panel's status line. A failure's text stays the main line even while the headphones are on their way
    /// back to macOS (see `statusNote`); a plain stop shows the return itself.
    public var statusLine: String {
        if fallingBackToAptXHD { return "No LDAC — connecting over aptX HD…" }
        switch phase {
        case .error(let message): return message
        case .stopping: return "Returning the headphones to macOS…"
        case _ where isReturningHeadphones: return "Returning the headphones to macOS…"
        case .off: return selected?.isConnected == true ? "Connected · macOS system sound" : "Not connected"
        case .connecting: return "Connecting over \(codec.displayName)…"
        case .streaming: return "\(stats?.codecName ?? codec.displayName) · streaming"
        }
    }

    /// A small secondary line under `statusLine`: set while returning the headphones after a failure (not when
    /// they left on their own — nothing is being returned then).
    public var statusNote: String? {
        guard case .error = phase, isReturningHeadphones, !headphonesLeft else { return nil }
        return "returning the headphones…"
    }

    /// The selected headphones are connected and the driver is installed. LDAC support does not gate it: unknown
    /// is learned by trying (a session without LDAC fails fast with HBErrorNoHiResCodec), and a cached "no LDAC" is only
    /// shown as a hint — the toggle stays available for a retry.
    public var canEnable: Bool {
        guard let selected else { return false }
        return selected.isConnected && driverInstalled && !isReturningHeadphones
    }

    /// A stream exists or the headphones are still on their way back to macOS: quitting must wait.
    public var hasActiveSession: Bool { streamer != nil || isReturningHeadphones }

    private(set) var streamer: Streamer?
    /// The current stream's session: its discovered LDAC rates are cached once it streams.
    private var session: HBAVDTPSession?
    private let defaults: UserDefaults
    private let listPaired: @MainActor () -> [Headphones]
    /// A session on the headphones with this address, not started; nil when the address is malformed. Takes the address,
    /// not an IOBluetoothDevice: creating one needs Bluetooth permission, which the tests must not depend on.
    private let makeSession: @MainActor (String) -> HBAVDTPSession?
    private let makeCapture: @MainActor () throws -> PCMSource
    private let switcher: OutputDeviceSwitcher
    private let isConnected: @MainActor (String) -> Bool
    private let requestMicrophone: @MainActor (@escaping @MainActor @Sendable (Bool) -> Void) -> Void
    private let installer: @MainActor () async throws -> Void
    private let timing: Timing
    /// Monotonic seconds, for telling a system output switch from a manual one.
    private let clock: @MainActor () -> TimeInterval
    /// When a device last came or went (`clock`), while the output is watched.
    private var lastDeviceListChange: TimeInterval?
    /// Automatic HiRes Buddy put-backs in the current stream.
    private var autoReapplies = 0
    private let log = Logger(subsystem: "HiResBuddy", category: "app")
    /// Address of the headphones being streamed to.
    private var address = ""
    /// The current session has reached Streaming once: any discovery after that is a reopen's (merged into the
    /// cache, never replacing it).
    private var sessionStreamed = false
    private var quitCompletions: [@MainActor () -> Void] = []
    /// The stream's source, kept to hold its rate within the codec's (`limitRates`).
    private var capture: PCMSource?
    private var settingCodecInternally = false
    /// A first LDAC try found only aptX HD: once the headphones are back with macOS, start again with aptX HD.
    private var fallingBackToAptXHD = false

    public convenience init() {
        self.init(defaults: .standard)
    }

    init(defaults: UserDefaults,
         listPaired: @escaping @MainActor () -> [Headphones] = { HeadphoneDiscovery.pairedA2DPDevices() },
         makeSession: @escaping @MainActor (String) -> HBAVDTPSession? = { address in
             IOBluetoothDevice(addressString: address).map { HBAVDTPSession(device: $0, helper: HBTransportHelperClient()) }
         },
         makeCapture: @escaping @MainActor () throws -> PCMSource = {
             try AudioCapture()   // at the device's current rate
         },
         switcher: OutputDeviceSwitcher = OutputDeviceSwitcher(persistingIn: .standard),
         isConnected: @escaping @MainActor (String) -> Bool = { IOBluetoothDevice(addressString: $0)?.isConnected() ?? false },
         requestMicrophone: @escaping @MainActor (@escaping @MainActor @Sendable (Bool) -> Void) -> Void = MicrophonePermission.request,
         installer: @escaping @MainActor () async throws -> Void = { try await DriverInstaller.install() },
         timing: Timing = Timing(),
         clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.defaults = defaults
        self.listPaired = listPaired
        self.makeSession = makeSession
        self.makeCapture = makeCapture
        self.switcher = switcher
        self.isConnected = isConnected
        self.requestMicrophone = requestMicrophone
        self.installer = installer
        self.timing = timing
        self.clock = clock
        driverInstalled = switcher.deviceID(named: AudioCapture.deviceName) != nil
        let saved = defaults.object(forKey: Keys.quality).flatMap { $0 as? Int }.flatMap(LDACQuality.init)
        var mode = defaults.data(forKey: Keys.qualityMode).flatMap { try? JSONDecoder().decode(QualityMode.self, from: $0) }
        if mode == nil, let saved, LDACQuality.manualCases.contains(saved) {
            // Stage 1 saved only a manual quality: keep it as the user's choice instead of switching them to Auto.
            mode = .manual(saved)
            if let data = try? JSONEncoder().encode(mode) { defaults.set(data, forKey: Keys.qualityMode) }
        }
        let resolved = mode ?? .auto
        qualityMode = resolved
        if case .manual(let q) = resolved {
            quality = q
        } else {
            quality = saved ?? .sq
        }
    }

    // MARK: - Launch

    /// At launch, with no stream: a crash can leave "HiRes Buddy" as the default output (nothing feeds it any more).
    /// Puts back the output remembered by the crashed run, else the fallback output.
    public func restoreStuckOutput() {
        guard streamer == nil, !isReturningHeadphones else { return }
        do {
            switch try switcher.restoreIfStuck() {
            case .restored(let name)?: log.info("launch: output was stuck on HiRes Buddy, restored to \(name, privacy: .public)")
            case .fallback(let name)?: log.info("launch: output was stuck on HiRes Buddy, previous one absent, on \(name, privacy: .public)")
            case .nothingToRestore?: log.error("launch: output stuck on HiRes Buddy and no other output exists")
            case nil: break
            }
        } catch {
            log.error("launch: cannot restore the default output: \(error)")
        }
    }

    // MARK: - Headphones

    /// Lists paired A2DP headphones with the LDAC rates cached from earlier sessions (unknown until the first one).
    /// Keeps a manual selection (the saved address), else the saved address, else an automatic pick that is still
    /// connected, else the first connected pair. Not while streaming.
    ///
    /// Never probes: opening the AVDTP signaling channel while macOS owns A2DP makes the sink drop the link.
    public func refreshHeadphones() {
        guard streamer == nil, !isReturningHeadphones else { return }
        let found = listPaired().map { h in
            Headphones(id: h.id, name: h.name, isConnected: h.isConnected, ldacSampleRates: cachedLDACRates(h.id))
        }
        headphones = found
        let saved = defaults.string(forKey: Keys.address).flatMap { id in found.first { $0.id == id } }
        let current = selected.flatMap { s in found.first { $0.id == s.id } }
        // A saved address that is present wins even when disconnected; an automatic pick (not saved) only while it is
        // connected — else the first connected pair (not saved either).
        let autoPick = current.flatMap { $0.isConnected ? $0 : nil }
        selected = saved ?? autoPick ?? found.first { $0.isConnected } ?? current ?? found.first
        loadCodecChoice()
    }

    /// The user's own choice (the Picker): selected and remembered across launches.
    public func selectHeadphones(_ h: Headphones) {
        selected = h
        defaults.set(h.id, forKey: Keys.address)
    }

    // MARK: - Toggle

    public func setEnabled(_ on: Bool) {
        on ? enable() : disable()
    }

    private func enable() {
        guard canEnable, streamer == nil, let target = selected else { return }
        switch phase {
        case .off, .error: break
        default: return
        }
        phase = .connecting
        requestMicrophone { [weak self] granted in self?.microphoneAnswered(granted, target) }
    }

    private func microphoneAnswered(_ granted: Bool, _ target: Headphones) {
        guard phase == .connecting, streamer == nil else { return }   // switched off while the prompt was up
        guard granted else {
            return fail("No microphone access: allow HiRes Buddy in System Settings → "
                        + "Privacy & Security → Microphone (without it, sound can't be captured)")
        }
        start(target)
    }

    private func start(_ target: Headphones) {
        let capture: PCMSource
        do { capture = try makeCapture() } catch {
            return fail("The HiRes Buddy device is unavailable — reinstall the driver (\(error))")
        }
        // Start at the rate the player has set (AudioCapture already brought it into 44.1–96 kHz), within the codec's.
        let rateSource = capture as? RateFollowingSource
        do { try rateSource?.limitRates(to: codec.supportedRates) } catch {
            return fail("Couldn't set HiRes Buddy to a sample rate \(codec.displayName) supports (\(error))")
        }
        guard let session = makeSession(target.id) else { return fail("Invalid address \(target.id)") }
        guard let output = switcher.deviceID(named: AudioCapture.deviceName) else {
            return fail("The HiRes Buddy device has disappeared — reinstall the driver")
        }
        do { try switcher.switchTo(output) } catch {
            return fail("Couldn't make HiRes Buddy the default output (\(error))")
        }
        address = target.id
        autoReapplies = 0
        // The driver applies the Mac's volume itself: the Streamer's gain stays 1.
        self.session = session
        // Spike knob, no UI: `defaults write <app> startDelayAfterTakeover -float 12`
        session.startDelayAfterTakeover = Self.startDelay(defaults.double(forKey: Keys.startDelay))
        sessionStreamed = false
        self.capture = capture
        let rate = rateSource.flatMap { LDACSampleRate(rawValue: $0.sampleRate) } ?? .hz48000
        bitrateHistory.reset()
        let streamer = Streamer(session: session, codec: codec, sampleRate: rate, quality: quality)
        // Auto is LDAC's: under aptX HD the Streamer keeps the mode without acting on it (nothing is persisted).
        streamer.qualityMode = qualityMode
        streamer.onStats = { [weak self] s in
            self?.stats = s
            self?.bitrateHistory.record(s)
        }
        streamer.onStateChange = { [weak self] state, err in self?.sessionChanged(state, err) }
        // A switch the session could not start was reverted (or its retry worked): the picker follows.
        streamer.onCodecChange = { [weak self, weak streamer] kind in
            guard let self, let streamer, self.streamer === streamer else { return }
            self.codec = kind
        }
        self.streamer = streamer
        // The player switched the rate (e.g. per track): the stream follows (the panel's stats show the new rate).
        (capture as? RateFollowingSource)?.onRateChange = { [weak self, weak streamer] hz in
            MainActor.assumeIsolated {
                guard let streamer, self?.streamer === streamer, let rate = LDACSampleRate(rawValue: hz) else { return }
                self?.log.info("source rate → \(hz) Hz: reconfiguring the stream")
                streamer.reconfigure(sampleRate: rate)
            }
        }
        log.notice("enable: \(target.name, privacy: .public) \(target.id, privacy: .public), \(self.codec.displayName, privacy: .public), \(String(describing: self.qualityMode), privacy: .public)")
        do { try streamer.start(source: capture) } catch {
            self.streamer = nil
            self.session = nil
            self.capture = nil
            restoreOutput()
            fail("Couldn't start the \(codec.displayName) encoder (\(error))")
        }
    }

    private func disable() {
        switch phase {
        case .connecting where streamer == nil:
            phase = .off   // the microphone prompt is still up; its answer is ignored
        case .connecting, .streaming:
            guard let streamer else { return }
            fallingBackToAptXHD = false
            phase = .stopping
            stopWatchingOutput()
            log.info("disable")
            restoreOutput()
            streamer.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + timing.closeTimeout) { [weak self, weak streamer] in
                MainActor.assumeIsolated {
                    guard let self, let streamer, self.streamer === streamer, !self.isReturningHeadphones else { return }
                    self.log.error("no Closed within \(self.timing.closeTimeout) s")
                    self.restoreOutput()
                    self.finishReturn()
                }
            }
        case .error:
            if !isReturningHeadphones { phase = .off }
        case .off, .stopping:
            break
        }
    }

    // MARK: - Quit

    /// Stops the stream and waits until the headphones are back with macOS and the output is restored, then calls
    /// `terminate`. Immediately when nothing is streaming. Cuts the wait short — output restored now, terminate
    /// at once — when the headphones left on their own (nothing is paging them), or when quit is asked again while
    /// an earlier quit is still waiting.
    public func quit(_ terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }) {
        guard hasActiveSession else {
            if phase == .connecting { phase = .off }
            return terminate()
        }
        let again = !quitCompletions.isEmpty
        quitCompletions.append(terminate)
        if phase == .connecting || phase == .streaming { return disable() }
        if isReturningHeadphones && (headphonesLeft || again) {
            log.info("quit: not waiting for the headphones any longer")
            restoreOutput()
            finishReturn()
        }
    }

    // MARK: - Session end and the way back to macOS

    private func sessionChanged(_ state: HBSessionState, _ err: Error?) {
        switch state {
        case .streaming:
            if phase == .connecting {
                phase = .streaming
                startWatchingOutput()
                log.notice("streaming: \(self.streamer?.codec.displayName ?? self.codec.displayName, privacy: .public) \(self.streamer?.sampleRate.rawValue ?? 0) Hz, \(String(describing: self.qualityMode), privacy: .public)")
            }
            if let rates = session?.discoveredLDACRates, rates != 0 { rememberLDACRates(rates, for: address) }
            // Every free endpoint was asked before SET_CONFIGURATION: the start's complete discovery is the
            // headphones' whole offer. A reopen's (rate change, codec switch) only adds to what is known.
            if let session {
                learnCaps(from: session, initial: !sessionStreamed)
            }
            sessionStreamed = true
        case .closed:
            log.info("session closed")
            if phase != .stopping { phase = .error("The headphones closed the stream") }   // not asked for: say so
            sessionEnded(failed: false)
        case .failed:
            log.error("session failed: \(err.map { "\($0)" } ?? "?", privacy: .public)")
            let streamedCodec = streamer?.codec ?? codec
            // "No LDAC" only when free sink endpoints answered and none had it; all in use says nothing.
            var offered: CodecCapabilities?
            if Self.isNoHiResCodec(err), let session, session.discoveredSinkCount > 0 {
                let caps = CodecCapabilities(discovered: session.discoveredCapabilities)
                learnCaps(from: session, initial: !sessionStreamed)
                if session.discoveryComplete && !sessionStreamed {
                    // every free endpoint was asked at the start: what they offered is the whole picture
                    offered = caps
                    if session.discoveredLDACRates == 0 { rememberLDACRates(0, for: address) }
                }
            }
            // Wait for the return only when the session's restore hook actually ran: on its own failures only
            // after a takeover, on a stop (the Streamer ending the stream) unless the link was already down.
            // No session here is not expected (it lives as long as the streamer): then wait, as stage 1 did.
            let returning = session?.restoredSystemAudio ?? true
            // The headphones left on their own (link down): on a sink disconnect, or on any failure whose restore
            // was skipped (e.g. powered off mid-stream, then a Streamer-side failure). Short wait, then re-apply.
            let left = (Self.isSinkDisconnected(err) || !returning) && !isConnected(address)
            if left { log.info("the headphones left (link down): not waiting for a reconnect") }
            if phase != .stopping {
                if !left, quitCompletions.isEmpty, streamedCodec == .ldac, let offered,
                   !offered.available.contains(.ldac), offered.available.contains(.aptxHD) {
                    log.info("no LDAC, aptX HD offered: retrying with aptX HD once the headphones are back")
                    fallingBackToAptXHD = true
                    phase = .connecting
                } else {
                    phase = .error(Self.describe(err, session: session, codec: streamedCodec,
                                                 sampleRate: streamer?.sampleRate.rawValue ?? 48_000))
                }
            }
            sessionEnded(failed: true, headphonesLeft: left, returning: returning)
        default:
            break
        }
    }

    /// Restores the output at once (usually onto the fallback: the headphones' output is gone during the stream),
    /// then waits for the restore hook's reconnect before restoring again.
    /// `headphonesLeft`: the link is already down and nothing pages it: a short wait for them to come back by
    /// themselves (already "seen disconnected"). `returning` NO: the session's restore hook did not run (it failed
    /// before taking the link over) — the headphones never left macOS, so the output is restored and the stream is
    /// over at once.
    private func sessionEnded(failed: Bool, headphonesLeft left: Bool = false, returning: Bool = true) {
        guard streamer != nil, !isReturningHeadphones else { return }
        log.notice("stopped: \(failed ? "failed" : "closed", privacy: .public)\(left ? ", headphones left" : "", privacy: .public)")
        stats = nil
        bitrateHistory.reset()
        stopWatchingOutput()
        restoreOutput()
        if failed && !left && !returning {
            log.info("failed before any takeover: nothing to wait for")
            return finishReturn()
        }
        isReturningHeadphones = true
        headphonesLeft = left
        let seconds = left ? timing.headphonesLeftTimeout : timing.reconnectTimeout
        let checks = Int((seconds / timing.reconnectPoll).rounded())
        if left && !quitCompletions.isEmpty { return finishReturn() }   // a quit is waiting: nothing to wait for
        waitForReconnect(sawDisconnect: left, checksLeft: checks, streamer: streamer)
    }

    /// The restore hook drops the link first, so "reconnected" means connected after having been seen disconnected.
    private func waitForReconnect(sawDisconnect: Bool, checksLeft: Int, streamer: Streamer?) {
        after(timing.reconnectPoll) { [self] in
            guard isReturningHeadphones, self.streamer === streamer else { return }   // cut short by quit
            let connected = isConnected(address)
            if sawDisconnect && connected {
                log.info("headphones reconnected")
                return restoreAfterReconnect(triesLeft: timing.restoreTries)
            }
            if checksLeft <= 0 {
                log.error("headphones did not reconnect in time")
                restoreOutput()
                return finishReturn()
            }
            waitForReconnect(sawDisconnect: sawDisconnect || !connected, checksLeft: checksLeft - 1, streamer: streamer)
        }
    }

    /// Retries while only the fallback is available or the restore throws, up to `restoreTries` attempts.
    private func restoreAfterReconnect(triesLeft: Int) {
        guard isReturningHeadphones else { return }   // cut short by quit
        switch restoreOutput() {
        case .restored?, .nothingToRestore?:
            finishReturn()
        case .fallback?, nil:
            guard triesLeft > 1 else {
                log.error("previous output not restored after \(self.timing.restoreTries) tries")
                return finishReturn()
            }
            after(timing.restoreRetry) { [self] in restoreAfterReconnect(triesLeft: triesLeft - 1) }
        }
    }

    private func finishReturn() {
        stopWatchingOutput()
        streamer = nil   // kept until now: the session's restore hook runs on in the background
        session = nil
        capture = nil
        stats = nil
        bitrateHistory.reset()
        isReturningHeadphones = false
        headphonesLeft = false
        if phase == .stopping { phase = .off }
        if !quitCompletions.isEmpty {
            fallingBackToAptXHD = false
            let completions = quitCompletions
            quitCompletions = []
            completions.forEach { $0() }
            return
        }
        refreshHeadphones()
        if fallingBackToAptXHD { fallBackToAptXHD() }
    }

    /// The second half of the automatic fallback: the headphones are back with macOS, start again with aptX HD (not
    /// persisted as the user's choice; the cached capabilities make it the default from now on anyway).
    private func fallBackToAptXHD() {
        fallingBackToAptXHD = false
        phase = .off
        setCodecInternally(.aptxHD)
        guard canEnable else {
            return fail("No LDAC on these headphones, and aptX HD couldn't start: they didn't reconnect — turn Hi-Res on again")
        }
        enable()
    }

    // MARK: - The default output while streaming

    /// Puts HiRes Buddy back as the default output after the user (or macOS, past the automatic put-backs) chose
    /// another one during the stream. The output to come back to after the stream stays the one from before it.
    public func reapplyOutput() {
        guard phase == .streaming, let ours = switcher.deviceID(named: AudioCapture.deviceName) else { return }
        do {
            try switcher.reapply(ours)
            log.info("output put back on HiRes Buddy by the user")
            outputDiverted = nil
        } catch {
            log.error("cannot put the output back on HiRes Buddy: \(error)")
        }
    }

    /// The default output can leave HiRes Buddy mid-stream (coreaudiod picks a "preferred" device when one comes or
    /// goes; the user picks one in Control Center): the music would go to that device, not the headphones.
    private func startWatchingOutput() {
        lastDeviceListChange = nil
        switcher.onDeviceListChanged = { [weak self] in
            MainActor.assumeIsolated { self?.lastDeviceListChange = self?.clock() }
        }
        switcher.onDefaultOutputChanged = { [weak self] id in
            MainActor.assumeIsolated { self?.defaultOutputChanged(to: id) }
        }
    }

    private func stopWatchingOutput() {
        switcher.onDefaultOutputChanged = nil
        switcher.onDeviceListChanged = nil
        lastDeviceListChange = nil
        outputDiverted = nil
    }

    /// Shortly after a device list change: macOS's own switch, undone (up to `maxAutoReapplies` per stream).
    /// Otherwise (or past the cap): the user's, shown with a way back (`reapplyOutput`).
    private func defaultOutputChanged(to id: AudioDeviceID) {
        guard phase == .streaming, let ours = switcher.deviceID(named: AudioCapture.deviceName) else { return }
        if id == ours {
            outputDiverted = nil
            return
        }
        guard id != AudioDeviceID(kAudioObjectUnknown), let name = switcher.name(of: id) else {
            // No output (unknown, or not an output device): the music goes nowhere it could be taken from.
            outputDiverted = nil
            return
        }
        let bySystem = lastDeviceListChange.map { clock() - $0 <= timing.systemOutputSwitchWindow } ?? false
        if bySystem && autoReapplies < timing.maxAutoReapplies {
            autoReapplies += 1
            log.info("default output moved to \(name, privacy: .public) after a device change: putting HiRes Buddy back (\(self.autoReapplies)/\(self.timing.maxAutoReapplies))")
            do {
                try switcher.reapply(ours)
                return
            } catch {
                log.error("cannot put the output back on HiRes Buddy: \(error)")
            }
        } else if bySystem {
            log.info("default output moved to \(name, privacy: .public) again: not fighting it, asking the user")
        } else {
            log.info("default output switched to \(name, privacy: .public) during the stream")
        }
        outputDiverted = name
    }

    // MARK: - Codec choice and capability cache

    /// The selected headphones' codecs (cached) and codec: the saved choice if still offered, else the first offered
    /// (LDAC before aptX HD), else LDAC. Not persisted.
    private func loadCodecChoice() {
        let caps = selected.flatMap { cachedCaps($0.id) }
        availableCodecs = caps?.available ?? []
        let saved = selected.flatMap { defaults.string(forKey: Keys.codec($0.id)) }.flatMap(CodecKind.init(rawValue:))
        if let saved, caps == nil || availableCodecs.contains(saved) {
            setCodecInternally(saved)
        } else {
            setCodecInternally(availableCodecs.first ?? .ldac)
        }
    }

    /// Sets `codec` without making it the user's choice.
    private func setCodecInternally(_ kind: CodecKind) {
        settingCodecInternally = true
        codec = kind
        settingCodecInternally = false
    }

    /// While streaming (or connecting): the Streamer renegotiates the stream with the new codec on the same session,
    /// then the capture is held within the codec's rates (aptX HD: 44.1/48 kHz).
    private func applyCodecToStream() {
        guard let streamer, phase == .streaming || phase == .connecting else { return }
        log.notice("codec → \(self.codec.displayName, privacy: .public) while streaming: renegotiating on the same link")
        streamer.switchCodec(to: codec)
        // capturing: a rate that cannot be set is reported through the source's onFailure, not thrown
        do { try (capture as? RateFollowingSource)?.limitRates(to: codec.supportedRates) } catch {
            log.error("cannot hold the capture within \(self.codec.displayName, privacy: .public)'s rates: \(error)")
        }
    }

    /// The codecs cached for an address, if a session has learned them.
    public func knownCodecs(_ address: String) -> [CodecKind]? {
        cachedCaps(address)?.available
    }

    private func cachedCaps(_ address: String) -> CodecCapabilities? {
        defaults.data(forKey: Keys.codecCaps(address)).flatMap { try? JSONDecoder().decode(CodecCapabilities.self, from: $0) }
    }

    /// What a session found, into the cache: a complete discovery at the stream's start replaces it; any other —
    /// incomplete (an endpoint did not answer), or a reopen's — is merged in (a codec seen is never forgotten on its
    /// account: e.g. a reopen's sweep that missed a busy endpoint). Nothing found: nothing to learn.
    private func learnCaps(from session: HBAVDTPSession, initial: Bool) {
        let found = CodecCapabilities(discovered: session.discoveredCapabilities)
        if initial && session.discoveryComplete { return rememberCaps(found, for: address) }
        guard found != CodecCapabilities() else { return }
        let known = cachedCaps(address) ?? CodecCapabilities()
        rememberCaps(CodecCapabilities(ldacRates: known.ldacRates | found.ldacRates,
                                       aptxHDRates: known.aptxHDRates | found.aptxHDRates,
                                       aptxHDChannels: known.aptxHDChannels | found.aptxHDChannels), for: address)
    }

    /// Stores the cached capabilities (see `learnCaps`).
    private func rememberCaps(_ caps: CodecCapabilities, for address: String) {
        guard !address.isEmpty, caps != cachedCaps(address), let data = try? JSONEncoder().encode(caps) else { return }
        defaults.set(data, forKey: Keys.codecCaps(address))
        log.info("codecs for \(address, privacy: .public): \(caps.available.map(\.displayName).joined(separator: ", "), privacy: .public) (LDAC 0x\(String(caps.ldacRates, radix: 16), privacy: .public), aptX HD 0x\(String(caps.aptxHDRates, radix: 16), privacy: .public))")
        if selected?.id == address { availableCodecs = caps.available }
    }

    // MARK: - LDAC capability cache

    private func cachedLDACRates(_ address: String) -> UInt8? {
        (defaults.object(forKey: Keys.ldacRates(address)) as? Int).flatMap { UInt8(exactly: $0) }
    }

    /// Caches what a session learned about the headphones' LDAC support and shows it in the list and selection.
    private func rememberLDACRates(_ rates: UInt8, for address: String) {
        guard !address.isEmpty, cachedLDACRates(address) != rates else { return }
        defaults.set(Int(rates), forKey: Keys.ldacRates(address))
        log.info("LDAC rates for \(address, privacy: .public): \(rates)")
        func update(_ h: Headphones) -> Headphones {
            h.id == address ? Headphones(id: h.id, name: h.name, isConnected: h.isConnected, ldacSampleRates: rates) : h
        }
        headphones = headphones.map(update)
        if let selected, selected.id == address { self.selected = update(selected) }
    }

    @discardableResult
    private func restoreOutput() -> OutputDeviceSwitcher.RestoreResult? {
        do {
            let result = try switcher.restore()
            switch result {
            case .restored(let name): log.info("output restored to \(name, privacy: .public)")
            case .fallback(let name): log.info("previous output absent for now, output on \(name, privacy: .public)")
            case .nothingToRestore: break
            }
            return result
        } catch {
            log.error("cannot restore the default output: \(error)")
            return nil
        }
    }

    private func fail(_ message: String) {
        log.error("\(message, privacy: .public)")
        phase = .error(message)
    }

    private func after(_ seconds: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { body() } }
    }

    // MARK: - Driver

    /// Looks for the "HiRes Buddy" device again (the panel calls this when it opens).
    public func recheckDriver() {
        let present = switcher.deviceID(named: AudioCapture.deviceName) != nil
        if present != driverInstalled { driverInstalled = present }
    }

    /// Installs the bundled driver (administrator password prompt), then re-checks for the device.
    public func installDriver() {
        guard !isInstallingDriver else { return }
        isInstallingDriver = true
        driverInstallError = nil
        Task {
            do { try await installer() } catch {
                driverInstallError = "\(error)"
                isInstallingDriver = false   // nothing was installed: nothing to wait for
                return
            }
            // coreaudiod restarts and publishes the device a moment later
            for _ in 0..<10 where !driverInstalled {
                try? await Task.sleep(for: .seconds(1))
                recheckDriver()
            }
            isInstallingDriver = false
        }
    }

    // MARK: - Helpers

    /// The start-delay spike knob as given (defaults or CLI): negative, NaN or infinite → 0, at most 60 s.
    public static func startDelay(_ seconds: Double) -> TimeInterval {
        seconds.isFinite ? min(max(0, seconds), 60) : 0
    }

    static func isSinkDisconnected(_ err: Error?) -> Bool {
        guard let e = err as NSError? else { return false }
        return e.domain == HBErrorDomain && e.code == HBSessionError.errorSinkDisconnected.rawValue
    }

    static func isNoHiResCodec(_ err: Error?) -> Bool {
        guard let e = err as NSError? else { return false }
        return e.domain == HBErrorDomain && e.code == HBSessionError.errorNoHiResCodec.rawValue
    }

    /// `describe`, telling apart the HBErrorNoHiResCodec cases the session can see for the codec asked for.
    static func describe(_ err: Error?, session: HBAVDTPSession?, codec: CodecKind = .ldac,
                         sampleRate: Int = 48_000) -> String {
        guard Self.isNoHiResCodec(err), let session else { return describe(err) }
        if session.discoveredSinkCount == 0 { return "The headphones' audio channel is busy (another device?) — try again" }
        let caps = CodecCapabilities(discovered: session.discoveredCapabilities)
        switch codec {
        case .ldac where session.discoveredLDACRates != 0:
            return "The headphones don't support LDAC at \(Self.khz(Double(sampleRate))) kHz stereo"
        case .aptxHD where caps.aptxHDRates != 0:
            return "The headphones don't support aptX HD at \(Self.khz(Double(sampleRate))) kHz stereo"
        case .aptxHD where !caps.available.isEmpty:
            return "The headphones don't support aptX HD (available: \(caps.available.map(\.displayName).joined(separator: ", ")))"
        default:
            return describe(err)
        }
    }

    static func describe(_ err: Error?) -> String {
        if let failure = err as? StreamFailure {
            switch failure {
            case .captureFailed(let e): return "Couldn't capture sound: \(e)"
            case .sourceFailed(HBError.sampleRateChanged(let expected, let actual)):
                return "The HiRes Buddy sample rate changed to \(Self.khz(actual)) kHz and didn't return "
                    + "to \(Self.khz(expected)) kHz — the stream was stopped"
            case .sourceFailed(let e): return "Sound capture was interrupted: \(e)"
            case .encoderFailed(let e): return "Couldn't set the encoder to the new sample rate: \(e)"
            }
        }
        guard let e = err as NSError?, e.domain == HBErrorDomain else {
            return "The stream was interrupted" + (err.map { ": \($0.localizedDescription)" } ?? "")
        }
        let detail = " (code \(e.code): \(e.localizedDescription))"
        switch HBSessionError.Code(rawValue: e.code) {
        case .errorSinkRejected?: return "The headphones rejected the stream"
        case .errorNoHiResCodec?: return "The headphones don't support Hi-Res codecs"
        case .errorSinkDisconnected?: return "The headphones disconnected"
        case .errorChannelOpenFailed?: return "Couldn't connect to the headphones" + detail
        case .errorTransportFailed?: return "Couldn't open the audio channel (hiresbuddy-transport)"
        case .errorTimeout?: return "The headphones aren't responding"
        case .errorPrivateAPIUnavailable?:
            return "This version of macOS doesn't support the Bluetooth interface HiRes Buddy needs" + detail
        default: return "Session error" + detail
        }
    }

    private static func khz(_ hz: Double) -> String {
        hz.truncatingRemainder(dividingBy: 1000) == 0 ? String(Int(hz / 1000)) : String(format: "%.1f", hz / 1000)
    }
}
