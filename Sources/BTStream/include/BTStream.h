// BTStream — AVDTP signaling codec and L2CAP channels opened straight through CoreBluetooth's classic peer.
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint8_t, HBAVDTPSignal) {
    HBAVDTPDiscover = 1,
    HBAVDTPGetCapabilities = 2,
    HBAVDTPSetConfiguration = 3,
    HBAVDTPReconfigure = 5,
    HBAVDTPOpen = 6,
    HBAVDTPStart = 7,
    HBAVDTPClose = 8,
    HBAVDTPSuspend = 9,
    HBAVDTPAbort = 10,
    HBAVDTPGetAllCapabilities = 12,     // AVDTP 1.3: like GET_CAPABILITIES, plus transport categories (Delay Reporting)
    HBAVDTPDelayReport = 13,
};

@interface HBAVDTPEndpoint : NSObject
@property uint8_t seid;
@property BOOL inUse;
@property BOOL isSink;
// filled by +[HBAVDTP parseCapabilities:into:]
@property BOOL supportsLDAC;
@property uint8_t ldacSampleRates;
@property uint8_t ldacChannelModes;
/// aptX HD (vendor 0x000000D7, codec 0x0024): rate bits 0x20 44.1 / 0x10 48 kHz, channel modes 0x02 stereo / 0x01 mono.
@property BOOL supportsAptXHD;
@property uint8_t aptxHDSampleRates;
@property uint8_t aptxHDChannelModes;
/// The endpoint lists the Delay Reporting service capability (category 8, AVDTP 1.3): it sends DELAY_REPORT only
/// when SET_CONFIGURATION includes it. The XM4's LDAC endpoint does not list it.
@property BOOL supportsDelayReporting;
/// The media codec capability as found (for logs): A2DP codec type (0 SBC, 2 AAC, 0xff vendor), and for vendor
/// codecs the vendor and codec IDs. codecType is 0xfe when the endpoint listed no media codec.
@property uint8_t codecType;
@property uint32_t vendorID;
@property uint16_t vendorCodecID;
/// "SBC", "AAC", "LDAC", "aptX HD", "vendor 0x…/0x…", "none".
@property(readonly, copy) NSString *codecName;
@end

/// One A2DP vendor codec (media codec category, codec type 0xff) as SET_CONFIGURATION/RECONFIGURE carry it:
/// vendor ID (LE32), codec ID (LE16), then the codec-specific bytes (`caps`).
/// LDAC (Sony 0x0000012D / 0x00AA): caps [sampleRate, channelMode] — rates 0x20 44.1, 0x10 48, 0x08 88.2,
/// 0x04 96 kHz; stereo 0x01.
/// aptX HD (Qualcomm 0x000000D7 / 0x0024): caps [sampleRate<<4 | channelMode, 4 reserved zero bytes] — rates
/// 0x20 44.1, 0x10 48 kHz (high nibble), stereo 0x02 (low nibble). Checked against bluez a2dp-codecs.h
/// (APTX_HD_VENDOR_ID/APTX_HD_CODEC_ID, a2dp_aptx_t: channel_mode:4 low, frequency:4 high, 44.1 = 0x2, 48 = 0x1),
/// PipeWire's a2dp_aptx_hd_t (a2dp_aptx_t + uint32 rfa) and Android's A2DP_APTX_HD_CODEC_LEN 13 (LOSC 0x0d).
@interface HBCodecConfig : NSObject <NSCopying>
/// Stereo, no sample rate chosen yet (sampleRateBit 0): the session fills in the rate.
@property(class, readonly) HBCodecConfig *ldac;
@property(class, readonly) HBCodecConfig *aptxHD;
+ (instancetype)ldacWithSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit;
+ (instancetype)aptxHDWithSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit;
- (instancetype)initWithVendorID:(uint32_t)vendorID codecID:(uint16_t)codecID caps:(NSData *)caps NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// Always 0xff (vendor-specific).
@property(readonly) uint8_t codecType;
@property(readonly) uint32_t vendorID;
@property(readonly) uint16_t codecID;
@property(readonly, copy) NSData *caps;
@property(readonly) BOOL isLDAC;
@property(readonly) BOOL isAptXHD;
/// Decoded from `caps` for LDAC / aptX HD; 0 for other codecs.
@property(readonly) uint8_t sampleRateBit;
@property(readonly) uint8_t channelModeBit;
/// "LDAC", "aptX HD", or "vendor 0x…/0x…".
@property(readonly, copy) NSString *name;
/// Sample-rate bits the codec can run at here: LDAC 0x3c (44.1–96 kHz), aptX HD 0x30 (44.1/48 kHz); 0 otherwise.
@property(readonly) uint8_t supportedSampleRateBits;
/// The same codec and channel mode at another sample-rate bit (unchanged copy for an unknown codec).
- (HBCodecConfig *)configWithSampleRateBit:(uint8_t)sfBit;
/// Whether `ep` offers this codec at this config's sample-rate bit and channel mode. NO for an unknown codec.
- (BOOL)fitsEndpoint:(HBAVDTPEndpoint *)ep;
/// The media codec capability value: [audio 0x00, 0xff, vendor LE32, codec LE16, caps…].
@property(readonly, copy) NSData *mediaCodecValue;
@end

