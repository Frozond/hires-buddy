// hiresbuddy-cli probe — paired A2DP devices and their LDAC support.
// hiresbuddy-cli play <wav> [--addr …] [--codec ldac|aptxhd] [--quality hq|sq|mq|auto] — playback of a WAV file.
// hiresbuddy-cli system [--addr …] [--codec ldac|aptxhd] [--quality hq|sq|mq|auto] — system audio via HiRes Buddy.
// --codec defaults to ldac; --quality is LDAC's (aptX HD has none). aptX HD runs at 44.1/48 kHz only.
import BTStream
import Foundation
import HiResBuddyCore
import IOBluetooth
import LDACEncoder

setvbuf(stdout, nil, _IOLBF, 0)

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func die(_ message: String, code: Int32 = 64) -> Never {
    printError(message)
    exit(code)
}

let usage = """
    usage: hiresbuddy-cli probe
           hiresbuddy-cli play <wav> [--addr xx-xx-xx-xx-xx-xx] [--codec ldac|aptxhd] [--quality hq|sq|mq|auto] [--start-delay seconds]
           hiresbuddy-cli system [--addr xx-xx-xx-xx-xx-xx] [--codec ldac|aptxhd] [--quality hq|sq|mq|auto] [--start-delay seconds]
    (--addr defaults to $LDAC_ADDR; --codec to ldac; --quality applies to LDAC only; --start-delay waits that long (0–60 s) after the takeover before the first START, default 0)
    """

var args = Array(CommandLine.arguments.dropFirst())

if args == ["probe"] {
    func rateList(_ mask: UInt8) -> String {
        let rates: [(UInt8, String)] = [(0x20, "44.1"), (0x10, "48"), (0x08, "88.2"), (0x04, "96")]
        return rates.filter { mask & $0.0 != 0 }.map(\.1).joined(separator: "/")
    }
    Task { @MainActor in
        for var h in HeadphoneDiscovery.pairedA2DPDevices() {
            if h.isConnected { h = await HeadphoneDiscovery.probeLDAC(h) }   // one at a time
            let ldac: String
            switch h.ldacSampleRates {
            case nil: ldac = "unknown"
            case 0?: ldac = "no LDAC"
            case let mask?: ldac = "LDAC " + rateList(mask)
            }
            print("\(h.name)  \(h.id)  \(h.isConnected ? "connected" : "disconnected")  \(ldac)")
        }
        exit(0)
    }
    RunLoop.main.run()
}

guard let command = args.first, command == "play" || command == "system" else { die(usage) }
args.removeFirst()
var wavPath: String?
var addr = ProcessInfo.processInfo.environment["LDAC_ADDR"]
var qualityMode = QualityMode.manual(.sq)
var codec = CodecKind.ldac
var startDelay: TimeInterval = 0
while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "--codec":
        guard !args.isEmpty else { die(usage) }
        switch args.removeFirst() {
        case "ldac": codec = .ldac
        case "aptxhd", "aptx-hd": codec = .aptxHD
        default: die(usage)
        }
    case "--start-delay":
        // finite and >= 0 ("inf"/"nan" parse as Double); more than 60 s is cut to 60
        guard !args.isEmpty, let v = TimeInterval(args.removeFirst()), v.isFinite, v >= 0 else { die(usage) }
        startDelay = SessionController.startDelay(v)
    case "--addr":
        guard !args.isEmpty else { die(usage) }
        addr = args.removeFirst()
    case "--quality":
        guard !args.isEmpty else { die(usage) }
        switch args.removeFirst() {
        case "hq": qualityMode = .manual(.hq)
        case "sq": qualityMode = .manual(.sq)
        case "mq": qualityMode = .manual(.mq)
        case "auto": qualityMode = .auto
        default: die(usage)
        }
    default:
        guard command == "play", wavPath == nil, !arg.hasPrefix("-") else { die(usage) }
        wavPath = arg
    }
}
if command == "play" && wavPath == nil { die(usage) }
guard let addr, !addr.isEmpty else { die("no headphones address: pass --addr or set LDAC_ADDR\n" + usage) }
let address = addr.lowercased().replacingOccurrences(of: ":", with: "-")

guard let device = IOBluetoothDevice(addressString: address) else { die("bad address \(address)") }
_ = IOBluetoothDevice.pairedDevices()   // warms up the IOBluetooth/CoreBluetooth bridge

