# HiRes Buddy — stage 2: "Hi-Res" for any codec, Auto quality, source sample rate, aptX HD

> **Archived 2026-12-22: built, then partly replaced.** `AutoQualityController` and `LinkBacklogMonitor` no longer exist;
> Auto's rules are in `Sources/HiResBuddyCore/StreamQuality.swift`. The checks on real headphones that have no written
> result are listed in `docs/measurements/README.md`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal (updated 18 October from the "how a pro would do it" suggestions: Sony ABR, HCI measurements, fuzzing, independent verification):** The "Hi-Res" toggle works with any supported codec (LDAC, aptX HD), picks the connected headphones by default, holds LDAC quality automatically according to the link's state, follows the source's sample rate without losing the stream where that is possible, and survives failed negotiation without 80-second pauses.

**Architecture:** The codec becomes an abstraction (`AudioCodec`) over `LDACEncoder` and the new `AptXHDEncoder` (a port of FFmpeg's `aptx.c`); `HBAVDTPSession` takes a codec description for SET_CONFIGURATION instead of the hard-coded LDAC and can do RECONFIGURE/SUSPEND. The link quality signal is `SO_NWRITE` of the transport socket (bytes that haven't gone to bluetoothd) + write errors; `AutoQualityController` switches EQMID. Sample rate: a nominal rate listener on "HiRes Buddy" → stream reconfiguration. UI: "Hi-Res", the codec in the status, a codec choice when there are two.

**Tech Stack:** the same as stage 1 (Swift 6.1/SwiftUI, ObjC BTStream, C libldac) + a new C target `CAptX` (FFmpeg `libavcodec/aptx.c`, `aptx.h`, `aptxenc.c`, LGPL-2.1+; compatible with the project's GPL-3).

**Spec:** `docs/superpowers/specs/2026-10-16-hires-buddy-design.md` (the parts "Stream, quality and Auto", "aptX HD", "The sample rate follows the source", "Panel").

## Global Constraints

- macOS 15+, Apple Silicon; Swift 6 language mode, strict-concurrency minimal is acceptable; `swift test` is green and without new noise.
- Licenses: FFmpeg aptX is LGPL-2.1+, vendored in `third_party/ffmpeg-aptx/` with the LICENSE headers untouched; libldac is Apache 2.0, untouched.
- **Never open L2CAP PSM 0x19 to the headphones outside a session start** (the lesson of stage 1: DISCOVER while the system A2DP is up drops the link). Codec information comes only from the session, cached in UserDefaults `codecCaps.<addr>`.
- The private API stays inside `BTStream`; preflight is mandatory before any takeover.
- Anti-goal: no path (error, quit, crash) leaves the output on "HiRes Buddy" and the headphones without the system A2DP for longer than a reconnect needs.
- UI strings are in Russian. The toggle is called "Hi-Res".
- Commits with `Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>`.

## Review Focus

1. The headphones can do both LDAC and aptX HD, the user picked aptX HD, then switched to LDAC during the stream — the stream restarts without the panel hanging and without losing the headphones. → Task 6 `testCodecSwitchRestartsSessionCleanly`.
2. Auto mode in noisy air: the 990→660 step down happens before an audible dropout, stepping up doesn't "chatter" (no more than once every 60 s), picking a quality by hand turns Auto off. → Task 3 `testAutoStepsDownOnSustainedBacklog`, `testAutoDoesNotOscillate`, `testManualQualityDisablesAuto`.
3. The player changes the rate 44.1→96 during the stream: the stream is reconfigured (a pause ≤ 2 s) rather than ending with an error; a rate above 96 → 96. → Task 4 `testRateChangeReconfiguresStream`, `testRateAbove96IsClampedTo96`.
4. Headphones without LDAC and without aptX HD (AirPods): the toggle is on → a quick error "The headphones don't support Hi-Res codecs" and the output comes back, without an 80-second wait. → Task 2 `testNoHiResCodecFailsFastAndRestores`.
5. The private API is unavailable (a future macOS): the error is shown at once, the panel doesn't wait 80 s. → Task 2 `testPrivateAPIUnavailableShowsErrorImmediately`.

---

## File structure

```
Sources/LDACEncoder/                 (no API changes; LDACQuality/LDACSampleRate stay)
Sources/CAptX/                        C target: include/aptx.h, aptx.c, aptxenc.c (from FFmpeg, vendored through third_party/ffmpeg-aptx/)
Sources/AptXEncoder/AptXHDEncoder.swift
Sources/HiResBuddyCore/
  AudioCodec.swift                    codec protocol + CodecKind + CodecCapabilities (parsing vendor caps in Swift)
  AutoQualityController.swift         Auto mode from SO_NWRITE/errors
  LinkBacklogMonitor.swift            reading SO_NWRITE of the transport fd every 100 ms
  Streamer.swift                      (modify) takes `any AudioCodec`, exposes backlog, can reconfigure(rate:)
  SessionController.swift             (modify) codec selection, auto, default device, fast-fail paths
  AudioCapture.swift                  (modify) rate-change → a callback instead of an error
Sources/BTStream/
  include/BTStream.h                  (modify) HBCodecConfig, HBAVDTPSession codec API, reconfigure
  HBAVDTP.m                           (modify) aptX HD caps parser (vendor 0x000000D7, codec 0x0024), build SET_CONF for an arbitrary codec blob
  HBAVDTPSession.m                    (modify) codec-agnostic negotiation, RECONFIGURE (signal 5), fast-fail without restoring
Sources/HiResBuddy/PanelView.swift    (modify) "Hi-Res", the codec in the status, codec Picker, Auto in quality
Sources/hiresbuddy-cli/main.swift     (modify) --codec ldac|aptxhd, --quality auto
Tests/… by target
```

---

### Task 1: "Hi-Res" in the UI and connected headphones by default

**Files:**
- Modify: `Sources/HiResBuddy/PanelView.swift`, `Sources/HiResBuddyCore/SessionController.swift`
- Test: `Tests/HiResBuddyCoreTests/SessionControllerTests.swift`

**Interfaces:**
- Produces: `SessionController.selected` — after `refreshHeadphones()`, if `selected == nil` or the saved device isn't found, the first one with `isConnected == true` is selected; a manual choice in the Picker is saved (`headphoneAddress`) only when the user made it (`selectHeadphones(_:)` → persist; automatic selection doesn't write to defaults). The panel's status line: "LDAC · streaming" / "AAC (system)" — the codec text comes from `StreamStats.codecName` (add the field `codecName: String`, always "LDAC" for now).