/// Byte-level AVDTP single-packet framing; no Bluetooth dependency.
@interface HBAVDTP : NSObject
/// [label<<4 | command, signal, payload...]
+ (NSData *)command:(HBAVDTPSignal)sig label:(uint8_t)label payload:(nullable NSData *)payload;
/// [hdr&0xf0 | accept, signal] for a command received from the sink.
+ (NSData *)acceptResponseForCommand:(NSData *)cmd;
/// messageType: 0 command, 2 accept, 3 reject. NO if the message is shorter than two bytes.
+ (BOOL)parseHeader:(NSData *)msg label:(nullable uint8_t *)label messageType:(nullable uint8_t *)type signal:(nullable HBAVDTPSignal *)sig;
/// All endpoints listed in a DISCOVER response (in use or not, any role).
+ (NSArray<HBAVDTPEndpoint *> *)parseDiscover:(NSData *)rsp;
/// Reads a GET_CAPABILITIES or GET_ALL_CAPABILITIES answer: the media codec capability (category 7): codec type,
/// vendor/codec IDs, and the LDAC (vendor 0x0000012D, codec 0x00AA) or aptX HD (vendor 0x000000D7, codec 0x0024)
/// rates and channel modes; and Delay Reporting (category 8), which AVDTP 1.3 sinks list only in GET_ALL_CAPABILITIES.
+ (void)parseCapabilities:(NSData *)rsp into:(HBAVDTPEndpoint *)ep;
/// SET_CONFIGURATION payload: [acp<<2, int<<2], media transport, media codec with `codec`'s value — e.g. aptX HD
/// 48 kHz stereo: `04 04 01 00 07 0d 00 ff d7 00 00 00 24 00 12 00 00 00 00`.
+ (NSData *)setConfigurationPayloadForSEID:(uint8_t)acp intSEID:(uint8_t)intSeid codec:(HBCodecConfig *)codec;
/// The same, plus the Delay Reporting capability (`08 00`) when `delayReporting` (the endpoint offered it).
+ (NSData *)setConfigurationPayloadForSEID:(uint8_t)acp intSEID:(uint8_t)intSeid codec:(HBCodecConfig *)codec
                            delayReporting:(BOOL)delayReporting;
/// RECONFIGURE payload: [acp<<2] + the media codec capability only (no media transport, no delay reporting, no INT SEID).
+ (NSData *)reconfigurePayloadForSEID:(uint8_t)acp codec:(HBCodecConfig *)codec;
/// LDAC forms of the two above.
+ (NSData *)setConfigurationPayloadForSEID:(uint8_t)acp intSEID:(uint8_t)intSeid ldacSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit;
+ (NSData *)reconfigurePayloadForSEID:(uint8_t)acp ldacSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit;
@end

@class HBL2CAPChannel;

@protocol HBL2CAPChannelDelegate <NSObject>
/// `data` is whatever one socket read returned (up to 2048 bytes) — not guaranteed to be exactly one AVDTP message.
- (void)channel:(HBL2CAPChannel *)c didReceive:(NSData *)data;
- (void)channelDidClose:(HBL2CAPChannel *)c;
@end