let qualityLabel: String = {
    guard codec == .ldac else { return codec.displayName }
    if case .manual(let q) = qualityMode { return "LDAC \(q)" }
    return "LDAC auto"
}()

let source: PCMSource
let sampleRate: LDACSampleRate
var wav: WAVSource?
var capture: AudioCapture?
var meter: LevelMeter?
/// Set for `system` only: the default output goes to HiRes Buddy and must be put back on every way out.
var switcher: OutputDeviceSwitcher?
if let wavPath {
    let w: WAVSource
    do { w = try WAVSource(url: URL(fileURLWithPath: wavPath)) } catch { die("\(wavPath): \(error)", code: 65) }
    wav = w
    source = w
    sampleRate = w.sampleRate
    if codec.cappedRate(sampleRate) != sampleRate {   // no resampler: the file would play at the wrong speed
        die("\(wavPath): \(codec.displayName) runs at 44.1/48 kHz only, the file is \(sampleRate.rawValue) Hz", code: 65)
    }
    print(String(format: "%@: %d Hz, %.1f s → %@ (%@), %@",
                 wavPath, w.sampleRate.rawValue, w.duration, device.name ?? "?", address, qualityLabel))
} else {
    let c: AudioCapture
    do { c = try AudioCapture() } catch {   // at the device's current rate
        die("\(AudioCapture.deviceName): \(error) (install it with driver/build.sh and driver/install.sh)", code: 69)
    }
    do { try c.limitRates(to: codec.supportedRates) } catch {   // aptX HD: an 88.2/96 kHz device is set to 48 kHz
        die("\(AudioCapture.deviceName): cannot set a \(codec.displayName) rate: \(error)", code: 69)
    }
    sampleRate = LDACSampleRate(rawValue: c.sampleRate) ?? .hz48000
    let s = OutputDeviceSwitcher()
    guard let hiresBuddy = s.deviceID(named: AudioCapture.deviceName) else { die("\(AudioCapture.deviceName) vanished", code: 69) }
    do { try s.switchTo(hiresBuddy) } catch { die("cannot make \(AudioCapture.deviceName) the default output: \(error)", code: 70) }
    let m = LevelMeter(c)
    capture = c
    meter = m
    switcher = s
    source = m
    print(String(format: "system audio → %@: %d Hz → %@ (%@), %@",
                 AudioCapture.deviceName, sampleRate.rawValue, device.name ?? "?", address, qualityLabel))
}

/// Puts the previous default output back (system mode); safe to call more than once. Called as soon as the stream
/// ends (the headphones' output device is gone then, so this usually lands on the fallback output) and again once
/// they have reconnected, so the real previous device wins when it is back.
@MainActor func restoreOutput() {
    guard let s = switcher else { return }
    do {
        switch try s.restore() {
        case .restored(let name): printError("output restored to \(name)")
        case .fallback(let name): printError("previous output absent for now, output on \(name)")
        case .nothingToRestore: break
        }
    } catch { printError("cannot restore the default output: \(error)") }
}

let session = HBAVDTPSession(device: device, helper: HBTransportHelperClient())
session.startDelayAfterTakeover = startDelay
session.logHandler = { printError("session: \($0)") }
let streamer = Streamer(session: session, codec: codec, sampleRate: sampleRate, quality: .sq)
streamer.qualityMode = qualityMode
// system mode: follow the player's rate (VOX & co. switch it per track)
capture?.onRateChange = { hz in
    MainActor.assumeIsolated {
        printError("source rate → \(hz) Hz: reconfiguring")
        if let rate = LDACSampleRate(rawValue: hz) { streamer.reconfigure(sampleRate: rate) }
    }
}
// The driver already scales its input by its own volume control (dB taper, mute included), so the captured PCM is
// at the Mac's volume: no extra gain here, or the volume would be applied twice.
capture?.onVolumeChange { v in printError(String(format: "volume %.2f", v)) }

streamer.onStats = { s in
    let level = meter.map { String(format: "  peak %.0f dBFS", $0.takePeakDBFS()) } ?? ""
    let q = s.codec != .ldac ? s.codecName : s.autoQuality ? "auto:\(s.quality)" : "\(s.quality)"
    print(String(format: "%5.0fs  %@  %d Hz  %4d kbit/s  packets %6d  buffer %.2fs  drops %d  write errors %d  backpressure %d  overflows %d  backlog %d B",
                 s.uptime, q, s.sampleRate, s.bitrateKbps, s.packets, s.bufferSeconds, s.dropEvents,
                 s.writeErrors, s.backpressureTicks, s.inputOverflows, s.backlogBytes) + level)
}