- [ ] **Step 1: Tests** — `testConnectedHeadphonesAreSelectedByDefault` (two paired, the second connected, no saved address → selected == the second; defaults unchanged), `testSavedSelectionWinsOverConnected` (the address of a disconnected one is saved → it is selected), `testManualSelectionIsPersisted`.
- [ ] **Step 2: FAIL → implement → PASS.**
- [ ] **Step 3: UI:** `Toggle("Hi-Res")`; the caption under the toggle when support is unknown is "The codec is detected the first time you turn this on"; the status shows the codec from `stats.codecName`.
- [ ] **Step 4: Commit** `feat(ui): Hi-Res toggle, connected headphones selected by default`.

---

### Task 2: Fast failures without waiting for a reconnect

**Files:**
- Modify: `Sources/BTStream/HBAVDTPSession.m`, `include/BTStream.h`, `Sources/HiResBuddyCore/SessionController.swift`, `Sources/HiResBuddy/PanelView.swift`
- Test: `Tests/BTStreamTests/HBAVDTPSessionTests.m`, `Tests/HiResBuddyCoreTests/SessionControllerTests.swift`

**Interfaces:**
- Produces: `@property(readonly) BOOL tookOver;` on `HBAVDTPSession` (YES after `closeConnection`); `HBErrorNoHiResCodec` (= `HBErrorNoLDAC` renamed, the old name stays as an alias). Controller: waits for a reconnect only if `session.tookOver`; otherwise `phase = .error(text)` immediately and `restoreOutput()`.