/// One L2CAP channel backed by a SOCK_STREAM socket; delegate callbacks arrive on the main run loop.
@interface HBL2CAPChannel : NSObject
/// Opens a PSM on an already-connected device through CBClassicPeer (see HBPrivateAPI.h). Completion on the main queue.
/// Only one open may be pending per device at a time: the peer has a single connect callback, and a second
/// call overwrites the first one's completion. The channel keeps the peer alive until `close`.
/// Waits up to 2 s for this process's Bluetooth session to be powered on; code -4 when it never is.
+ (void)openPSM:(uint16_t)psm onDevice:(IOBluetoothDevice *)dev completion:(void (^)(HBL2CAPChannel * _Nullable ch, NSInteger code))completion;
/// Whether the private pieces `openPSM:` relies on exist on this macOS: -[IOBluetoothDevice classicPeer], the peer's
/// setConnectL2CAPCallback: and openL2CAPChannel: (checked on `dev`'s peer when it has one, else on CBClassicPeer),
/// and CBL2CAPChannel's _socketFD/_outgoingMTU ivars. Runtime introspection only: no Bluetooth traffic.
+ (BOOL)privateAPIAvailableForDevice:(nullable IOBluetoothDevice *)dev;
/// Wraps a ready socket (fd handed over by the helper process). `close` closes the fd. nil if streams cannot be created.
- (nullable instancetype)initWithSocketFD:(int)fd name:(NSString *)name;
- (instancetype)init NS_UNAVAILABLE;
@property(weak, nullable) id<HBL2CAPChannelDelegate> delegate;
/// -1 after `close`.
@property(readonly) int socketFD;
/// 0 when unknown (bare fd).
@property(readonly) uint16_t outgoingMTU;
@property(readonly, copy) NSString *name;
/// One write() = one SDU as long as bluetoothd has taken the last one (see TransportWriter); NO on a short write or
/// error (logged with errno). Never raises SIGPIPE.
- (BOOL)write:(NSData *)data;
- (void)close;
@end

/// Opens the AVDTP transport channel in a separate helper process (bluetoothd allows one channel per PSM per
/// client session) and receives its socket over a unix socket with SCM_RIGHTS.
/// Wire format on the unix socket, one 7-byte message: [status: 1 = ok, 0 = fail][int32 code, host order]
/// [uint16 MTU, host order: the channel's outgoingMTU, 0 when unknown or on failure], plus the fd as SCM_RIGHTS when
/// ok. A 5-byte message (an older helper, no MTU) reads as MTU 0. Helper stdin: "OPEN <addr> <psm>\n"; it lives
/// until stdin reaches EOF.
@interface HBTransportHelperClient : NSObject
/// Default helper: `hiresbuddy-transport` next to the main bundle's executable.
- (instancetype)init;
- (instancetype)initWithHelperURL:(NSURL *)helper NS_DESIGNATED_INITIALIZER;
/// Completion on the main queue: fd >= 0 and code 0 on success; fd -1 and the helper's code on failure
/// (-1 when the helper died, timed out after 15 s, was terminated, or could not be started).
- (void)openTransportForAddress:(NSString *)addr psm:(uint16_t)psm completion:(void (^)(int fd, NSInteger code))completion;
/// The same, with the channel's outgoing MTU as the helper read it (0 when unknown or on failure).
- (void)openTransportForAddress:(NSString *)addr psm:(uint16_t)psm
                  mtuCompletion:(void (^)(int fd, uint16_t mtu, NSInteger code))completion;
/// The unix socket the helper connects to: in NSTemporaryDirectory() (per-user, 0700), mode 0600. nil when none.
@property(readonly, copy, nullable) NSString *socketPath;
/// Kills the helper (closing its channel) and removes the socket path. Safe to call repeatedly.
- (void)terminate;
@end

extern NSErrorDomain const HBErrorDomain;
/// Named HBSessionError (not HBError) so it does not clash with a Swift-side HBError in HiResBuddyCore.
typedef NS_ERROR_ENUM(HBErrorDomain, HBSessionError) {
    HBErrorSinkRejected = 1,        // sink answered a setup command with a reject
    HBErrorNoHiResCodec = 2,        // no free sink endpoint offers the requested codec (LDAC / aptX HD) at the requested rate in stereo
    HBErrorNoLDAC = HBErrorNoHiResCodec, // stage-1 name, kept as an alias
    HBErrorSinkDisconnected = 3,    // signaling channel closed or unwritable, or the sink sent CLOSE/ABORT
    HBErrorChannelOpenFailed = 4,   // signaling channel could not be opened (after retries)
    HBErrorTransportFailed = 5,     // helper could not hand over the transport channel
    HBErrorTimeout = 6,             // sink did not answer a command within transactionTimeout
    HBErrorPrivateAPIUnavailable = 7, // the private CoreBluetooth/IOBluetooth pieces are missing on this macOS
};

