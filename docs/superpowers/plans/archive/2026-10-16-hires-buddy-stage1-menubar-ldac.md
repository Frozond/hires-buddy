# HiRes Buddy — stage 1: menubar LDAC toggle for system sound

> **Archived 2026-12-22: finished.** Everything here is in the code. Kept for history.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A menu bar app with a "Hi-Res (LDAC)" toggle: when it is on, the sound of any Mac app goes to the headphones over LDAC, with a 990/660/330 switch on the fly and the stream status in the panel.

**Architecture:** The "HiRes Buddy" virtual audio device (a BlackHole fork, HAL plug-in) receives the system sound; the app reads PCM from its input side through a CoreAudio IOProc, encodes it with libldac and writes RTP to the headphones' L2CAP socket. AVDTP negotiation and channels are ported from the prototype `player/ldacplay.m` (private CBClassicPeer API; the transport channel through a helper process + SCM_RIGHTS). UI: SwiftUI `MenuBarExtra`. Build: SwiftPM + a bundle build script, without an Xcode project (except the driver, which xcodebuild builds from the BlackHole submodule).

**Tech Stack:** Swift 6.1 / SwiftUI (macOS 15 SDK), Objective-C (IOBluetooth, CoreBluetooth private API), C (libldac from `third_party/libldac`), CoreAudio HAL, BlackHole (git submodule), SwiftPM, `xcodebuild` for the driver only.

**Spec:** `docs/superpowers/specs/2026-10-16-hires-buddy-design.md`

## Global Constraints

- macOS 15+, Apple Silicon; Swift 6 language mode with `-strict-concurrency=minimal` is acceptable.
- License GPL-3.0; libldac stays untouched in `third_party/libldac` (Apache 2.0).
- Any bundle that touches Bluetooth must have `NSBluetoothAlwaysUsageDescription` in Info.plist.
- No sound processing except multiplying by the volume and downsampling >96 kHz. Stage 1 fixes the device's and the stream's sample rate: **48 kHz** (following the source is stage 2).
- Stage 1 is LDAC only, one device only: the address comes from the settings (`UserDefaults` key `headphoneAddress`, format `xx-xx-xx-xx-xx-xx`), initially from the first paired device with an A2DP service that announced LDAC.
- Switching the toggle off and quitting the app must bring back the system A2DP and the previous output device (an anti-goal of the spec).
- Small commits, with `Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>` at the end.

## Review Focus