- [ ] **Step 1: Tests** — `testPrivateAPIUnavailableShowsErrorImmediately` (preflight NO → `.error` within 1 s, no waiting, restore called), `testNoHiResCodecFailsFastAndRestores` (DISCOVER: only SBC/AAC → `.error("The headphones don't support Hi-Res codecs")` ≤ 1 s after Failed; there was a takeover → we wait for the reconnect, but the panel shows the error, not "Returning…").
- [ ] **Step 2: FAIL → implement → PASS.** Panel: the error text is always visible during the return (status line = the error, with a small "returning the headphones…" line under it).
- [ ] **Step 3: Commit** `fix: fail fast without a reconnect wait when no takeover happened`.

---

### Task 3: Link signal and Auto quality (LDAC)

**Files:**
- Create: `Sources/HiResBuddyCore/LinkBacklogMonitor.swift`, `Sources/HiResBuddyCore/AutoQualityController.swift`
- Modify: `Sources/HiResBuddyCore/Streamer.swift` (exposing backlog), `SessionController.swift`, `PanelView.swift`, `Sources/hiresbuddy-cli/main.swift` (`--quality auto`)
- Test: `Tests/HiResBuddyCoreTests/AutoQualityControllerTests.swift`, `LinkBacklogMonitorTests.swift`

**Interfaces:**
```swift
public struct LinkSample: Sendable { public let backlogBytes: Int; public let writeErrors: Int; public let at: TimeInterval }
public final class LinkBacklogMonitor {           // on the stream queue, every 100 ms: getsockopt(fd, SOL_SOCKET, SO_NWRITE)
    public init(fd: Int32, now: @escaping () -> TimeInterval)
    public func sample(writeErrors: Int) -> LinkSample
}
public enum QualityMode: Equatable, Codable { case manual(LDACQuality), auto }
public final class AutoQualityController {
    public init(now: @escaping () -> TimeInterval, start: LDACQuality = .hq)
    public private(set) var current: LDACQuality
    /// Returns the new quality if a switch is needed. Rules:
    /// - down (hq→sq→mq) if backlogBytes > 16 384 (≈130 ms @990) in ≥ 3 samples over the last 2 s, or writeErrors grew;
    /// - up one step if backlog < 4 096 and there were no errors for 60 s in a row; no more than one step up per 60 s;
    /// - after a step down, at least 20 s without stepping up.
    public func observe(_ s: LinkSample) -> LDACQuality?
}
```
- `Streamer`: `public var backlogBytes: Int` (the last sample), `public var qualityMode: QualityMode` — on `.auto` the streamer itself calls `encoder.setQuality` as the controller decides; `StreamStats.autoQuality: Bool`, `StreamStats.backlogBytes`.
- UI: a "990 | 660 | 330 | Auto" segmented control; on Auto the current bitrate is highlighted; persist `qualityMode` (default `.auto`).