typedef NS_ENUM(NSInteger, HBSessionState) {
    HBSessionIdle,
    HBSessionConnecting,            // takeover, signaling channel, DISCOVER/GET_CAPABILITIES
    HBSessionConfigured,            // SET_CONFIGURATION accepted; OPEN, transport, START in progress
    HBSessionStreaming,
    HBSessionSuspended,
    HBSessionClosed,
    HBSessionFailed,
};

@class HBAVDTPSession;

@protocol HBAVDTPSessionDelegate <NSObject>
/// Main queue. `err` is set only for HBSessionFailed. For Failed/Closed the restore hook (if due) has already run.
- (void)session:(HBAVDTPSession *)s didChangeState:(HBSessionState)state error:(nullable NSError *)err;
@end

/// AVDTP source session for one LDAC or aptX HD stream (a state machine over the prototype's player/ldacplay.m flow).
/// Not thread-safe: call it and receive callbacks on the main queue.
@interface HBAVDTPSession : NSObject
- (instancetype)initWithDevice:(IOBluetoothDevice *)dev helper:(HBTransportHelperClient *)helper;
/// For tests: the signaling channel is already open (no takeover, no device), and `provider` stands in for the
/// helper — it is called after OPEN is accepted and must call its argument (on the main queue) with an fd, or -1.
- (instancetype)initWithSignalingChannel:(nullable HBL2CAPChannel *)sig transportProvider:(void (^)(void (^)(int fd)))provider;
/// The same, with a provider that also hands over the transport's outgoing MTU (0 = unknown).
- (instancetype)initWithSignalingChannel:(nullable HBL2CAPChannel *)sig
                    mtuTransportProvider:(void (^)(void (^)(int fd, uint16_t mtu)))provider;
/// For tests: no device (treated as connected); `opener` stands in for opening the signaling PSM and may call its
/// argument (on the main queue) with a channel, or nil and an error code — or never, to simulate a lost callback.
- (instancetype)initWithSignalingOpener:(void (^)(void (^)(HBL2CAPChannel * _Nullable ch, NSInteger code)))opener
                      transportProvider:(void (^)(void (^)(int fd)))provider;