/// Ctrl-C / end of file → stop, then exit once Closed arrives and the restore hook (closeConnection, then
/// openConnection 1.5 s later) has brought the headphones back: an IOBluetooth connect still pending when the
/// process exits is cancelled, which would leave them disconnected.
@MainActor final class Playback {
    private let streamer: Streamer
    private let device: IOBluetoothDevice
    private var stopping = false
    private var ended = false
    /// The session takes the link over (and must give it back) only when the device was connected at start.
    var takeover = false

    init(streamer: Streamer, device: IOBluetoothDevice) {
        self.streamer = streamer
        self.device = device
    }

    func stop(_ reason: String) {
        if stopping { exit(0) }   // a second Ctrl-C: give up waiting
        stopping = true
        printError(reason)
        restoreOutput()
        streamer.stop()
        // stop waits for SUSPEND and CLOSE answers, at most 1 s each
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [self] in
            if !ended { die("no Closed within 5 s, exiting", code: 0) }
        }
    }

    /// Closed always runs the restore hook; Failed only after a takeover — otherwise there is little to wait for.
    func sessionEnded(_ code: Int32, failed: Bool) {
        ended = true
        restoreOutput()
        let seconds = failed && !takeover ? 5 : 80
        printError("waiting for the headphones to reconnect to macOS…")
        waitForReconnect(code, sawDisconnect: false, checksLeft: seconds * 4, seconds: seconds)
    }

    /// The restore hook drops the link first, so "reconnected" means connected after having been seen disconnected.
    private func waitForReconnect(_ code: Int32, sawDisconnect: Bool, checksLeft: Int, seconds: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in
            let connected = device.isConnected()
            if sawDisconnect && connected {
                printError("reconnected")
                restoreAfterReconnect(code)
                return
            }
            if checksLeft == 0 {
                printError("headphones did not reconnect within \(seconds) s")
                restoreOutput()
                exit(code)
            }
            waitForReconnect(code, sawDisconnect: sawDisconnect || !connected, checksLeft: checksLeft - 1, seconds: seconds)
        }
    }

    /// The headphones' CoreAudio output device appears a moment after the link is back: retry the restore for up
    /// to 5 s while only the fallback is available.
    private func restoreAfterReconnect(_ code: Int32, triesLeft: Int = 10) {
        guard let s = switcher, triesLeft > 0 else { exit(code) }
        do {
            switch try s.restore() {
            case .restored(let name):
                printError("output restored to \(name)")
                exit(code)
            case .fallback:
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                    restoreAfterReconnect(code, triesLeft: triesLeft - 1)
                }
            case .nothingToRestore:
                exit(code)
            }
        } catch {
            printError("cannot restore the default output: \(error)")
            exit(code)
        }
    }
}
let playback = Playback(streamer: streamer, device: device)

let stateNames: [HBSessionState: String] = [
    .idle: "idle", .connecting: "connecting", .configured: "configured", .streaming: "streaming",
    .suspended: "suspended", .closed: "closed", .failed: "failed",
]
streamer.onStateChange = { state, err in
    printError("state: \(stateNames[state] ?? "\(state.rawValue)")" + (err.map { " — \($0.localizedDescription)" } ?? ""))
    switch state {
    case .closed: playback.sessionEnded(0, failed: false)
    case .failed: playback.sessionEnded(1, failed: true)
    default: break
    }
}

wav?.onEnd = {
    DispatchQueue.main.async { MainActor.assumeIsolated { playback.stop("end of file") } }
}

// A dead socket must surface as EPIPE, never kill the process.
signal(SIGPIPE, SIG_IGN)
// SIGINT (Ctrl-C), SIGTERM (kill) and SIGHUP (terminal closed) all take the same stop path.
let signalSources = [SIGINT, SIGTERM, SIGHUP].map { sig in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { MainActor.assumeIsolated { playback.stop("signal \(sig), stopping") } }
    source.resume()
    return source
}

DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
    MainActor.assumeIsolated {
        playback.takeover = device.isConnected()
        do { try streamer.start(source: source) } catch {
            restoreOutput()
            die("cannot start: \(error)", code: 70)
        }
    }
}
// Not dispatchMain(): that exits the main thread, and the L2CAP channels' streams are scheduled on the main run loop.
RunLoop.main.run()