- [ ] **Step 1: Tests** — `testAutoStepsDownOnSustainedBacklog` (3 samples > 16 384 within 2 s → `.sq`), `testAutoStepsDownOnWriteErrors`, `testAutoStepsUpAfterQuietMinute` (60 s quiet → `.hq`), `testAutoDoesNotOscillate` (no step up for 20 s after a step down, even when quiet), `testManualQualityDisablesAuto` (controller: picking 660 → mode manual, observe isn't called). `LinkBacklogMonitorTests`: a socketpair with a small SO_SNDBUF: after writing N bytes without reading, `backlogBytes ≥ N` (check that macOS counts SO_NWRITE for unix sockets; if not, test through a real TCP loopback).
- [ ] **Step 2: FAIL → implement → PASS.**
- [ ] **Step 3: Manual check on the XM4** (with the user): Auto holds 990 in clean air; with Wi-Fi traffic on / next to a microwave it goes to 660 without an audible dropout (subjective) — the result goes in the report.
- [ ] **Step 4: Commit** `feat: auto quality driven by transport backlog`.

---

### Task 4: The sample rate follows the source

**Files:**
- Modify: `Sources/HiResBuddyCore/AudioCapture.swift` (`onRateChange: ((Int) -> Void)?` instead of forcing the rate back), `Streamer.swift` (`reconfigure(sampleRate:)`), `Sources/BTStream/HBAVDTPSession.m` + header (`reconfigureWithSampleRateBit:` — AVDTP RECONFIGURE (signal 0x05) after SUSPEND; if the sink replies with reject → fallback: CLOSE + a full re-OPEN without a takeover), `SessionController.swift`, `driver/build.sh` (comment: all four rates are needed)
- Test: `Tests/BTStreamTests/HBAVDTPSessionTests.m`, `Tests/HiResBuddyCoreTests/StreamerTests.swift`

**Interfaces:**
- `HBAVDTPSession`: `- (void)reconfigureWithSampleRateBit:(uint8_t)sfBit;` state Streaming → Suspended → (RECONFIGURE accept → START) → Streaming; `negotiatedSampleRateBit` is updated. Reject on RECONFIGURE → CLOSE, OPEN again with a new SET_CONFIGURATION, the transport through the helper again (without closeConnection/takeover).
- `Streamer.reconfigure(sampleRate: LDACSampleRate)`: pause sending, a new encoder, reset the pre-roll, `session.reconfigureWithSampleRateBit`, continue on Streaming. Rates >96 kHz: `AudioCapture` forces 96 000 (the only case where we change the device's rate ourselves).

- [ ] **Step 1: Tests** — session: `testReconfigureAcceptedKeepsTransport` (SUSPEND accept → RECONFIGURE accept → START accept → Streaming, the same transportFD), `testReconfigureRejectedFallsBackToReopen` (reject 0x05 → CLOSE → DISCOVER… → a new transport). Streamer: `testRateChangeReconfiguresStream` (the source changes the rate 48k→96k → stats.sampleRate == 96000, seq continues, pause < 2 s), `testRateAbove96IsClampedTo96`.
- [ ] **Step 2: FAIL → implement → PASS.**
- [ ] **Step 3: Manual check on the XM4:** VOX with automatic sample rate: a 44.1 track → a 96 track → a 44.1 track; a short pause is heard, the stream doesn't fail; the panel shows the current rate.
- [ ] **Step 4: Commit** `feat: follow the source sample rate (AVDTP RECONFIGURE with reopen fallback)`.

---

### Task 5: aptX HD — encoder and negotiation

**Files:**
- Create: `third_party/ffmpeg-aptx/{aptx.c,aptx.h,aptxenc.c,LICENSE.LGPL}` (from FFmpeg master, unchanged except the `#include` paths; remove the dependencies on `avcodec.h` — move the needed types into a minimal shim `aptx_shim.h`), `Sources/CAptX/` (symlinks + shim), `Sources/AptXEncoder/AptXHDEncoder.swift`, `Sources/HiResBuddyCore/AudioCodec.swift`
- Modify: `Sources/BTStream/HBAVDTP.m`, `include/BTStream.h`, `HBAVDTPSession.m`, `Package.swift`
- Test: `Tests/AptXEncoderTests/AptXHDEncoderTests.swift`, `Tests/BTStreamTests/HBAVDTPTests.m`, `HBAVDTPSessionTests.m`

**Interfaces:**
```swift
public enum CodecKind: String, Codable, CaseIterable { case ldac, aptxHD }
public struct CodecCapabilities: Codable, Equatable { public var ldacRates: UInt8; public var aptxHDRates: UInt8; public var aptxHDChannels: UInt8 }  // 0 = none
public protocol AudioCodec: AnyObject {
    var kind: CodecKind { get }
    var samplesPerFrame: Int { get }          // aptX HD: 4 samples/channel per codeword; packet = N words
    var nominalBitrateKbps: Int { get }       // aptX HD @48k = 576
    func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> EncodedPacket?   // EncodedPacket{frames:Int, bytes:[UInt8], hasMediaHeader:Bool}
    func flush() throws -> EncodedPacket?
}
extension LDACEncoder: AudioCodec   // hasMediaHeader = true (1 frames byte)
public final class AptXHDEncoder: AudioCodec {
    public init(sampleRate: LDACSampleRate) throws     // 44.1/48 (aptX HD in A2DP: 44.1 and 48; we don't announce 88.2/96)
    // packing: 24-bit stereo → aptX HD: 4 L/R frames per 6-byte codeword; packet = ~ (MTU-12)/6 words; hasMediaHeader = false
}
```
- ObjC: `HBCodecConfig` (`codecType` 0xff, `vendorID` UInt32 LE, `codecID` UInt16 LE, `caps` NSData) — `HBAVDTP` gets `+ (NSData *)setConfigurationPayloadForSEID:intSEID:codec:(HBCodecConfig *)`; `HBAVDTPEndpoint` gets `supportsAptXHD`, `aptxHDSampleRates` (bits: 0x20=44.1, 0x10=48), `aptxHDChannelModes`; `HBAVDTPSession startWithCodec:(HBCodecConfig *) sampleRateBit:` (the old `startWithSampleRateBit:` = an LDAC wrapper); `discoveredCapabilities` → a `CodecCapabilities`-compatible dictionary.
- aptX HD vendor: `vendorID 0x000000D7` (Qualcomm), `codecID 0x0024`; caps are 2 bytes: `[sampleRates(4 bits) | channelMode(4 bits)]` + 4 reserved → SET_CONF `07 0a 00 ff d7 00 00 00 24 00 <sf|cm> 00 00 00 00`. Check against bluez `a2dp-codecs.h` (aptx_hd) — record it in a comment.
- RTP for aptX HD: a 12-byte header, no media payload header, payload type 0x60, timestamp in samples.

- [ ] **Step 1: Encoder tests** — `testAptXHDEncodesKnownVector` (compare the first 24 bytes of an encoded sine with a reference made by the FFmpeg CLI `ffmpeg -f f32le -ar 48000 -ac 2 -i sine.raw -c:a aptx_hd -f data out.aptxhd` — generate the reference once with `brew` ffmpeg if available, otherwise record the vector from the port itself and mark it as a snapshot), `testAptXHDBitrateIs576kbps`.
- [ ] **Step 2: Parser/session tests** — `testParseAptXHDCapabilities` (bytes from bluez: `07 0a 00 ff d7 00 00 00 24 00 30 00 00 00 00 00` → supportsAptXHD, rates 0x30), `testSetConfigurationForAptXHD`, `testSessionNegotiatesAptXHDWhenRequested`.
- [ ] **Step 3: FAIL → implement → PASS.**
- [ ] **Step 4: Commit** `feat: aptX HD encoder (FFmpeg port) and codec-agnostic AVDTP negotiation`.

---

### Task 6: Codec in the streamer, controller and panel + a check on FreeBuds Pro 4

**Files:**
- Modify: `Sources/HiResBuddyCore/Streamer.swift` (takes `any AudioCodec`; RTP without a media header when `hasMediaHeader == false`), `SessionController.swift` (`@Published var codec: CodecKind` persist `codec.<addr>`; default choice: LDAC if present, otherwise aptX HD; `codecCaps.<addr>` from the session), `PanelView.swift` (the codec Picker is visible if the headphones have ≥ 2 codecs; quality 990/660/330/Auto only for LDAC; status "aptX HD · 48 kHz · 576 kbps"), `Sources/hiresbuddy-cli/main.swift` (`--codec`)
- Test: `Tests/HiResBuddyCoreTests/StreamerTests.swift`, `SessionControllerTests.swift`

- [ ] **Step 1: Tests** — `testStreamerSendsAptXHDPacketsWithoutMediaHeader` (fake codec hasMediaHeader false → byte 12 = the first payload byte), `testCodecSwitchRestartsSessionCleanly` (streaming LDAC → `codec = .aptxHD` → stop → a new session with aptX HD → streaming; restore wasn't called in between, the headphones didn't go back to the system), `testDefaultCodecPrefersLDAC`, `testCodecPickerHiddenForSingleCodec` (the `availableCodecs` logic).
- [ ] **Step 2: FAIL → implement → PASS.**
- [ ] **Step 3: Hardware check (with the user):** HUAWEI FreeBuds Pro 4 (paired): turn Hi-Res on — the session logs the list of codecs from GET_CAPABILITIES; if aptX HD is announced, the stream runs, the status is "aptX HD · 48 kHz · 576 kbps", the sound is clean; if not, the panel says honestly which codecs there are (LDAC?), and that fact goes into the README. XM4: LDAC as before, the codec Picker is hidden.
- [ ] **Step 4: README** (codecs, Auto, sample rate) and **Commit** `feat: codec selection (LDAC / aptX HD) in app and CLI`.

---

### Task 7: Smoothing the glitch from bluetoothd's retry (spike)

**Files:**
- Modify: `Sources/BTStream/HBAVDTPSession.m` (the `startDelayAfterTakeover` option, default 0), `Sources/hiresbuddy-cli/main.swift` (`--start-delay`)

- [ ] **Step 1:** Measure three variants on the XM4 (CLI `system`): START at once; START 12 s after the takeover (after bluetoothd's attempt fails); START at once + our own `AVDTP_DISCOVER` reply… (no — only the first two). Criterion: whether the glitch at 10–20 s is audible (the user) + bluetoothd's `AVDTP_Connect` log.
- [ ] **Step 2:** If the delay removes the glitch, turn it on in the app with a "Preparing… 12 s" indication; if not, record it in the README and close.
- [ ] **Step 3: Commit** `spike: delay START past bluetoothd's A2DP retry` (or `docs:` if rejected).

### Task 8: Watching the system output during the stream

**Files:**
- Modify: `Sources/HiResBuddyCore/OutputDeviceSwitcher.swift` (listener `kAudioHardwarePropertyDefaultOutputDevice` + `kAudioHardwarePropertyDevices`), `SessionController.swift`, `PanelView.swift`
- Test: `Tests/HiResBuddyCoreTests/SessionControllerTests.swift`

**Interfaces:**
- `OutputDeviceSwitcher.onDefaultOutputChanged: ((AudioDeviceID) -> Void)?` and `onDeviceListChanged: (() -> Void)?` (through the `AudioDeviceDirectory` seam for tests).
- `SessionController`: during `.streaming`, if default output ≠ "HiRes Buddy": if the change came ≤ 2 s after the device list changed (the system's "preferred device" when a device appears/disappears), put "HiRes Buddy" back automatically and log it; otherwise treat it as a manual change: `@Published outputDiverted: String?` = the new device's name, the panel shows "Output switched to <name>" with a "Switch Back to Hi-Res" button (calls `switchTo(HiRes Buddy)`). Observed on the XM4 on 18 October at 09:17: coreaudiod itself moved the default to BuiltInSpeaker during the stream, the app didn't notice, the music went to the speakers.

- [ ] **Step 1: Tests** — `testSystemOutputChangeDuringStreamIsReapplied` (the list changed → 0.5 s later default became speakers → the controller put HiRes Buddy back), `testManualOutputChangeDuringStreamIsSurfaced` (default changed without a list change → `outputDiverted == "MacBook Pro Speakers"`, it isn't put back automatically; `reapplyOutput()` puts it back).
- [ ] **Step 2: FAIL → implement → PASS.**
- [ ] **Step 3: Commit** `feat: watch the default output while streaming`.

### Task 9: LDAC auto bitrate through Sony ABR (libldac/abr)

**Files:**
- Modify: `Sources/CLDAC` (symlink `third_party/libldac/abr/src/ldacBT_abr.c`, include path `abr/inc`), `Sources/LDACEncoder/LDACEncoder.swift` (class `LDACABR`), `Sources/HiResBuddyCore/Streamer.swift`
- Test: `Tests/LDACEncoderTests/LDACABRTests.swift`, `Tests/HiResBuddyCoreTests/StreamerTests.swift`

**Interfaces:**
- `public final class LDACABR { init(encoder: LDACEncoder, intervalMs: Int = 100) throws; func process(txQueueDepth: Int, enabled: Bool) -> LDACQuality? /* ldac_ABR_Proc; returns the new EQMID if ABR changed it */; func setThresholds(critical: Int, dangerous: Int, safe: Int) }` — a wrapper over `ldac_ABR_get_handle/Init/Proc/set_thresholds/free_handle`.
- `Streamer` in `.auto` mode with LDAC calls `abr.process(txQueueDepth:)` every 100 ms on the stream queue; `txQueueDepth` = the number of packets in our send queue + an estimate of the untransmitted ones from backpressure (EAGAIN) — the same value Android gives from its A2DP TX queue. The home-made `AutoQualityController` stays as the fallback (`qualityMode = .auto` when there is no ABR) and as the source of `LinkSample`.
- Motivation: this is Sony's official adaptive algorithm, the same one as in Android (`a2dp_vendor_ldac_encoder.cc`), with proven thresholds; our controller is a guess.

- [ ] **Step 1: Tests** — `testABRStepsDownWhenQueueDeep` (depth 10 for the interval → EQMID went up), `testABRRecoversWhenQueueEmpty`, Streamer: `testAutoUsesABRForLDAC` (injecting depth through a fake sampler).
- [ ] **Step 2: FAIL → implement → PASS.** **Step 3: Commit** `feat: Sony LDAC ABR drives Auto quality`.

### Task 10: Measurements instead of impressions — HCI dump and metrics

**Files:**
- Create: `scripts/hci-capture.sh` (turns on debug logging for `com.apple.bluetooth` through `log config`, writes `log stream --predicate 'subsystem == "com.apple.bluetooth"'` to a file; if PacketLogger from Additional Tools for Xcode is installed, uses its `.pklg`), `scripts/hci-report.py` (parses the log/pklg → retransmissions, packet types, sniff transitions, the moments of bluetoothd's `AVDTP_Connect`/`DISCOVER`, ACL drops; with pklg, through `tshark -r … -Y 'avdtp||btl2cap'`), `docs/measurements/README.md`
- Modify: README (the section "How to capture a dump for a bug report")

- [ ] **Step 1:** Scripts + a report on the logs already recorded (this session's `/tmp/bt*.log` as fixtures in `Tests/Fixtures/hci/`), parser test `testHciReportFindsAvdtpRetry`.
- [ ] **Step 2 (with the user):** a run on the XM4 at 990 with interference and at 660: the report `docs/measurements/2026-10-xx-xm4.md` — where exactly the loss happens (retransmissions vs our queue), and whether the "glitch at 10–20 s" coincides with bluetoothd's `AVDTP_Connect`.
- [ ] **Step 3: Commit** `tooling: HCI capture and report`.

### Task 11: Fuzzing and sanitizers for code that takes other people's bytes

**Files:**
- Create: `Tests/Fuzz/` — libFuzzer targets (`swift build -Xswiftc -sanitize=fuzzer` for the Swift parser `CodecCapabilities`/`HBAVDTP` through a C shim, and `clang -fsanitize=fuzzer,address` for `aptx_hd_encode_block` and `HBAVDTP parseCapabilities`), `scripts/fuzz.sh` (runs 60 s per target), `scripts/test-sanitized.sh` (`swift test -Xswiftc -sanitize=thread` and `address`)
- [ ] **Step 1:** targets + a 60-second run of each; crashes found → regression tests with a minimized input.
- [ ] **Step 2:** a TSan run of the whole package; races → fixes.
- [ ] **Step 3: Commit** `test: fuzz targets and sanitizer runs`.

### Task 12: Independent check of the result

- [ ] Compare the active codec/sample rate with what **Sony Sound Connect** (XM4) and **Huawei AI Life** (FreeBuds) show during our stream — write it down in `docs/measurements/`.
- [ ] Extract the SET_CONFIGURATION bytes from the HCI dump (Task 10) and compare them with the Android reference (`a2dp_vendor_ldac.cc` / `a2dp_vendor_aptx_hd.cc`).
- [ ] A spectrogram of a recording from the headphones at 96 kHz LDAC (`sox … spectrogram`), if there is a measuring microphone; otherwise mark it as not done.

---

## Self-check

- Spec: Auto (T3), following the sample rate (T4), aptX HD (T5–T6), multiple devices/codec in the panel (T1, T6), fast failures and the anti-goal (T2), the glitch (T7). AVRCP volume and Control Center go to stage 3.
- Names: `CodecKind`, `CodecCapabilities`, `AudioCodec`, `EncodedPacket` (T5) are used in T6; `HBCodecConfig`, `startWithCodec:sampleRateBit:` (T5) — in T6; `tookOver` (T2) — in T2/T6; `QualityMode`, `AutoQualityController.observe` (T3) — in T3/T6; `reconfigureWithSampleRateBit:` (T4).
- Review Focus 1–5 → T6, T3, T4, T2, T2. T8 was added from an observation on hardware on 18 October (the default output went to the speakers during the stream).