- (instancetype)init NS_UNAVAILABLE;
@property(weak, nullable) id<HBAVDTPSessionDelegate> delegate;
@property(readonly) HBSessionState state;
/// Valid in Streaming/Suspended, -1 otherwise (also -1 while a reconfigure's reopen fallback waits for its new
/// transport; the fd differs after that fallback — re-read it on Streaming). Owned by the session: on Failed/Closed it stays open until the
/// delegate callback returns and is closed right after — stop writing to it inside that callback.
@property(readonly) int transportFD;
/// The transport channel's outgoing MTU as the helper read it with the fd (bytes per media packet, RTP header
/// included); 0 when unknown (an old helper, a test provider) and while there is no transport.
@property(readonly) uint16_t transportMTU;
/// Bumped each time a transport is handed over (setup, a reconfigure's reopen): a new socket even when the fd
/// number is reused.
@property(readonly) NSUInteger transportGeneration;
/// The sample-rate bit accepted by the sink; 0 before SET_CONFIGURATION is accepted.
@property(readonly) uint8_t negotiatedSampleRateBit;
/// The codec configuration accepted by the sink (SET_CONFIGURATION, then each RECONFIGURE); nil before.
@property(readonly, nullable) HBCodecConfig *negotiatedCodec;
/// The LDAC sample-rate masks (0x20 44.1, 0x10 48, 0x08 88.2, 0x04 96 kHz) of the sink endpoints that answered
/// GET_CAPABILITIES with LDAC this negotiation, OR-ed; 0 when none had LDAC (or before any answered). Lets the
/// app learn a device's LDAC support from a real session instead of probing it.
@property(readonly) uint8_t discoveredLDACRates;
/// Same for aptX HD: sample-rate masks (0x20 44.1, 0x10 48 kHz) and channel modes (0x02 stereo, 0x01 mono), OR-ed.
@property(readonly) uint8_t discoveredAptXHDRates;
@property(readonly) uint8_t discoveredAptXHDChannelModes;
/// The three above as a CodecCapabilities-shaped dictionary: @{ldacRates, aptxHDRates, aptxHDChannels} (NSNumbers).
@property(readonly, copy) NSDictionary<NSString *, NSNumber *> *discoveredCapabilities;
/// Free (not in-use) sink endpoints the last DISCOVER returned; 0 before DISCOVER. With HBErrorNoHiResCodec: 0 means
/// every endpoint was in use (says nothing about LDAC); > 0 with discoveredLDACRates == 0 means none has LDAC.
@property(readonly) NSUInteger discoveredSinkCount;
/// YES once every free sink endpoint of the last DISCOVER answered GET_ALL_CAPABILITIES or GET_CAPABILITIES (the
/// session asks them all before SET_CONFIGURATION, then configures the first that fits): discoveredCapabilities is
/// then the headphones' whole offer. NO before, again from each new DISCOVER (a renegotiation) until its sweep is
/// done, and after a sweep in which an endpoint refused both queries or did not answer in time (it is skipped as
/// unknown; the session still configures a fitting endpoint, else fails — HBErrorTimeout when an endpoint did not
/// answer, HBErrorNoHiResCodec otherwise).
@property(readonly) BOOL discoveryComplete;
/// YES once this session dropped macOS's link (closeConnection in the takeover); never for the test inits. A failure
/// before that (e.g. HBErrorPrivateAPIUnavailable) leaves the headphones with macOS: there is nothing to wait for.
@property(readonly) BOOL tookOver;
/// YES once restoreHook ran (it runs at most once): the headphones are on their way back to macOS. Set before the
/// Closed/Failed callback whenever the restore was due — after a takeover, or on any stop (stopAndRestoreSystemAudio),
/// e.g. the app ending a stream whose transport died even though this session paged the headphones itself.
@property(readonly) BOOL restoredSystemAudio;
/// Gives A2DP back to macOS; runs at most once, before the Closed/Failed callback: on stopAndRestoreSystemAudio,
/// and on any failure after a takeover — except when the headphones left on their own (linkProbe says the link is
/// down) on a Failed HBErrorSinkDisconnected, or on a stop after the stream had been configured: then there is
/// nothing to give back, and the link must not be dropped or paged. Default (device init): closeConnection (off the main queue), wait for the
/// link to actually drop (up to 15 s), then openConnection 1.5 s later (paged up to 3 times while the device
/// refuses); nil for the test init. The reconnect is
/// asynchronous: the process must stay alive until it completes.
@property(copy, nullable) void (^restoreHook)(void);
/// Checked first by startWithCodec:sampleRateBit:, before any takeover; NO -> Failed HBErrorPrivateAPIUnavailable.
/// Default (device init): +[HBL2CAPChannel privateAPIAvailableForDevice:]; nil (test inits): skipped.
@property(copy, nullable) BOOL (^privateAPIPreflight)(void);
/// Whether the baseband link to the headphones is up. Default (device init): the device's isConnected; nil (test
/// inits): treated as up.
@property(copy, nullable) BOOL (^linkProbe)(void);
/// Deadline for each sink answer during setup/suspend/resume (default 5 s) -> Failed HBErrorTimeout.
@property NSTimeInterval transactionTimeout;
/// Deadline for one signaling-channel open (default 3 s); no callback by then counts as a failed attempt.
@property NSTimeInterval signalingOpenTimeout;
/// Spike knob (default 0 = off): when > 0 and this session took over macOS's link, AVDTP START of the session's
/// first transport is sent this many seconds after that transport is ready instead of at once, so bluetoothd's own
/// A2DP retry (rejected by the sink ~10 s after the takeover) lands in silence. The state stays Configured
/// meanwhile; a stop cancels the START. Never again in the same session: a rate reconfigure's or codec switch's
/// new transport, or a negotiation retry, starts at once.
@property NSTimeInterval startDelayAfterTakeover;
/// Pause between failed signaling-open attempts (default 1 s).
@property NSTimeInterval openRetryInterval;
/// Signaling-open attempts before Failed HBErrorChannelOpenFailed (default 10).
@property NSInteger maxOpenAttempts;
/// A reject of SET_CONFIGURATION, OPEN or START during setup (e.g. BAD_STATE while bluetoothd's own A2DP connect
/// races ours) restarts the negotiation: ABORT, close the signaling channel, wait negotiationRetryInterval
/// (default 2 s), then a fresh round of signaling-open attempts and DISCOVER. Up to maxNegotiationRetries
/// (default 3) restarts, then Failed HBErrorSinkRejected. Needs a way to reopen (device or opener init).
@property NSTimeInterval negotiationRetryInterval;
@property NSInteger maxNegotiationRetries;
/// Called on the main queue with every session log line (also sent to os_log, subsystem HiResBuddy).
@property(copy, nullable) void (^logHandler)(NSString *message);
/// Full path to Streaming: privateAPIPreflight, then if the device is connected, takeover (closeConnection, first attempt 1 s later). Then
/// signaling-open attempts (up to maxOpenAttempts, openRetryInterval apart): when the baseband link is down,
/// openConnection and wait for it (connectionComplete or isConnected, at most 10 s); then open PSM 0x19 with a
/// signalingOpenTimeout deadline (a channel arriving after its deadline is closed). Then DISCOVER,
/// GET_ALL_CAPABILITIES (GET_CAPABILITIES when refused) on every free sink endpoint (each endpoint's codec is
/// logged; see discoveryComplete for one that answers neither), SET_CONFIGURATION with `codec` at sfBit on the
/// first that offers it in its channel mode — with Delay Reporting when the endpoint lists it; refused, it is sent
/// once more without — OPEN, transport, START.
/// A reject of the last three restarts the negotiation (see negotiationRetryInterval). Only from Idle.
- (void)startWithCodec:(HBCodecConfig *)codec sampleRateBit:(uint8_t)sfBit;
/// LDAC stereo: startWithCodec:HBCodecConfig.ldac sampleRateBit:sfBit.
- (void)startWithSampleRateBit:(uint8_t)sfBit;
/// Streaming -> Suspended (SUSPEND) and back (START).
- (void)suspend;
- (void)resume;
/// Switches the running stream (same codec) to another sample-rate bit; the delegate sees Suspended, then Streaming
/// again with negotiatedSampleRateBit/negotiatedCodec updated. A rate the codec cannot run at (aptX HD: 88.2/96 kHz)
/// is ignored (logged). Only from Streaming. LDAC: SUSPEND, RECONFIGURE (signal 5), START — the
/// transport stays. aptX HD (RECONFIGURE not assumed to work): the reopen path below straight away — the delegate
/// sees Suspended, then CLOSE … START on a new transport. If the sink refuses SUSPEND or RECONFIGURE: CLOSE, then DISCOVER (repeated up to 3 times,
/// 500 ms apart, while the sink still lists the endpoint in use or no free sink), GET_CAPABILITIES,
/// SET_CONFIGURATION at the new rate, OPEN, a new transport from the helper, START — no takeover, the link stays
/// up; transportGeneration goes up. A reject or timeout after that point -> Failed (HBErrorSinkRejected /
/// HBErrorTimeout). Ignored in other states, while a transaction is pending, or when sfBit is already the
/// negotiated one.
- (void)reconfigureWithSampleRateBit:(uint8_t)sfBit;
/// Switches the running stream to another codec (e.g. LDAC -> aptX HD) at sfBit without giving the headphones back
/// to macOS: the delegate sees Suspended, then CLOSE, DISCOVER, GET_CAPABILITIES on every free sink, then on the
/// first offering `codec` at sfBit SET_CONFIGURATION, OPEN, a new transport from the helper, START, and Streaming
/// again — the reconfigure's reopen path, no takeover, no restoreHook. No sink offering it -> Failed HBErrorNoHiResCodec (restoring as any failure
/// after a takeover does). The same codec as now is a plain reconfigureWithSampleRateBit:. Ignored outside
/// Streaming, while busy, or when the codec cannot run at sfBit.
- (void)switchToCodec:(HBCodecConfig *)codec sampleRateBit:(uint8_t)sfBit NS_SWIFT_NAME(switchCodec(to:sampleRateBit:));
/// YES while reconfigureWithSampleRateBit: or switchToCodec:sampleRateBit: is in progress.
@property(readonly) BOOL reconfiguring;
/// The sink's last AVDTP Delay Report (signal 0x0d: its playback delay, in 1/10 ms); 0 until one arrives, and
/// again from the start of a rate reconfigure or codec switch (the new stream's delay is reported anew).
@property(readonly) NSUInteger sinkDelayTenthsMs;
/// SET_CONFIGURATION of the current stream included Delay Reporting (the endpoint offered it), so the sink may
/// send DELAY_REPORT. NO on the XM4, whose LDAC endpoint does not offer it.
@property(readonly) BOOL delayReportingConfigured;
/// Called on the main queue with every Delay Report the sink sends (in 1/10 ms), after sinkDelayTenthsMs is set.
@property(copy, nullable) void (^onSinkDelayReport)(NSUInteger tenthsMs);
/// SUSPEND + CLOSE (each waited for at most 1 s), closes the channels, terminates the helper, runs restoreHook
/// (unless a failure already did), then Closed.
/// No-op when Idle or Closed.
- (void)stopAndRestoreSystemAudio;
@end

NS_ASSUME_NONNULL_END