1. The headphones disconnected mid-stream (went to the phone, ran out of battery): the app must stop the stream, put the previous output back, show "disconnected", and neither hang nor keep a timer spinning. → Task 5 test `testSinkDisconnectStopsStreamAndReports`.
2. The toggle is switched off or the app is closed during a stream: the system A2DP must come back (the headphones don't stay HFP-only), the output is switched back. → Task 8 manual check step + Task 5 `testStopSendsSuspendCloseAndReconnects`.
3. Switching quality mid-stream: no click and no break; the bitrate in the panel changes within 1 s. → Task 4 `testSetQualityMidStreamKeepsFrameContinuity`.
4. Socket overflow (the air is congested): `write()` blocks; the stream must not build up delay forever — we trim the buffer to 250 ms and count a drop. → Task 4 `testPacerDropsWhenBehind`.
5. No paired LDAC headphones / no address set: the toggle is disabled with a hint, no crashes on a `nil` peer. → Task 7 `testNoDeviceDisablesToggle`.

---

## File structure

```
Package.swift
Sources/
  CLDAC/                      C target: module.modulemap + include/ldacBT.h → third_party/libldac
  LDACEncoder/                Swift: encoder wrapper
    LDACEncoder.swift
  BTStream/                   ObjC: Bluetooth layer (ported from player/ldacplay.m)
    include/BTStream.h        public header (all the classes below)
    HBL2CAPChannel.m          channel through CBClassicPeer, socket, read/write
    HBAVDTP.m                 AVDTP signal parser/builder (pure functions over bytes)
    HBAVDTPSession.m          state machine: discover→config→open→start / suspend / close
    HBTransportHelperClient.m launching the helper and receiving the fd (SCM_RIGHTS)
    HBPrivateAPI.h            declarations of the private CBClassicPeer/IOBluetoothDevice selectors
  hiresbuddy-transport/       executable (ObjC): helper, opens PSM 0x19 and hands over the fd
    main.m
  HiResBuddyCore/             Swift: orchestration
    RTPPacketizer.swift       RTP header + LDAC payload header
    StreamPacer.swift         sending pace, 250 ms buffer, drop accounting
    Streamer.swift            PCM in → encode → pace → socket; quality on the fly; statistics
    AudioCapture.swift        CoreAudio IOProc from the "HiRes Buddy" device, device volume
    OutputDeviceSwitcher.swift  default output device: remember/switch/restore
    HeadphoneDiscovery.swift  finding paired devices with LDAC (SDP + GET_CAP)
    SessionController.swift   toggle: takeover → stream → stop/restore; state for the UI
  hiresbuddy-cli/             executable (Swift): `play <wav>`, `system`, `probe`
    main.swift
  HiResBuddy/                 executable (Swift/SwiftUI): menubar app
    HiResBuddyApp.swift
    PanelView.swift
    Resources/Info.plist
Tests/
  LDACEncoderTests/ BTStreamTests/ HiResBuddyCoreTests/
driver/
  BlackHole/                  git submodule (ExistentialAudio/BlackHole)
  build.sh                    xcodebuild with kDriver_Name="HiRes Buddy", bundle id, 2 ch, 44100,48000,88200,96000
  install.sh                  sudo cp → /Library/Audio/Plug-Ins/HAL; restart coreaudiod
scripts/
  bundle.sh                   builds HiResBuddy.app from swift build (app + helper + Info.plist), ad-hoc codesign
```

The `player/` prototype stays as is (a historical artifact); new code doesn't import it.

---

### Task 1: Package and LDAC encoder wrapper

**Files:**
- Create: `Package.swift`, `Sources/CLDAC/module.modulemap`, `Sources/CLDAC/include/ldacBT.h` (a symlink to or copy of `third_party/libldac/inc/ldacBT.h`), `Sources/CLDAC/*.c` → symlinks to `third_party/libldac/src/ldaclib.c`, `ldacBT.c`
- Create: `Sources/LDACEncoder/LDACEncoder.swift`
- Test: `Tests/LDACEncoderTests/LDACEncoderTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum LDACQuality: Int, CaseIterable { case hq = 0, sq = 1, mq = 2 }   // = LDACBT_EQMID_*
  public enum LDACSampleRate: Int { case hz44100 = 44100, hz48000 = 48000, hz88200 = 88200, hz96000 = 96000
      public var avdtpBit: UInt8 }   // 0x20, 0x10, 0x08, 0x04
  public struct LDACPacket { public let frames: Int; public let bytes: [UInt8] }  // bytes = payload after RTP, WITHOUT the 1-byte header
  public final class LDACEncoder {
      public init(sampleRate: LDACSampleRate, quality: LDACQuality, mtu: Int = 679) throws
      public var quality: LDACQuality { get set }            // ldacBT_set_eqmid on the fly
      public var samplesPerFrame: Int { get }                // 128 @44.1/48, 256 @88.2/96
      /// interleaved stereo Float32, exactly 128 frames (256 samples); nil = no packet accumulated yet
      public func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> LDACPacket?
      public func flush() throws -> LDACPacket?
      public static func nominalBitrate(quality: LDACQuality, sampleRate: LDACSampleRate) -> Int // kbit/s: 990/660/330 for 48/96, 909/606/303 for 44.1/88.2
  }
  ```
- Note: libldac accepts `LDACBT_SMPL_FMT_F32` — we hand PCM over as float without conversion.

- [ ] **Step 1: Create `Package.swift`** with the targets from the file structure (for now only `CLDAC`, `LDACEncoder`, `LDACEncoderTests`; the rest are added in their own tasks). `CLDAC`: do NOT set `cSettings: [.define("_32BIT_FIXED_POINT", to: nil)]` (Apple Silicon needs the float path). Platform `.macOS(.v15)`.
- [ ] **Step 2: Write the failing tests**

```swift
func testEncoderProducesPacketsAtNominalBitrate() throws {
    let enc = try LDACEncoder(sampleRate: .hz48000, quality: .hq)
    var sine = [Float](repeating: 0, count: 256); for i in 0..<128 { let v = sinf(Float(i) * 0.1); sine[2*i] = v; sine[2*i+1] = v }
    var total = 0, frames = 0
    for _ in 0..<2000 { if let p = try sine.withUnsafeBufferPointer({ try enc.encode($0) }) { total += p.bytes.count; frames += p.frames } }
    XCTAssertEqual(enc.samplesPerFrame, 128)
    let seconds = Double(frames * 128) / 48000
    let kbps = Double(total * 8) / seconds / 1000
    XCTAssert((900...1000).contains(kbps), "\(kbps)")
}
func testQualityChangeMidStreamChangesBitrate() throws  // 500 blocks of hq, switch to .mq, 500 blocks — the second segment < 400 kbit/s
func testNominalBitrateTable()  // hq/48k == 990, hq/44.1k == 909, sq/96k == 660, mq/44.1k == 303
func testRejectsWrongBlockSize()  // 100 frames → throws
```

- [ ] **Step 3: Run `swift test --filter LDACEncoderTests`** — a compile error is expected (no module).
- [ ] **Step 4: Implement `LDACEncoder.swift`** to the interface; `encode` calls `ldacBT_encode(handle, pcm, &used, out, &wrote, &fn)` and returns a packet when `wrote > 0`.
- [ ] **Step 5: `swift test --filter LDACEncoderTests`** — PASS.
- [ ] **Step 6: Commit** `feat: SwiftPM package with LDAC encoder wrapper`.

---

### Task 2: BTStream — AVDTP parser and L2CAP channel

**Files:**
- Create: `Sources/BTStream/include/BTStream.h`, `Sources/BTStream/HBPrivateAPI.h`, `Sources/BTStream/HBAVDTP.m`, `Sources/BTStream/HBL2CAPChannel.m`
- Test: `Tests/BTStreamTests/HBAVDTPTests.m` (XCTest in ObjC)

**Interfaces:**
- Consumes: nothing.
- Produces (in `BTStream.h`):
  ```objc
  typedef NS_ENUM(uint8_t, HBAVDTPSignal) { HBAVDTPDiscover = 1, HBAVDTPGetCapabilities = 2, HBAVDTPSetConfiguration = 3, HBAVDTPOpen = 6, HBAVDTPStart = 7, HBAVDTPClose = 8, HBAVDTPSuspend = 9, HBAVDTPAbort = 10 };
  @interface HBAVDTPEndpoint : NSObject
  @property uint8_t seid; @property BOOL inUse; @property BOOL isSink;
  @property BOOL supportsLDAC; @property uint8_t ldacSampleRates; @property uint8_t ldacChannelModes;  // from GET_CAP
  @end
  @interface HBAVDTP : NSObject
  + (NSData *)command:(HBAVDTPSignal)sig label:(uint8_t)label payload:(NSData *)payload;         // [label<<4|0x00, sig, payload]
  + (NSData *)acceptResponseForCommand:(NSData *)cmd;                                              // [hdr&0xf0|0x02, sig]
  + (BOOL)parseHeader:(NSData *)msg label:(uint8_t *)label messageType:(uint8_t *)type signal:(HBAVDTPSignal *)sig;
  + (NSArray<HBAVDTPEndpoint *> *)parseDiscover:(NSData *)rsp;
  + (void)parseCapabilities:(NSData *)rsp into:(HBAVDTPEndpoint *)ep;  // looks for category 7, vendor 0x012D codec 0x00AA
  + (NSData *)setConfigurationPayloadForSEID:(uint8_t)acp intSEID:(uint8_t)intSeid ldacSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit;
  @end
  @protocol HBL2CAPChannelDelegate <NSObject>
  - (void)channel:(HBL2CAPChannel *)c didReceive:(NSData *)data;
  - (void)channelDidClose:(HBL2CAPChannel *)c;
  @end
  @interface HBL2CAPChannel : NSObject
  /// Opens the PSM on an already connected device through CBClassicPeer (see HBPrivateAPI.h). completion on the main queue.
  + (void)openPSM:(uint16_t)psm onDevice:(IOBluetoothDevice *)dev completion:(void (^)(HBL2CAPChannel * _Nullable ch, NSInteger code))completion;
  /// Wraps a ready-made socket (fd from the helper).
  - (instancetype)initWithSocketFD:(int)fd name:(NSString *)name;
  @property(weak) id<HBL2CAPChannelDelegate> delegate;
  @property(readonly) int socketFD;
  @property(readonly) uint16_t outgoingMTU;
  - (BOOL)write:(NSData *)data;   // one write() = one SDU; NO on a short write/error
  - (void)close;
  @end
  ```
- `HBPrivateAPI.h`: `@interface IOBluetoothDevice (HBPriv) - (id)classicPeer; @end` and `@interface HBClassicPeerShim : NSObject - (void)setConnectL2CAPCallback:(void (^)(CBL2CAPChannel *, long))cb; - (id)openL2CAPChannel:(unsigned long)psm; @end`.

- [ ] **Step 1: Parser tests on real bytes from the prototype**

```objc
- (void)testParseDiscoverFromXM4 {   // 12 01 04 08 08 08 0c 08 10 08 14 08 18 08
    NSArray *eps = [HBAVDTP parseDiscover:HEX(@"12 01 04 08 08 08 0c 08 10 08 14 08 18 08")];
    XCTAssertEqual(eps.count, 6); XCTAssertEqual(((HBAVDTPEndpoint *)eps[2]).seid, 3); XCTAssertTrue(((HBAVDTPEndpoint *)eps[2]).isSink);
}
- (void)testParseLDACCapabilities {   // 42 02 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00
    HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new]; [HBAVDTP parseCapabilities:HEX(@"42 02 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00") into:ep];
    XCTAssertTrue(ep.supportsLDAC); XCTAssertEqual(ep.ldacSampleRates, 0x3c); XCTAssertEqual(ep.ldacChannelModes, 0x07);
}
- (void)testParseAACCapabilitiesIsNotLDAC   // 32 02 01 00 07 08 00 02 c0 01 8c 84 e2 00 04 02 02 00 → supportsLDAC == NO
- (void)testSetConfigurationPayloadMatchesPrototype {  // acp 3, int 1, 96k (0x04), stereo (0x01)
    XCTAssertEqualObjects([HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 ldacSampleRateBit:0x04 channelModeBit:0x01],
                          HEX(@"0c 04 01 00 07 0a 00 ff 2d 01 00 00 aa 00 04 01"));
}
- (void)testCommandAndAcceptFraming   // command:Discover label:1 → "10 01"; accept for "00 0d" (delay report cmd, label 0) → "02 0d"
- (void)testParseHeaderRejectIs0x03   // "73 01 31" → type 3, sig 1
```

- [ ] **Step 2: `swift test --filter HBAVDTPTests`** — FAIL (no module).
- [ ] **Step 3: Implement `HBAVDTP.m` and `HBL2CAPChannel.m`.** The channel: port `Chan` from `player/ldacplay.m` (NSStream on `inputStream`/`outputStream` for reading; writing is `write(socketFD)`); opening: port `openSignalingOn:` (peer callback → completion). `initWithSocketFD:` builds the `NSInputStream` through `CFStreamCreatePairWithSocket`.
- [ ] **Step 4: `swift test --filter HBAVDTPTests`** — PASS.
- [ ] **Step 5: Commit** `feat(BTStream): AVDTP codec and CoreBluetooth-direct L2CAP channel`.

---

### Task 3: Transport channel helper and its client

**Files:**
- Create: `Sources/hiresbuddy-transport/main.m`, `Sources/hiresbuddy-transport/Info.plist` (NSBluetoothAlwaysUsageDescription), `Sources/BTStream/HBTransportHelperClient.m`
- Test: `Tests/BTStreamTests/HBTransportHelperClientTests.m`

**Interfaces:**
- Consumes: `HBL2CAPChannel openPSM:onDevice:completion:` (Task 2).
- Produces:
  ```objc
  @interface HBTransportHelperClient : NSObject
  - (instancetype)initWithHelperURL:(NSURL *)helper;     // default: Bundle.main.executableURL.deletingLastPathComponent + "hiresbuddy-transport"
  /// Launches the helper (stdin pipe, unix socket /tmp/hiresbuddy-<pid>.sock), sends "OPEN <addr> <psm>\n", waits for the fd. completion on main.
  - (void)openTransportForAddress:(NSString *)addr psm:(uint16_t)psm completion:(void (^)(int fd, NSInteger code))completion;
  - (void)terminate;   // kills the helper → the channel closes
  @end
  ```
- Helper protocol: a stdin line `OPEN <addr> <psm>`; the helper opens the channel through `HBL2CAPChannel`, connects to the unix socket from argv[1], sends 1 byte (1=ok,0=fail) + SCM_RIGHTS with the fd; it lives until stdin closes (it holds the `CBL2CAPChannel`).

- [ ] **Step 1: Test passing the fd without Bluetooth** — `HBTransportHelperClient` with `helperURL` pointing at the test script `Tests/BTStreamTests/fake-helper.sh`, which on `OPEN` connects to the socket and sends an fd of `/dev/null` (implement fake-helper as a small ObjC/Swift executable target `fake-transport` in Tests, since the shell can't do SCM_RIGHTS):

```objc
- (void)testReceivesFileDescriptorFromHelper {
    XCTestExpectation *e = [self expectationWithDescription:@"fd"];
    [client openTransportForAddress:@"00-00-00-00-00-00" psm:0x19 completion:^(int fd, NSInteger code) {
        XCTAssertGreaterThan(fd, 0); XCTAssertEqual(code, 0);
        struct stat st; XCTAssertEqual(fstat(fd, &st), 0); [e fulfill]; }];
    [self waitForExpectationsWithTimeout:5 handler:nil];
}
- (void)testHelperFailureReportsCode   // fake-helper with env FAKE_FAIL=24 → fd == -1, code == 24
```

- [ ] **Step 2: Run** — FAIL.
- [ ] **Step 3: Implement the helper and the client** (port `spawnHelper`/`requestTransport`/`runTransportHelper` from the prototype; the address and PSM come from the command, not from a constant).
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** `feat(BTStream): transport helper process with SCM_RIGHTS handover`.

---

### Task 4: AVDTP session, packetization and pacing

**Files:**
- Create: `Sources/BTStream/HBAVDTPSession.m`, `Sources/HiResBuddyCore/RTPPacketizer.swift`, `Sources/HiResBuddyCore/StreamPacer.swift`
- Test: `Tests/BTStreamTests/HBAVDTPSessionTests.m`, `Tests/HiResBuddyCoreTests/RTPPacketizerTests.swift`, `Tests/HiResBuddyCoreTests/StreamPacerTests.swift`

**Interfaces:**
- Consumes: Task 2 (`HBAVDTP`, `HBL2CAPChannel`), Task 3 (`HBTransportHelperClient`), Task 1 (`LDACPacket`).
- Produces:
  ```objc
  typedef NS_ENUM(NSInteger, HBSessionState) { HBSessionIdle, HBSessionConnecting, HBSessionConfigured, HBSessionStreaming, HBSessionSuspended, HBSessionClosed, HBSessionFailed };
  @protocol HBAVDTPSessionDelegate <NSObject>
  - (void)session:(HBAVDTPSession *)s didChangeState:(HBSessionState)state error:(NSError * _Nullable)err;
  @end
  @interface HBAVDTPSession : NSObject
  - (instancetype)initWithDevice:(IOBluetoothDevice *)dev helper:(HBTransportHelperClient *)helper;
  @property(weak) id<HBAVDTPSessionDelegate> delegate;
  @property(readonly) HBSessionState state;
  @property(readonly) int transportFD;               // valid in Streaming/Suspended
  @property(readonly) uint16_t transportMTU;
  @property(readonly) uint8_t negotiatedSampleRateBit;
  /// The full path to Streaming: takeover if needed (closeConnection → openPSM with 8×2 s retries), discover, LDAC config, open, transport, start.
  - (void)startWithSampleRateBit:(uint8_t)sfBit;
  - (void)suspend; - (void)resume;
  /// SUSPEND+CLOSE, close the channels, terminate the helper, then [dev closeConnection] + [dev openConnection:] so that macOS brings A2DP back.
  - (void)stopAndRestoreSystemAudio;
  @end
  ```
  ```swift
  public struct RTPPacketizer {
      public init(ssrc: UInt32 = 1, payloadType: UInt8 = 0x60)
      public mutating func packet(for p: LDACPacket, timestamp: UInt32) -> [UInt8]   // 12-byte RTP + [frames&0x0f] + bytes; seq++
      public private(set) var sequence: UInt16
  }
  public final class StreamPacer {
      public init(sampleRate: Int, samplesPerFrame: Int, leadSeconds: Double = 0.25, now: @escaping () -> Double)
      public func start()
      /// Returns true when it is time to send a packet. If behind by > 2×lead, resets the accounting and increments dropEvents.
      public func shouldSend(framesAlreadySent: Int) -> Bool
      public private(set) var dropEvents: Int
  }
  ```
- Session rules (from the prototype): a stray reject (`type 3`) in Streaming — ignore; a command from the sink (type 0, e.g. Delay Report 0x0d) — reply with accept; the signaling channel closing in Streaming → `Failed` with the error `HBErrorSinkDisconnected`.

- [ ] **Step 1: Session tests through a fake channel** — add a test initializer to `HBAVDTPSession`, `initWithSignalingChannel:(HBL2CAPChannel *)sig transportProvider:(void(^)(void(^)(int fd)))provider`, where a fake `HBL2CAPChannel` subclass records what was sent and lets the test "reply":

```objc
- (void)testHappyPathReachesStreaming {   // discover rsp → getcap×3 (SBC, AAC, LDAC from the prototype) → setconf accept → open accept → provider gives the fd → start accept
    [session startWithSampleRateBit:0x10]; [fake reply:HEX(@"12 01 04 08 08 08 0c 08 10 08 14 08 18 08")]; ...
    XCTAssertEqual(session.state, HBSessionStreaming); XCTAssertEqual(fake.sent.lastObject.bytes[1], HBAVDTPStart);
}
- (void)testStrayRejectWhileStreamingIsIgnored      // after Streaming: reply "73 01 31" → state stays Streaming
- (void)testSinkCommandIsAccepted                     // reply "00 0d ..." → sent.lastObject == "02 0d"
- (void)testSinkDisconnectStopsStreamAndReports      // fake closes the signaling channel → Failed, error.code == HBErrorSinkDisconnected
- (void)testStopSendsSuspendCloseAndReconnects       // stopAndRestoreSystemAudio → sent contains Suspend, Close; the restore hook is called (an injectable block, close/openConnection by default)
- (void)testNoLDACEndpointFails                       // getcap has only SBC/AAC → Failed, HBErrorNoLDAC
```

- [ ] **Step 2: Packetizer and pacer tests**

```swift
func testRTPHeaderMatchesPrototype() {   // seq 0, ts 0, ssrc 1, pt 0x60 → 80 60 00 00 00 00 00 00 00 00 00 01, then the frames byte
    var p = RTPPacketizer(); let out = p.packet(for: LDACPacket(frames: 2, bytes: [0xAA]), timestamp: 0)
    XCTAssertEqual(Array(out.prefix(12)), [0x80,0x60,0,0, 0,0,0,0, 0,0,0,1]); XCTAssertEqual(out[12], 2); XCTAssertEqual(out[13], 0xAA); XCTAssertEqual(p.sequence, 1)
}
func testPacerKeepsLead()            // now=0: sends while sent*spf/sr < 0.25; then false
func testPacerDropsWhenBehind()      // now jumps by +1.0 s with 0 sent → dropEvents == 1, then shouldSend true
func testSetQualityMidStreamKeepsFrameContinuity()  // in HiResBuddyCoreTests: Streamer level (Task 5) — move it there, only a placeholder reference here
```

- [ ] **Step 3: Run both suites** — FAIL.
- [ ] **Step 4: Implement** `HBAVDTPSession.m` (port `handleSig`/`start`/`channelOpened`/retries from the prototype into an explicit state machine), `RTPPacketizer.swift`, `StreamPacer.swift`.
- [ ] **Step 5: Run** — PASS.
- [ ] **Step 6: Commit** `feat: AVDTP session state machine, RTP packetizer, stream pacer`.

---

### Task 5: Streamer + CLI `play` (end-to-end check on the XM4)

**Files:**
- Create: `Sources/HiResBuddyCore/Streamer.swift`, `Sources/hiresbuddy-cli/main.swift`, `Sources/hiresbuddy-cli/Info.plist`
- Test: `Tests/HiResBuddyCoreTests/StreamerTests.swift`

**Interfaces:**
- Consumes: Task 1 `LDACEncoder`, Task 4 `HBAVDTPSession`, `RTPPacketizer`, `StreamPacer`.
- Produces:
  ```swift
  public struct StreamStats: Sendable { public var packets: Int; public var dropEvents: Int; public var bitrateKbps: Int; public var sampleRate: Int; public var quality: LDACQuality; public var uptime: TimeInterval; public var bufferSeconds: Double }
  public protocol PCMSource: AnyObject { func start(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void); func stop() }   // interleaved stereo float, any block sizes
  @MainActor public final class Streamer {
      public init(session: HBAVDTPSession, sampleRate: LDACSampleRate, quality: LDACQuality)
      public var quality: LDACQuality { get set }       // on the fly
      public var gain: Float { get set }                // 0…1, applied to the PCM before the encoder
      public private(set) var stats: StreamStats
      public var onStats: ((StreamStats) -> Void)?       // once every 1 s
      public func start(source: PCMSource) throws        // session.startWithSampleRateBit → on Streaming, starts the source
      public func stop()                                 // source.stop, session.stopAndRestoreSystemAudio
  }
  ```
  Inside: blocks from the source are cut into 128 frames through an accumulating buffer; `write(session.transportFD)` in a separate `DispatchQueue(label: "stream", qos: .userInteractive)`; a 4 ms timer as in the prototype.
- CLI: `hiresbuddy-cli play <wav> [--addr xx-..] [--quality hq|sq|mq]` (a WAV source that implements `PCMSource` by reading the file at its real pace), `hiresbuddy-cli probe` (Task 6).

- [ ] **Step 1: Streamer tests with a fake session (no BT)** — `HBAVDTPSession` is replaced by a subclass whose `transportFD` = one end of a `socketpair`, and whose `startWithSampleRateBit:` moves to Streaming at once:

```swift
func testStreamsPacketsToTransportFD()                // 1 s of sine → at the other end of the socketpair we read ≥ 150 packets with the header 80 60
func testSetQualityMidStreamKeepsFrameContinuity()     // switch hq→mq at 0.5 s: seq is monotonic with no gaps, bitrate in stats fell
func testGainIsAppliedBeforeEncode()                  // gain 0 → the encoder gets silence (checked through an injectable spy encoder)
func testStatsReportBitrateWithinTolerance()          // hq/48k: 900…1000 kbit/s after 2 s
```

- [ ] **Step 2: Run** — FAIL.
- [ ] **Step 3: Implement `Streamer.swift` and the CLI `play`.**
- [ ] **Step 4: Run the tests** — PASS.
- [ ] **Step 5: Manual check on the XM4:** `swift build && .build/debug/hiresbuddy-cli play player/../media/track.wav --addr <XM4> --quality sq` (the binary must have an Info.plist with NSBluetoothAlwaysUsageDescription — through `-Xlinker -sectcreate` in the target's `linkerSettings`). Expected: sound in the headphones, statistics in the console once a second, Ctrl-C → the headphones return to the system's AAC (check that `system_profiler SPBluetoothDataType | grep -A8 WH-1000 | grep Services` contains A2DP).
- [ ] **Step 6: Commit** `feat: Streamer and hiresbuddy-cli play — end-to-end LDAC playback`.

---

### Task 6: Finding headphones with LDAC and switching the output device

**Files:**
- Create: `Sources/HiResBuddyCore/HeadphoneDiscovery.swift`, `Sources/HiResBuddyCore/OutputDeviceSwitcher.swift`
- Modify: `Sources/hiresbuddy-cli/main.swift` (the `probe` command)
- Test: `Tests/HiResBuddyCoreTests/OutputDeviceSwitcherTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct Headphones: Identifiable, Hashable { public let id: String /* addr xx-xx-.. */; public let name: String; public let isConnected: Bool; public let ldacSampleRates: UInt8? /* nil = not queried yet */ }
  public enum HeadphoneDiscovery {
      public static func pairedA2DPDevices() -> [Headphones]     // IOBluetoothDevice.pairedDevices with SDP service 0x110B
      public static func probeLDAC(_ h: Headphones) async -> Headphones   // opens the signaling channel, DISCOVER+GET_CAP, closes it; only if isConnected
  }
  public final class OutputDeviceSwitcher {
      public init()
      public func deviceID(named name: String) -> AudioDeviceID?
      public func current() -> AudioDeviceID
      public func switchTo(_ id: AudioDeviceID) throws       // remembers previous on the first call
      public func restore() throws                           // puts previous back if it still exists; otherwise a no-op
  }
  ```

- [ ] **Step 1: Switcher test** (real CoreAudio, no driver): `testSwitchToCurrentAndRestoreIsNoop` — `switchTo(current())`, `restore()` doesn't throw, `current()` hasn't changed. `testUnknownNameReturnsNil`.
- [ ] **Step 2: Run** — FAIL. **Step 3: Implement** (`kAudioHardwarePropertyDefaultOutputDevice`, `kAudioObjectPropertyName`). **Step 4: PASS.**
- [ ] **Step 5: `hiresbuddy-cli probe`** prints the paired A2DP devices and, for connected ones, LDAC support and sample rates. Manual check on the XM4: the line `WH-1000XM4 94-db-… connected LDAC 44.1/48/88.2/96`.
- [ ] **Step 6: Commit** `feat: LDAC headphone discovery and default output switcher`.

---

### Task 7: "HiRes Buddy" driver and PCM capture

**Files:**
- Create: `driver/build.sh`, `driver/install.sh`, `driver/uninstall.sh`, git submodule `driver/BlackHole`
- Create: `Sources/HiResBuddyCore/AudioCapture.swift`
- Modify: `Sources/hiresbuddy-cli/main.swift` (the `system` command)
- Test: `Tests/HiResBuddyCoreTests/AudioCaptureTests.swift` (skipped if the device isn't there)

**Interfaces:**
- Produces:
  ```swift
  public final class AudioCapture: PCMSource {
      public static let deviceName = "HiRes Buddy"
      public init(deviceName: String = AudioCapture.deviceName, sampleRate: Int) throws   // throws HBError.deviceNotInstalled
      public func start(_ sink: @escaping (UnsafeBufferPointer<Float>) -> Void)   // AudioDeviceCreateIOProcID on the input side; blocks as the HAL gives them
      public func stop()
      public var deviceVolume: Float { get }    // kAudioDevicePropertyVolumeScalar output scope; 1.0 if there is no such property
      public func onVolumeChange(_ f: @escaping (Float) -> Void)   // listener on the property
  }
  ```
- `driver/build.sh`: `xcodebuild -project driver/BlackHole/BlackHole.xcodeproj -configuration Release PRODUCT_BUNDLE_IDENTIFIER=dev.hiresbuddy.driver GCC_PREPROCESSOR_DEFINITIONS='$GCC_PREPROCESSOR_DEFINITIONS kDriver_Name=\"HiResBuddy\" kPlugIn_BundleID=\"dev.hiresbuddy.driver\" kDevice_Name=\"HiRes Buddy\" kNumber_Of_Channels=2 kSampleRates=44100,48000,88200,96000 kDevice2_IsHidden=true'` → `build/HiResBuddy.driver`. If the current BlackHole doesn't support volume (no `kEnableVolumeControl` or equivalent), leave `deviceVolume` at 1.0 and record that in the README as a known limitation (stage 2).
- `driver/install.sh`: `sudo cp -R build/HiResBuddy.driver /Library/Audio/Plug-Ins/HAL/ && sudo killall -9 coreaudiod`.

- [ ] **Step 1: Add the submodule** `git submodule add https://github.com/ExistentialAudio/BlackHole driver/BlackHole`, write `build.sh`, build, `install.sh`. Check: `system_profiler SPAudioDataType | grep -A3 "HiRes Buddy"` shows a device with input and output.
- [ ] **Step 2: Capture test** — `testCaptureDeliversSilenceWhenNothingPlays`: if the device is there, ≥ 1 block arrives within 0.5 s and all samples == 0; otherwise `XCTSkip`.
- [ ] **Step 3: FAIL → implement `AudioCapture.swift` → PASS.**
- [ ] **Step 4: `hiresbuddy-cli system --addr <XM4> --quality sq`**: the switcher sets the default output to "HiRes Buddy", the streamer takes PCM from `AudioCapture`, on Ctrl-C — `restore()` + `stopAndRestoreSystemAudio`. Manual check: VOX plays FLAC → it is heard in the headphones over LDAC; the Mac's volume keys change the volume (if the driver exposes volume); Ctrl-C → the sound returns to the previous output, the headphones are in AAC again.
- [ ] **Step 5: Commit** `feat: HiRes Buddy virtual device (BlackHole fork) and system audio capture`.

---

### Task 8: SessionController and the menubar app

**Files:**
- Create: `Sources/HiResBuddyCore/SessionController.swift`, `Sources/HiResBuddy/HiResBuddyApp.swift`, `Sources/HiResBuddy/PanelView.swift`, `Sources/HiResBuddy/Resources/Info.plist` (LSUIElement=true, NSBluetoothAlwaysUsageDescription), `scripts/bundle.sh`
- Test: `Tests/HiResBuddyCoreTests/SessionControllerTests.swift`

**Interfaces:**
- Consumes: Task 5 `Streamer`, Task 6 `HeadphoneDiscovery`/`OutputDeviceSwitcher`, Task 7 `AudioCapture`.
- Produces:
  ```swift
  @MainActor public final class SessionController: ObservableObject {
      public enum Phase: Equatable { case off, connecting, streaming, stopping, error(String) }
      @Published public private(set) var phase: Phase
      @Published public var headphones: [Headphones]; @Published public var selected: Headphones?   // persist: UserDefaults "headphoneAddress"
      @Published public var quality: LDACQuality            // persist: "defaultQuality"; when streaming → streamer.quality
      @Published public private(set) var stats: StreamStats?
      public var canEnable: Bool { selected?.isConnected == true && driverInstalled }
      public var driverInstalled: Bool
      public init(makeSession: @escaping (IOBluetoothDevice) -> HBAVDTPSession = …, makeCapture: … , switcher: OutputDeviceSwitcher = .init())
      public func setEnabled(_ on: Bool)      // on: switcher.switchTo(HiRes Buddy) → streamer.start(capture); off/exit: streamer.stop(), switcher.restore()
      public func refreshHeadphones() async
  }
  ```
- Panel (`PanelView`): a header with the name and status; `Toggle("Hi-Res (LDAC)")` bound to `setEnabled`, disabled if `!canEnable` with the hint "Connect headphones with LDAC" / "Install the driver" and an "Install Driver…" button (runs `driver/install.sh` through `osascript … with administrator privileges`); a 990/660/330 `Picker` (segmented), bitrate labels from `LDACEncoder.nominalBitrate`; statistics: "LDAC · 48 kHz · 660 kbps", packets, drops, uptime, buffer; a device `Picker`; a "Quit" button (calls `setEnabled(false)` before `NSApp.terminate`). `MenuBarExtra("HiRes Buddy", systemImage: "headphones")` with the `.window` style.
- `scripts/bundle.sh`: `swift build -c release`; assembles `build/HiResBuddy.app/Contents/{MacOS/HiResBuddy, MacOS/hiresbuddy-transport, Info.plist}`; `codesign --force --sign - --deep`.

- [ ] **Step 1: Controller tests with fakes** (session/capture are injected):

```swift
func testNoDeviceDisablesToggle()                    // headphones == [] → canEnable false; setEnabled(true) doesn't change phase
func testEnableSwitchesOutputAndStartsStream()       // phase: connecting → streaming; switcher.switchTo called with the id of "HiRes Buddy"
func testDisableRestoresOutputAndSystemAudio()       // phase off; switcher.restore called; session.stop called
func testSessionFailureGoesToErrorAndRestores()      // the fake session sends Failed(SinkDisconnected) → phase == .error, restore called
func testQualityChangePropagatesWhileStreaming()
```

- [ ] **Step 2: FAIL → implement the controller → PASS.**
- [ ] **Step 3: Implement the app and `bundle.sh`.** Launch: `scripts/bundle.sh && open build/HiResBuddy.app`.
- [ ] **Step 4: Manual check on the XM4** (this is the stage's acceptance): the icon in the menu bar; pick the XM4; toggle → the headphones reconnect, VOX plays in LDAC; switch 990/660/330 during a track — no break, the bitrate in the panel updated; switch the toggle off → VOX keeps playing to the previous output, the headphones are in AAC (`Services` contains A2DP); quitting the app during a stream → the same.
- [ ] **Step 5: Update the README** (building the driver and the bundle, the "stage 1" status), **Commit** `feat: HiRes Buddy menu bar app — LDAC toggle, quality, stream stats`, push.

---

## Self-check

- Spec, stage 1: toggle (Task 8), virtual device (Task 7), any player → LDAC (Task 7/8), quality on the fly (Task 1/5/8), stream status (Task 5/8), device choice (Task 6/8), return of the system A2DP (Task 4/8), Mac volume (Task 7, with the caveat about BlackHole's support). Auto mode, following the sample rate, aptX HD, AVRCP and Control Center are outside this plan by the scope decision.
- Names: `HBAVDTPSession.stopAndRestoreSystemAudio` (Task 4) is used in Task 5/8; `AudioCapture: PCMSource` (Task 7) — the protocol is defined in Task 5; `LDACPacket.frames/bytes` (Task 1) — in Task 4 `RTPPacketizer`.
- Review Focus 1–5 are pinned by tests in Task 4, 4, 5, 4, 8.
