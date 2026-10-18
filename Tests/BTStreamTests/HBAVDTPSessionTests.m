#import <XCTest/XCTest.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>
#import "BTStream.h"

static NSData *HEX(NSString *s) {
    NSMutableData *d = [NSMutableData data];
    for (NSString *tok in [s componentsSeparatedByString:@" "]) {
        if (tok.length == 0) continue;
        uint8_t b = (uint8_t)strtoul(tok.UTF8String, NULL, 16);
        [d appendBytes:&b length:1];
    }
    return d;
}

static uint8_t SignalOf(NSData *msg) { return msg.length > 1 ? ((const uint8_t *)msg.bytes)[1] & 0x3f : 0; }

/// Signaling channel stand-in: records writes, lets the test play the sink.
@interface HBFakeSignalingChannel : HBL2CAPChannel
@property(readonly) NSMutableArray<NSData *> *sent;
- (void)reply:(NSData *)msg;
- (void)simulateClose;
@end

@implementation HBFakeSignalingChannel {
    NSMutableArray<NSData *> *_sent;
}
- (NSMutableArray<NSData *> *)sent { if (!_sent) _sent = [NSMutableArray array]; return _sent; }
- (BOOL)write:(NSData *)data { [self.sent addObject:[data copy]]; return YES; }
- (void)reply:(NSData *)msg { [self.delegate channel:self didReceive:msg]; }
- (void)simulateClose { [self close]; [self.delegate channelDidClose:self]; }
@end

@interface HBSessionRecorder : NSObject <HBAVDTPSessionDelegate>
@property(strong) NSMutableArray<NSNumber *> *states;
@property(strong, nullable) NSError *lastError;
@property(copy, nullable) void (^onState)(HBAVDTPSession *s, HBSessionState state);
@property int transportFDAtCallback;
@property BOOL transportFDOpenAtCallback;
@end

@implementation HBSessionRecorder
- (instancetype)init { if ((self = [super init])) _states = [NSMutableArray array]; return self; }
- (void)session:(HBAVDTPSession *)s didChangeState:(HBSessionState)state error:(NSError *)err {
    [self.states addObject:@(state)];
    if (err) self.lastError = err;
    self.transportFDAtCallback = s.transportFD;
    self.transportFDOpenAtCallback = s.transportFD >= 0 && fcntl(s.transportFD, F_GETFD) != -1;
    if (self.onState) self.onState(s, state);
}
@end

@interface BTStreamTests_HBAVDTPSessionTests : XCTestCase
@end

@implementation BTStreamTests_HBAVDTPSessionTests {
    int _sigPeer, _transportPeer;
    HBFakeSignalingChannel *_fake;
    HBAVDTPSession *_session;
    HBSessionRecorder *_recorder;
    int _providedFD;
    BOOL _handedOver;               // after the provider runs, the session owns _providedFD
}

- (void)setUp {
    int sv[2], tv[2];
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, sv), 0);
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, tv), 0);
    _sigPeer = sv[1];
    _transportPeer = tv[1];
    _providedFD = tv[0];
    _fake = [[HBFakeSignalingChannel alloc] initWithSocketFD:sv[0] name:@"fake-sig"];
    __weak typeof(self) weakSelf = self;
    _session = [[HBAVDTPSession alloc] initWithSignalingChannel:_fake transportProvider:^(void (^done)(int)) {
        typeof(self) me = weakSelf;
        me->_handedOver = YES;
        done(me->_providedFD);
    }];
    _recorder = [HBSessionRecorder new];
    _session.delegate = _recorder;
}

- (void)tearDown {
    _session = nil;                 // dealloc closes the transport fd it owns
    [_fake close];
    close(_sigPeer);
    close(_transportPeer);
    if (!_handedOver) close(_providedFD);
    [super tearDown];
}

// SBC, AAC and LDAC capability responses (XM4 captures, labels 2..4 as the session sends them). The session asks
// every free endpoint before configuring, so with LDAC the DISCOVER answer is the XM4's trimmed to its first three
// sink endpoints (seid 1–3: SBC, AAC, LDAC); without, all six of the capture (seid 3–6 answering SBC).
- (void)replyDiscoverAndCaps:(BOOL)withLDAC {
    [_fake reply:withLDAC ? HEX(@"12 01 04 08 08 08 0c 08") : HEX(@"12 01 04 08 08 08 0c 08 10 08 14 08 18 08")];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPGetAllCapabilities);
    [_fake reply:HEX(@"22 0c 01 00 07 06 00 00 ff ff 02 35")];
    [_fake reply:HEX(@"32 0c 01 00 07 08 00 02 c0 01 8c 84 e2 00 04 02 02 00")];
    if (withLDAC) {
        [_fake reply:HEX(@"42 0c 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00")];
    } else {
        for (NSString *label in @[ @"4", @"5", @"6", @"7" ])   // endpoints 3..6: SBC only
            [_fake reply:HEX([label stringByAppendingString:@"2 0c 01 00 07 06 00 00 ff ff 02 35"])];
    }
}

- (void)driveToStreaming {
    [_session startWithSampleRateBit:0x10];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPDiscover);
    [self replyDiscoverAndCaps:YES];
    NSData *conf = _fake.sent.lastObject;
    XCTAssertEqual(SignalOf(conf), HBAVDTPSetConfiguration);
    NSData *payload = [conf subdataWithRange:NSMakeRange(2, conf.length - 2)];
    XCTAssertEqualObjects(payload, [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 ldacSampleRateBit:0x10 channelModeBit:0x01]);
    [_fake reply:HEX(@"52 03")];
    XCTAssertEqual(_session.state, HBSessionConfigured);
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"60 06 0c"));
    [_fake reply:HEX(@"62 06")];
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"70 07 0c"));
    [_fake reply:HEX(@"72 07")];
}

/// Negotiation up to the OPEN accept: the transport is handed over right then, and START follows (at once or after
/// startDelayAfterTakeover).
- (void)driveToOpenAccepted {
    [_session startWithSampleRateBit:0x10];
    [self replyDiscoverAndCaps:YES];
    [_fake reply:HEX(@"52 03")];
    [_fake reply:HEX(@"62 06")];
}

- (BOOL)startWasSent {
    for (NSData *d in _fake.sent) if (SignalOf(d) == HBAVDTPStart) return YES;
    return NO;
}

- (void)testStartIsDelayedAfterTakeover {
    _session.startDelayAfterTakeover = 0.3;
    [_session setValue:@YES forKey:@"tookOver"];
    [self driveToOpenAccepted];
    XCTAssertTrue(_handedOver, @"the transport is ready");
    XCTAssertFalse([self startWasSent], @"START waits for the delay");
    XCTAssertEqual(_session.state, HBSessionConfigured);
    [self spinUntil:^BOOL { return NO; } timeout:0.15];
    XCTAssertFalse([self startWasSent]);
    [self spinUntil:^BOOL { return [self startWasSent]; } timeout:2];
    XCTAssertTrue([self startWasSent], @"START follows after the delay");
    [_fake reply:HEX(@"72 07")];
    XCTAssertEqual(_session.state, HBSessionStreaming);
}

- (void)testStartIsImmediateWithoutDelayOrTakeover {
    _session.startDelayAfterTakeover = 0.3;                           // no takeover: the delay does not apply
    [self driveToOpenAccepted];
    XCTAssertTrue([self startWasSent]);
}

- (void)testStartIsImmediateWithZeroDelayAfterTakeover {
    [_session setValue:@YES forKey:@"tookOver"];
    [self driveToOpenAccepted];
    XCTAssertTrue([self startWasSent]);
}

- (void)testStopDuringStartDelayCancelsStart {
    _session.startDelayAfterTakeover = 0.2;
    [_session setValue:@YES forKey:@"tookOver"];
    _session.restoreHook = ^{};
    [self driveToOpenAccepted];
    XCTAssertFalse([self startWasSent]);
    [_session stopAndRestoreSystemAudio];
    [self spinUntil:^BOOL { return NO; } timeout:0.5];
    XCTAssertFalse([self startWasSent], @"a stop during the wait cancels the START");
}

- (void)testHappyPathReachesStreaming {
    [self driveToStreaming];
    XCTAssertEqual(_session.state, HBSessionStreaming);
    XCTAssertEqual(((const uint8_t *)_fake.sent.lastObject.bytes)[1], HBAVDTPStart);
    XCTAssertEqual(_session.transportFD, _providedFD);
    XCTAssertEqual(_session.negotiatedSampleRateBit, 0x10);
    XCTAssertEqual(_session.discoveredLDACRates, 0x3c);
    XCTAssertEqualObjects(_recorder.states, (@[ @(HBSessionConnecting), @(HBSessionConfigured), @(HBSessionStreaming) ]));
}

- (void)testStrayRejectWhileStreamingIsIgnored {
    [self driveToStreaming];
    NSUInteger sentBefore = _fake.sent.count;
    [_fake reply:HEX(@"73 01 31")];
    XCTAssertEqual(_session.state, HBSessionStreaming);
    XCTAssertEqual(_fake.sent.count, sentBefore);
    XCTAssertNil(_recorder.lastError);
}

- (void)testSinkCommandIsAccepted {
    [self driveToStreaming];
    [_fake reply:HEX(@"00 0d 04 00 64")];
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"02 0d"));
    XCTAssertEqual(_session.state, HBSessionStreaming);
}

- (void)testXM4EndpointDoesNotGetDelayReporting {
    [self driveToStreaming];                                   // asserts SET_CONFIGURATION without `08 00`
    XCTAssertFalse(_session.delayReportingConfigured);
}

- (void)testDelayReportingIsConfiguredWhenTheEndpointOffersIt {
    [_session startWithSampleRateBit:0x10];
    [_fake reply:HEX(@"12 01 04 08 08 08 0c 08")];
    [_fake reply:HEX(@"22 0c 01 00 07 06 00 00 ff ff 02 35 08 00")];   // SBC with delay reporting: not chosen
    [_fake reply:HEX(@"32 0c 01 00 07 08 00 02 c0 01 8c 84 e2 00 04 02 02 00")];
    [_fake reply:HEX(@"42 0c 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00 08 00")];
    NSData *conf = _fake.sent.lastObject;
    XCTAssertEqual(SignalOf(conf), HBAVDTPSetConfiguration);
    HBCodecConfig *ldac = [HBCodecConfig ldacWithSampleRateBit:0x10 channelModeBit:0x01];
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(2, conf.length - 2)],
                          [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:ldac delayReporting:YES]);
    XCTAssertFalse(_session.delayReportingConfigured, @"not before the sink accepts");
    [_fake reply:HEX(@"52 03")];
    XCTAssertTrue(_session.delayReportingConfigured);
}

- (void)testSinkDelayReportIsParsedAndAcked {
    [self driveToStreaming];
    XCTAssertEqual(_session.sinkDelayTenthsMs, 0u, @"unknown until the sink reports it");
    NSMutableArray<NSNumber *> *reports = [NSMutableArray array];
    _session.onSinkDelayReport = ^(NSUInteger tenthsMs) {
        XCTAssertTrue(NSThread.isMainThread);
        [reports addObject:@(tenthsMs)];
    };
    [_fake reply:HEX(@"00 0d 0c 03 e8")];                      // label 0, DELAY_REPORT, ACP SEID 3, 1000 × 0.1 ms
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"02 0d"), @"acknowledged");
    XCTAssertEqual(_session.sinkDelayTenthsMs, 1000u);
    XCTAssertEqualObjects(reports, @[ @1000 ]);
    XCTAssertEqual(_session.state, HBSessionStreaming);
    [_fake reply:HEX(@"10 0d 0c")];                            // truncated: acknowledged, ignored
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"12 0d"));
    XCTAssertEqual(_session.sinkDelayTenthsMs, 1000u);
    XCTAssertEqual(reports.count, 1u);
    [_session reconfigureWithSampleRateBit:0x20];
    XCTAssertTrue(_session.reconfiguring);
    XCTAssertEqual(_session.sinkDelayTenthsMs, 0u, @"a new stream configuration: its delay is reported anew");
}

- (void)testSinkDisconnectStopsStreamAndReports {
    [self driveToStreaming];
    [_fake simulateClose];
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqualObjects(_recorder.lastError.domain, HBErrorDomain);
    XCTAssertEqual(_recorder.lastError.code, HBErrorSinkDisconnected);
    // still usable while the delegate hears about it, closed right after
    XCTAssertEqual(_recorder.transportFDAtCallback, _providedFD);
    XCTAssertTrue(_recorder.transportFDOpenAtCallback);
    XCTAssertEqual(_session.transportFD, -1);
    XCTAssertEqual(fcntl(_providedFD, F_GETFD), -1);
}

- (void)testSinkCloseWhileStreamingFails {
    [self driveToStreaming];
    [_fake reply:HEX(@"00 08 0c")];
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"02 08"));
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorSinkDisconnected);
}

- (void)testSinkSuspendAndStartAreApplied {
    [self driveToStreaming];
    [_fake reply:HEX(@"00 09 0c")];
    XCTAssertEqual(_session.state, HBSessionSuspended);
    [_fake reply:HEX(@"10 07 0c")];
    XCTAssertEqual(_session.state, HBSessionStreaming);
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"12 07"));
}

- (void)testResponsesWithWrongLabelAreIgnored {
    [_session startWithSampleRateBit:0x10];               // DISCOVER goes out with label 1
    [_fake reply:HEX(@"52 01 04 08 08 08")];               // accept, label 5
    XCTAssertEqual(_fake.sent.count, 1);
    [_fake reply:HEX(@"53 01 31")];                        // reject, label 5
    XCTAssertEqual(_session.state, HBSessionConnecting);
    XCTAssertNil(_recorder.lastError);
    [_fake reply:HEX(@"12 01 04 08 08 08")];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPGetAllCapabilities);
}

- (void)testStopInsideConnectingCallbackHaltsSetup {
    __block int restored = 0;
    _session.restoreHook = ^{ restored++; };
    _recorder.onState = ^(HBAVDTPSession *s, HBSessionState state) {
        if (state == HBSessionConnecting) [s stopAndRestoreSystemAudio];
    };
    [_session startWithSampleRateBit:0x10];
    XCTAssertEqual(_fake.sent.count, 0);
    XCTAssertEqual(_session.state, HBSessionClosed);
    XCTAssertEqual(restored, 1);
}

- (void)testSilentSinkTimesOut {
    _session.transactionTimeout = 0.05;
    [_session startWithSampleRateBit:0x10];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
    while (_session.state == HBSessionConnecting && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorTimeout);
}

- (void)testLDACEndpointWithoutRequestedRateIsSkipped {
    [_session startWithSampleRateBit:0x02];               // 176.4 kHz: the XM4's LDAC caps (0x3c) lack it
    [self replyDiscoverAndCaps:YES];
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorNoLDAC);
    XCTAssertEqual(_session.discoveredSinkCount, 3u);
    XCTAssertTrue(_session.discoveryComplete);
    XCTAssertEqual(_session.discoveredLDACRates, 0x3c, @"LDAC is there, just not at this rate");
}

- (void)testAllSinkEndpointsInUseFailsWithoutLDACVerdict {
    [_session startWithSampleRateBit:0x10];
    [_fake reply:HEX(@"12 01 06 08 0a 08")];               // seid 1 and 2: sinks, both in use
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorNoLDAC);
    XCTAssertEqual(_session.discoveredSinkCount, 0u);
    XCTAssertEqual(_session.discoveredLDACRates, 0);
}

- (void)testStopSendsSuspendCloseAndReconnects {
    [self driveToStreaming];
    __block int restored = 0;
    _session.restoreHook = ^{ restored++; };
    [_session stopAndRestoreSystemAudio];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPSuspend);
    XCTAssertEqual(restored, 0);
    [_fake reply:HEX(@"82 09")];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPClose);
    [_fake reply:HEX(@"92 08")];
    XCTAssertEqual(restored, 1);
    XCTAssertEqual(_session.state, HBSessionClosed);
    XCTAssertEqual(_session.transportFD, -1);
    [_session stopAndRestoreSystemAudio];
    XCTAssertEqual(restored, 1, @"a second stop must not restore again");
}

- (void)testSuspendAndResume {
    [self driveToStreaming];
    [_session suspend];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPSuspend);
    [_fake reply:HEX(@"83 09 0c 31")];                  // refused: still streaming, and a retry is allowed
    XCTAssertEqual(_session.state, HBSessionStreaming);
    [_session suspend];
    [_fake reply:HEX(@"92 09")];
    XCTAssertEqual(_session.state, HBSessionSuspended);
    [_session resume];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPStart);
    [_fake reply:HEX(@"a2 07")];
    XCTAssertEqual(_session.state, HBSessionStreaming);
}

- (void)testNoLDACEndpointFails {
    [_session startWithSampleRateBit:0x10];
    [self replyDiscoverAndCaps:NO];
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqualObjects(_recorder.lastError.domain, HBErrorDomain);
    XCTAssertEqual(_recorder.lastError.code, HBErrorNoLDAC);
    XCTAssertEqual(_session.discoveredSinkCount, 6u);
    XCTAssertEqual(_session.discoveredLDACRates, 0, @"no endpoint had LDAC");
}

#pragma mark - Signaling open attempts (test opener; paging/takeover need hardware)

/// A fake signaling channel on a fresh socketpair; the peer end goes into `peers` for tearDown-free cleanup.
- (HBFakeSignalingChannel *)newFakeChannelKeepingPeerIn:(NSMutableArray<NSNumber *> *)peers {
    int sv[2];
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, sv), 0);
    [peers addObject:@(sv[1])];
    return [[HBFakeSignalingChannel alloc] initWithSocketFD:sv[0] name:@"fake-sig-2"];
}

- (void)spinUntil:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!condition() && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

- (void)testSignalingOpenTimesOutAndRetries {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array];
    HBFakeSignalingChannel *second = [self newFakeChannelKeepingPeerIn:peers];
    HBFakeSignalingChannel *late = [self newFakeChannelKeepingPeerIn:peers];
    NSMutableArray *completions = [NSMutableArray array];
    HBAVDTPSession *s = [[HBAVDTPSession alloc] initWithSignalingOpener:^(void (^done)(HBL2CAPChannel *, NSInteger)) {
        [completions addObject:[done copy]];
        if (completions.count == 2) done(second, 0);       // the first attempt never calls back
    } transportProvider:^(void (^done)(int)) { done(-1); }];
    s.signalingOpenTimeout = 0.1;
    s.openRetryInterval = 0.05;
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;

    [s startWithSampleRateBit:0x10];
    XCTAssertEqual(completions.count, 1u);
    [self spinUntil:^BOOL { return second.sent.count > 0; } timeout:2];
    XCTAssertEqual(completions.count, 2u, @"a second attempt follows the first one's deadline");
    XCTAssertEqual(SignalOf(second.sent.lastObject), HBAVDTPDiscover);

    // the first attempt's channel shows up after its deadline: closed and ignored
    ((void (^)(HBL2CAPChannel *, NSInteger))completions[0])(late, 0);
    XCTAssertEqual(late.socketFD, -1);
    XCTAssertEqual(late.sent.count, 0u);
    XCTAssertEqualObjects(rec.states, @[ @(HBSessionConnecting) ]);

    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testOpenAttemptsExhaustedFails {
    __block int calls = 0;
    HBAVDTPSession *s = [[HBAVDTPSession alloc] initWithSignalingOpener:^(void (^done)(HBL2CAPChannel *, NSInteger)) {
        if (++calls == 2) done(nil, 5);                    // one explicit failure, the others never call back
    } transportProvider:^(void (^done)(int)) { done(-1); }];
    s.signalingOpenTimeout = 0.05;
    s.openRetryInterval = 0.02;
    s.maxOpenAttempts = 3;
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;
    NSMutableArray<NSString *> *logged = [NSMutableArray array];
    s.logHandler = ^(NSString *m) { [logged addObject:m]; };

    [s startWithSampleRateBit:0x10];
    [self spinUntil:^BOOL { return s.state == HBSessionFailed; } timeout:2];
    XCTAssertEqual(calls, 3);
    XCTAssertEqualObjects(rec.states, (@[ @(HBSessionConnecting), @(HBSessionFailed) ]));
    XCTAssertEqualObjects(rec.lastError.domain, HBErrorDomain);
    XCTAssertEqual(rec.lastError.code, HBErrorChannelOpenFailed);
    XCTAssertGreaterThanOrEqual(logged.count, 3u, @"each attempt is reported through logHandler");
}

#pragma mark - Negotiation retry after a setup reject

/// Answers the channel's last command (same label) with `type` (2 accept, 3 reject) and `rest` hex bytes.
static void Answer(HBFakeSignalingChannel *ch, uint8_t type, NSString *rest) {
    const uint8_t *last = ch.sent.lastObject.bytes;
    NSMutableData *msg = [NSMutableData dataWithBytes:(uint8_t[]){ (uint8_t)((last[0] & 0xf0) | type), last[1] } length:2];
    [msg appendData:HEX(rest)];
    [ch reply:msg];
}

/// DISCOVER → GET_CAPABILITIES (LDAC on the first queried endpoint) → SET_CONFIGURATION accepted; OPEN is sent.
- (void)negotiateUpToOpenOn:(HBFakeSignalingChannel *)ch {
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPDiscover);
    Answer(ch, 2, @"0c 08");                                         // one free sink, seid 3
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPGetAllCapabilities);
    Answer(ch, 2, @"01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00");
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPSetConfiguration);
    Answer(ch, 2, @"");
    XCTAssertEqualObjects(ch.sent.lastObject.length ? [ch.sent.lastObject subdataWithRange:NSMakeRange(1, 2)] : nil,
                          HEX(@"06 0c"));
}

- (HBAVDTPSession *)sessionOpeningChannels:(NSArray<HBFakeSignalingChannel *> *)channels opens:(int *)opens {
    __block int n = 0;
    int *counter = opens;
    HBAVDTPSession *s = [[HBAVDTPSession alloc] initWithSignalingOpener:^(void (^done)(HBL2CAPChannel *, NSInteger)) {
        HBFakeSignalingChannel *ch = n < (int)channels.count ? channels[n] : nil;
        n++;
        if (counter) *counter = n;
        done(ch, ch ? 0 : 5);
    } transportProvider:^(void (^done)(int)) {
        int tv[2];
        socketpair(AF_UNIX, SOCK_STREAM, 0, tv);
        close(tv[1]);
        done(tv[0]);
    }];
    s.negotiationRetryInterval = 0.05;
    return s;
}

- (void)testOpenRejectedWithBadStateRetriesNegotiation {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array];
    HBFakeSignalingChannel *first = [self newFakeChannelKeepingPeerIn:peers];
    HBFakeSignalingChannel *second = [self newFakeChannelKeepingPeerIn:peers];
    int opens = 0;
    HBAVDTPSession *s = [self sessionOpeningChannels:@[ first, second ] opens:&opens];
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;

    [s startWithSampleRateBit:0x10];
    [self negotiateUpToOpenOn:first];
    Answer(first, 3, @"31");                                          // OPEN rejected: BAD_STATE
    XCTAssertEqual(SignalOf(first.sent.lastObject), HBAVDTPAbort, @"the configured stream is aborted");
    XCTAssertEqualObjects([first.sent.lastObject subdataWithRange:NSMakeRange(2, 1)], HEX(@"0c"));
    XCTAssertEqual(first.socketFD, -1, @"the signaling channel is closed");
    XCTAssertNotEqual(s.state, HBSessionFailed);
    XCTAssertEqual(opens, 1, @"the reopen waits for the retry delay");

    [self spinUntil:^BOOL { return second.sent.count > 0; } timeout:2];
    XCTAssertEqual(opens, 2);
    [self negotiateUpToOpenOn:second];
    Answer(second, 2, @"");                                           // OPEN accepted → transport → START
    XCTAssertEqual(SignalOf(second.sent.lastObject), HBAVDTPStart);
    Answer(second, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    XCTAssertNil(rec.lastError);
    XCTAssertEqualObjects(rec.states, (@[ @(HBSessionConnecting), @(HBSessionConfigured), @(HBSessionConnecting),
                                          @(HBSessionConfigured), @(HBSessionStreaming) ]));
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testSetupRejectsBeyondRetryLimitFail {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array];
    HBFakeSignalingChannel *first = [self newFakeChannelKeepingPeerIn:peers];
    HBFakeSignalingChannel *second = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOpeningChannels:@[ first, second ] opens:NULL];
    s.maxNegotiationRetries = 1;
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;

    [s startWithSampleRateBit:0x10];
    [self negotiateUpToOpenOn:first];
    Answer(first, 3, @"31");
    [self spinUntil:^BOOL { return second.sent.count > 0; } timeout:2];
    [self negotiateUpToOpenOn:second];
    Answer(second, 3, @"31");
    XCTAssertEqual(s.state, HBSessionFailed);
    XCTAssertEqual(rec.lastError.code, HBErrorSinkRejected);
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

#pragma mark - Private API preflight, link loss

- (void)testPrivateAPIPreflightFailureFailsBeforeAnyTakeover {
    __block int restored = 0;
    __block int preflights = 0;
    _session.restoreHook = ^{ restored++; };
    _session.privateAPIPreflight = ^BOOL { preflights++; return NO; };
    [_session startWithSampleRateBit:0x10];
    XCTAssertEqual(preflights, 1);
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqualObjects(_recorder.lastError.domain, HBErrorDomain);
    XCTAssertEqual(_recorder.lastError.code, HBErrorPrivateAPIUnavailable);
    XCTAssertEqual(_fake.sent.count, 0u, @"nothing is sent");
    XCTAssertEqual(restored, 0, @"no takeover happened: nothing to restore");
}

- (void)testPrivateAPIPreflightOnThisMac {
    // The selectors and CBL2CAPChannel ivars the device path relies on exist on the macOS running the tests.
    XCTAssertTrue([HBL2CAPChannel privateAPIAvailableForDevice:nil]);
}

- (void)testSinkDisconnectWithLinkDownDoesNotRestore {
    [self driveToStreaming];
    __block int restored = 0;
    _session.restoreHook = ^{ restored++; };
    [_session setValue:@YES forKey:@"tookOver"];                       // as after a real takeover
    _session.linkProbe = ^BOOL { return NO; };                        // the headphones went away
    [_fake simulateClose];
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorSinkDisconnected);
    XCTAssertEqual(restored, 0, @"no closeConnection, no paging: the headphones left on their own");
}

- (void)testSinkDisconnectWithLinkUpStillRestoresAfterTakeover {
    [self driveToStreaming];
    __block int restored = 0;
    _session.restoreHook = ^{ restored++; };
    [_session setValue:@YES forKey:@"tookOver"];
    _session.linkProbe = ^BOOL { return YES; };                       // e.g. the sink sent CLOSE, link still up
    [_fake reply:HEX(@"00 08 0c")];
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(restored, 1);
}

- (void)testStopWithLinkDownDoesNotRestore {
    [self driveToStreaming];
    __block int restored = 0;
    _session.restoreHook = ^{ restored++; };
    _session.linkProbe = ^BOOL { return NO; };
    [_session stopAndRestoreSystemAudio];
    [_fake reply:HEX(@"82 09")];
    [_fake reply:HEX(@"92 08")];
    XCTAssertEqual(_session.state, HBSessionClosed);
    XCTAssertEqual(restored, 0, @"the stream was up and the link is gone: nothing to give back");
}

- (void)testTookOverStaysNoWithoutATakeover {
    XCTAssertFalse(_session.tookOver, @"nothing done yet");
    [self driveToStreaming];
    XCTAssertFalse(_session.tookOver, @"the test init never drops macOS's link");
}

- (void)testRestoredSystemAudioTracksTheRestoreHook {
    __block int restored = 0;
    _session.restoreHook = ^{ restored++; };
    [self driveToStreaming];
    XCTAssertFalse(_session.restoredSystemAudio);
    __block BOOL restoredAtCallback = NO;
    _recorder.onState = ^(HBAVDTPSession *s, HBSessionState state) {
        if (state == HBSessionClosed) restoredAtCallback = s.restoredSystemAudio;
    };
    [_session stopAndRestoreSystemAudio];
    [_fake reply:HEX(@"82 09")];
    [_fake reply:HEX(@"92 08")];
    XCTAssertEqual(_session.state, HBSessionClosed);
    XCTAssertEqual(restored, 1);
    XCTAssertTrue(restoredAtCallback, @"already set when the delegate hears Closed");
}

- (void)testFailureWithoutTakeoverDoesNotRestore {
    __block int restored = 0;
    _session.restoreHook = ^{ restored++; };
    _session.privateAPIPreflight = ^BOOL { return NO; };
    [_session startWithSampleRateBit:0x10];
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(restored, 0);
    XCTAssertFalse(_session.restoredSystemAudio);
}

- (void)testTookOverStaysNoWhenPreflightFails {
    _session.privateAPIPreflight = ^BOOL { return NO; };
    [_session startWithSampleRateBit:0x10];
    XCTAssertEqual(_recorder.lastError.code, HBErrorPrivateAPIUnavailable);
    XCTAssertFalse(_session.tookOver, @"the preflight runs before any takeover");
}

- (void)testNoHiResCodecKeepsTheOldNameAndValue {
    XCTAssertEqual(HBErrorNoHiResCodec, 2);
    XCTAssertEqual(HBErrorNoLDAC, HBErrorNoHiResCodec);
}

- (void)testSetupRejectWithoutWayToReopenFails {
    [_session startWithSampleRateBit:0x10];
    [self replyDiscoverAndCaps:YES];
    [_fake reply:HEX(@"53 03 31")];                                   // SET_CONFIGURATION rejected
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorSinkRejected);
}

#pragma mark - Reconfigure (source rate change)

- (void)testReconfigurePayloadCarriesOnlyTheCodec {
    XCTAssertEqualObjects([HBAVDTP reconfigurePayloadForSEID:3 ldacSampleRateBit:0x04 channelModeBit:0x01],
                          HEX(@"0c 07 0a 00 ff 2d 01 00 00 aa 00 04 01"));
}

- (void)testReconfigureAcceptedKeepsTransport {
    [self driveToStreaming];
    [_session reconfigureWithSampleRateBit:0x04];
    XCTAssertTrue(_session.reconfiguring);
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"80 09 0c"));
    [_fake reply:HEX(@"82 09")];
    XCTAssertEqual(_session.state, HBSessionSuspended);
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"90 05 0c 07 0a 00 ff 2d 01 00 00 aa 00 04 01"));
    [_fake reply:HEX(@"92 05")];
    XCTAssertEqual(_session.negotiatedSampleRateBit, 0x04);
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"a0 07 0c"));
    [_fake reply:HEX(@"a2 07")];
    XCTAssertEqual(_session.state, HBSessionStreaming);
    XCTAssertFalse(_session.reconfiguring);
    XCTAssertEqual(_session.transportFD, _providedFD, @"same transport");
    XCTAssertNotEqual(fcntl(_providedFD, F_GETFD), -1);
    XCTAssertNil(_recorder.lastError);
    XCTAssertEqualObjects(_recorder.states, (@[ @(HBSessionConnecting), @(HBSessionConfigured), @(HBSessionStreaming),
                                                @(HBSessionSuspended), @(HBSessionStreaming) ]));
}

/// DISCOVER (seid 1–4) → SBC, AAC, LDAC (seid 3), aptX HD 44.1/48 stereo (seid 4) → SET_CONFIGURATION for aptX HD at
/// 48 kHz on seid 4 → OPEN → transport → START.
- (void)driveAptXHDToStreaming {
    [_session startWithCodec:HBCodecConfig.aptxHD sampleRateBit:0x10];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPDiscover);
    [_fake reply:HEX(@"12 01 04 08 08 08 0c 08 10 08")];
    [_fake reply:HEX(@"22 0c 01 00 07 06 00 00 ff ff 02 35")];
    [_fake reply:HEX(@"32 0c 01 00 07 08 00 02 c0 01 8c 84 e2 00 04 02 02 00")];
    [_fake reply:HEX(@"42 0c 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00")];   // LDAC: not asked for
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"50 0c 10"), @"LDAC skipped, next endpoint queried");
    [_fake reply:HEX(@"52 0c 01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00")];
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"60 03 10 04 01 00 07 0d 00 ff d7 00 00 00 24 00 12 00 00 00 00"));
    [_fake reply:HEX(@"62 03")];
    XCTAssertEqual(_session.state, HBSessionConfigured);
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"70 06 10"));
    [_fake reply:HEX(@"72 06")];
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"80 07 10"));
    [_fake reply:HEX(@"82 07")];
}

- (void)testSessionNegotiatesAptXHDWhenRequested {
    [self driveAptXHDToStreaming];
    XCTAssertEqual(_session.state, HBSessionStreaming);
    XCTAssertEqual(_session.transportFD, _providedFD);
    XCTAssertEqual(_session.negotiatedSampleRateBit, 0x10);
    XCTAssertEqualObjects(_session.negotiatedCodec, [HBCodecConfig aptxHDWithSampleRateBit:0x10 channelModeBit:0x02]);
    XCTAssertEqual(_session.discoveredLDACRates, 0x3c);
    XCTAssertEqual(_session.discoveredAptXHDRates, 0x30);
    XCTAssertEqual(_session.discoveredAptXHDChannelModes, 0x02);
    XCTAssertEqualObjects(_session.discoveredCapabilities, (@{ @"ldacRates": @0x3c, @"aptxHDRates": @0x30, @"aptxHDChannels": @0x02 }));
    XCTAssertEqualObjects(_recorder.states, (@[ @(HBSessionConnecting), @(HBSessionConfigured), @(HBSessionStreaming) ]));
}

- (void)testLDACSessionStillNegotiatesLDACAndReportsItsCodec {
    [self driveToStreaming];
    XCTAssertEqualObjects(_session.negotiatedCodec, [HBCodecConfig ldacWithSampleRateBit:0x10 channelModeBit:0x01]);
    XCTAssertEqualObjects(_session.discoveredCapabilities, (@{ @"ldacRates": @0x3c, @"aptxHDRates": @0, @"aptxHDChannels": @0 }));
}

- (void)testAptXHDRequestedButNotOfferedFails {
    [_session startWithCodec:HBCodecConfig.aptxHD sampleRateBit:0x10];
    [self replyDiscoverAndCaps:YES];                    // SBC, AAC, LDAC on seid 1-3: no aptX HD
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorNoHiResCodec);
    XCTAssertTrue([_recorder.lastError.localizedDescription containsString:@"aptX HD"]);
    XCTAssertEqual(_session.discoveredAptXHDRates, 0);
}

- (void)testAptXHDRateChangeClosesAndReopens {
    // aptX HD never uses RECONFIGURE (not assumed to work): the stream is closed and set up again at the new rate.
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array], *provided = [NSMutableArray array];
    HBFakeSignalingChannel *ch = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOn:ch provided:provided peers:peers];
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;
    [s startWithCodec:HBCodecConfig.aptxHD sampleRateBit:0x10];
    Answer(ch, 2, @"10 08");                                          // one free sink, seid 4: aptX HD
    Answer(ch, 2, @"01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00");
    Answer(ch, 2, @"");                                               // SET_CONFIGURATION
    Answer(ch, 2, @"");                                               // OPEN → transport #1 → START
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    NSUInteger sent = ch.sent.count;
    [s reconfigureWithSampleRateBit:0x04];                            // 96 kHz: aptX HD cannot, ignored
    XCTAssertFalse(s.reconfiguring);
    XCTAssertEqual(ch.sent.count, sent);

    [s reconfigureWithSampleRateBit:0x20];
    XCTAssertTrue(s.reconfiguring);
    XCTAssertEqual(s.state, HBSessionSuspended, @"the delegate pauses its sender");
    XCTAssertEqualObjects([ch.sent.lastObject subdataWithRange:NSMakeRange(1, 2)], HEX(@"08 10"), @"CLOSE, no SUSPEND");
    Answer(ch, 2, @"");
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPDiscover);
    Answer(ch, 2, @"10 08");
    Answer(ch, 2, @"01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00");
    NSData *conf = ch.sent.lastObject;
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(1, conf.length - 1)],
                          HEX(@"03 10 04 01 00 07 0d 00 ff d7 00 00 00 24 00 22 00 00 00 00"), @"44.1 kHz");
    Answer(ch, 2, @"");
    Answer(ch, 2, @"");                                               // OPEN → transport #2 → START
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    XCTAssertEqual(s.negotiatedSampleRateBit, 0x20);
    XCTAssertTrue(s.negotiatedCodec.isAptXHD);
    XCTAssertEqual(provided.count, 2u, @"a new transport");
    for (NSData *d in ch.sent) XCTAssertNotEqual(SignalOf(d), HBAVDTPReconfigure, @"no RECONFIGURE for aptX HD");
    XCTAssertNil(rec.lastError);
    XCTAssertEqualObjects(rec.states, (@[ @(HBSessionConnecting), @(HBSessionConfigured), @(HBSessionStreaming),
                                          @(HBSessionSuspended), @(HBSessionStreaming) ]));
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testReconfigureToTheSameRateDoesNothing {
    [self driveToStreaming];
    NSUInteger sent = _fake.sent.count;
    [_session reconfigureWithSampleRateBit:0x10];
    XCTAssertEqual(_fake.sent.count, sent);
    XCTAssertFalse(_session.reconfiguring);
}

/// A session on `ch` whose transport provider hands out a fresh socketpair end each time (peers kept in `peers`).
- (HBAVDTPSession *)sessionOn:(HBFakeSignalingChannel *)ch provided:(NSMutableArray<NSNumber *> *)provided
                        peers:(NSMutableArray<NSNumber *> *)peers {
    return [[HBAVDTPSession alloc] initWithSignalingChannel:ch transportProvider:^(void (^done)(int)) {
        int tv[2];
        socketpair(AF_UNIX, SOCK_STREAM, 0, tv);
        [peers addObject:@(tv[1])];
        [provided addObject:@(tv[0])];
        done(tv[0]);
    }];
}

- (void)testReconfigureRejectedFallsBackToReopen {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array], *provided = [NSMutableArray array];
    HBFakeSignalingChannel *ch = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOn:ch provided:provided peers:peers];
    __block int restored = 0;
    s.restoreHook = ^{ restored++; };
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;

    [s startWithSampleRateBit:0x10];
    [self negotiateUpToOpenOn:ch];
    Answer(ch, 2, @"");                                               // OPEN → transport #1 → START
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    int firstFD = s.transportFD;

    [s reconfigureWithSampleRateBit:0x04];
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPSuspend);
    Answer(ch, 2, @"");
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPReconfigure);
    Answer(ch, 3, @"07 29");                                          // RECONFIGURE rejected (codec, 0x29)
    XCTAssertEqualObjects([ch.sent.lastObject subdataWithRange:NSMakeRange(1, 2)], HEX(@"08 0c"), @"CLOSE");
    XCTAssertNotEqual(s.state, HBSessionFailed);
    Answer(ch, 2, @"");
    XCTAssertEqual(fcntl(firstFD, F_GETFD), -1, @"the old transport is closed after CLOSE");
    XCTAssertEqual(s.transportFD, -1);
    [self negotiateUpToOpenOn:ch];                                    // DISCOVER … SET_CONFIGURATION … OPEN
    NSData *conf = ch.sent[ch.sent.count - 2];
    XCTAssertEqual(SignalOf(conf), HBAVDTPSetConfiguration);
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(2, conf.length - 2)],
                          [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 ldacSampleRateBit:0x04 channelModeBit:0x01]);
    Answer(ch, 2, @"");                                               // OPEN → transport #2 → START
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPStart);
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    XCTAssertEqual(provided.count, 2u, @"a new transport from the helper");
    XCTAssertEqual(s.transportFD, provided.lastObject.intValue);
    XCTAssertEqual(s.negotiatedSampleRateBit, 0x04);
    XCTAssertFalse(s.reconfiguring);
    XCTAssertEqual(restored, 0, @"no takeover / restore on the way");
    XCTAssertFalse(s.tookOver);
    XCTAssertNil(rec.lastError);
    XCTAssertEqualObjects(rec.states, (@[ @(HBSessionConnecting), @(HBSessionConfigured), @(HBSessionStreaming),
                                          @(HBSessionSuspended), @(HBSessionStreaming) ]));
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testSuspendRejectedDuringReconfigureAlsoReopens {
    [self driveToStreaming];
    [_session reconfigureWithSampleRateBit:0x20];
    [_fake reply:HEX(@"83 09 0c 31")];                                // SUSPEND refused
    XCTAssertEqual(_session.state, HBSessionSuspended, @"the delegate still sees the pause");
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"90 08 0c"));
}

- (void)testRejectAfterReopenStartedFails {
    [self driveToStreaming];
    [_session reconfigureWithSampleRateBit:0x04];
    [_fake reply:HEX(@"82 09")];
    [_fake reply:HEX(@"93 05 07 29")];
    [_fake reply:HEX(@"a3 08 31")];                                   // CLOSE refused too
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorSinkRejected);
}

/// Streaming on `ch`, then a reconfigure to 96 kHz whose RECONFIGURE the sink rejects; CLOSE accepted, DISCOVER sent.
- (void)reconfigureUpToRediscoverOn:(HBFakeSignalingChannel *)ch session:(HBAVDTPSession *)s {
    [s startWithSampleRateBit:0x10];
    [self negotiateUpToOpenOn:ch];
    Answer(ch, 2, @"");
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    [s reconfigureWithSampleRateBit:0x04];
    Answer(ch, 2, @"");                                               // SUSPEND
    Answer(ch, 3, @"07 29");                                          // RECONFIGURE rejected
    Answer(ch, 2, @"");                                               // CLOSE
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPDiscover);
}

- (void)testReopenRediscoversWhileTheEndpointIsStillInUse {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array], *provided = [NSMutableArray array];
    HBFakeSignalingChannel *ch = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOn:ch provided:provided peers:peers];
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;
    [self reconfigureUpToRediscoverOn:ch session:s];
    NSUInteger sent = ch.sent.count;
    Answer(ch, 2, @"0e 08");                                          // seid 3 still in use
    XCTAssertEqual(ch.sent.count, sent, @"no GET_CAPABILITIES on a busy endpoint");
    XCTAssertNotEqual(s.state, HBSessionFailed);
    [self spinUntil:^BOOL { return ch.sent.count > sent; } timeout:2];
    [self negotiateUpToOpenOn:ch];                                    // second DISCOVER: free → … → OPEN
    Answer(ch, 2, @"");
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    XCTAssertEqual(s.negotiatedSampleRateBit, 0x04);
    XCTAssertEqual(provided.count, 2u);
    XCTAssertEqual(s.transportGeneration, 2u);
    XCTAssertNil(rec.lastError);
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testStopDuringReopenCloses {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array], *provided = [NSMutableArray array];
    HBFakeSignalingChannel *ch = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOn:ch provided:provided peers:peers];
    __block int restored = 0;
    s.restoreHook = ^{ restored++; };
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;
    [self reconfigureUpToRediscoverOn:ch session:s];
    [s stopAndRestoreSystemAudio];
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPClose);
    Answer(ch, 3, @"31");                                             // nothing open any more: refused, still done
    XCTAssertEqual(s.state, HBSessionClosed);
    XCTAssertEqual(s.transportFD, -1);
    XCTAssertFalse(s.reconfiguring);
    XCTAssertEqual(restored, 1);
    XCTAssertEqual(provided.count, 1u, @"no new transport");
    XCTAssertEqualObjects(rec.states.lastObject, @(HBSessionClosed));
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testSwitchCodecClosesAndRenegotiatesWithoutRestore {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array], *provided = [NSMutableArray array];
    HBFakeSignalingChannel *ch = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOn:ch provided:provided peers:peers];
    __block int restored = 0;
    s.restoreHook = ^{ restored++; };
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;
    [s startWithSampleRateBit:0x10];
    [self negotiateUpToOpenOn:ch];
    Answer(ch, 2, @"");                                               // OPEN → transport #1 → START
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    int firstFD = s.transportFD;

    [s switchToCodec:HBCodecConfig.aptxHD sampleRateBit:0x10];
    XCTAssertTrue(s.reconfiguring);
    XCTAssertEqual(s.state, HBSessionSuspended, @"the delegate pauses its sender");
    XCTAssertEqualObjects([ch.sent.lastObject subdataWithRange:NSMakeRange(1, 2)], HEX(@"08 0c"), @"CLOSE");
    Answer(ch, 2, @"");
    XCTAssertEqual(fcntl(firstFD, F_GETFD), -1, @"the LDAC transport is closed");
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPDiscover);
    Answer(ch, 2, @"0c 08 10 08");                                    // free sinks: seid 3 (LDAC), seid 4 (aptX HD)
    Answer(ch, 2, @"01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00");
    XCTAssertEqualObjects([ch.sent.lastObject subdataWithRange:NSMakeRange(1, 2)], HEX(@"0c 10"), @"LDAC skipped");
    Answer(ch, 2, @"01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00");
    NSData *conf = ch.sent.lastObject;
    XCTAssertEqual(SignalOf(conf), HBAVDTPSetConfiguration);
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(2, conf.length - 2)],
                          HEX(@"10 04 01 00 07 0d 00 ff d7 00 00 00 24 00 12 00 00 00 00"));
    Answer(ch, 2, @"");
    XCTAssertEqualObjects([ch.sent.lastObject subdataWithRange:NSMakeRange(1, 2)], HEX(@"06 10"), @"OPEN");
    Answer(ch, 2, @"");                                               // → transport #2 → START
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPStart);
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    XCTAssertTrue(s.negotiatedCodec.isAptXHD);
    XCTAssertEqual(s.negotiatedSampleRateBit, 0x10);
    XCTAssertFalse(s.reconfiguring);
    XCTAssertEqual(provided.count, 2u, @"a new transport from the helper");
    XCTAssertEqual(s.transportFD, provided.lastObject.intValue);
    XCTAssertEqual(restored, 0, @"the headphones never go back to macOS");
    XCTAssertNil(rec.lastError);
    XCTAssertEqualObjects(rec.states, (@[ @(HBSessionConnecting), @(HBSessionConfigured), @(HBSessionStreaming),
                                          @(HBSessionSuspended), @(HBSessionStreaming) ]));
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testSwitchToTheSameCodecIsARateReconfigure {
    [self driveToStreaming];
    [_session switchToCodec:HBCodecConfig.ldac sampleRateBit:0x04];
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"80 09 0c"), @"SUSPEND, then RECONFIGURE as for a rate change");
    [_fake reply:HEX(@"82 09")];
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPReconfigure);
}

- (void)testSwitchCodecOnlyFromStreaming {
    [_session switchToCodec:HBCodecConfig.aptxHD sampleRateBit:0x10];
    XCTAssertEqual(_fake.sent.count, 0u);
    XCTAssertFalse(_session.reconfiguring);
}

- (void)testSwitchCodecToAnUnsupportedRateIsIgnored {
    [self driveToStreaming];
    NSUInteger sent = _fake.sent.count;
    [_session switchToCodec:HBCodecConfig.aptxHD sampleRateBit:0x04];  // aptX HD has no 96 kHz
    XCTAssertEqual(_fake.sent.count, sent);
    XCTAssertFalse(_session.reconfiguring);
    XCTAssertEqual(_session.state, HBSessionStreaming);
}

- (void)testEveryFreeEndpointIsQueriedBeforeConfiguring {
    // LDAC on the first endpoint, aptX HD on the second: both are asked before SET_CONFIGURATION picks the LDAC one.
    [_session startWithSampleRateBit:0x10];
    [_fake reply:HEX(@"12 01 04 08 08 08")];                          // free sinks seid 1, 2
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"20 0c 04"));
    [_fake reply:HEX(@"22 0c 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00")];   // LDAC fits …
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"30 0c 08"), @"… but the next endpoint is still asked");
    XCTAssertFalse(_session.discoveryComplete);
    [_fake reply:HEX(@"32 0c 01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00")];
    XCTAssertTrue(_session.discoveryComplete);
    NSData *conf = _fake.sent.lastObject;
    XCTAssertEqual(SignalOf(conf), HBAVDTPSetConfiguration);
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(2, conf.length - 2)],
                          [HBAVDTP setConfigurationPayloadForSEID:1 intSEID:1 ldacSampleRateBit:0x10 channelModeBit:0x01],
                          @"configured on the first endpoint that fits");
    XCTAssertEqualObjects(_session.discoveredCapabilities, (@{ @"ldacRates": @0x3c, @"aptxHDRates": @0x30, @"aptxHDChannels": @0x02 }));
    [_fake reply:HEX(@"42 03")];
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"50 06 04"), @"OPEN on seid 1");
    [_fake reply:HEX(@"52 06")];
    [_fake reply:HEX(@"62 07")];
    XCTAssertEqual(_session.state, HBSessionStreaming);
    XCTAssertTrue(_session.discoveryComplete);
}

- (void)testReconfigureOnlyFromStreaming {
    [self driveToStreaming];
    [_fake reply:HEX(@"00 09 0c")];                                   // the sink suspended the stream
    NSUInteger sent = _fake.sent.count;
    [_session reconfigureWithSampleRateBit:0x04];
    XCTAssertEqual(_fake.sent.count, sent);
    XCTAssertFalse(_session.reconfiguring);
}

#pragma mark - The XM4's real six endpoints

/// DISCOVER answer of the WH-1000XM4: six free sink endpoints, seid 1–6.
static NSString *const kXM4Discover = @"04 08 08 08 0c 08 10 08 14 08 18 08";

/// The XM4's capabilities per seid: 1 SBC, 2 AAC, 3 LDAC, 4–6 SBC; each also lists media transport and content
/// protection (`04 02 02 00`).
static NSString *XM4Caps(uint8_t seid) {
    NSString *codec = seid == 2 ? @"07 08 00 02 c0 01 8c 84 e2 00"
                    : seid == 3 ? @"07 0a 00 ff 2d 01 00 00 aa 00 3c 07"
                                : @"07 06 00 00 3f ff 02 35";
    return [NSString stringWithFormat:@"01 00 %@ 04 02 02 00", codec];
}

static BOOL IsCapabilityQuery(NSData *d) {
    return SignalOf(d) == HBAVDTPGetAllCapabilities || SignalOf(d) == HBAVDTPGetCapabilities;
}

/// Plays the XM4 through a capability sweep: answers every query with its endpoint's capabilities, except the
/// seids in `reject` (both queries rejected, BAD_ACP_SEID 0x12) and `silent` (never answered: the test waits for the
/// session's deadline). Returns the queries as "<signal>:<seid>".
- (NSArray<NSString *> *)answerXM4SweepOn:(HBFakeSignalingChannel *)ch session:(HBAVDTPSession *)s
                                   reject:(NSSet<NSNumber *> *)reject silent:(NSSet<NSNumber *> *)silent {
    NSMutableArray<NSString *> *asked = [NSMutableArray array];
    for (int guard = 0; guard < 30 && IsCapabilityQuery(ch.sent.lastObject) && s.state != HBSessionFailed; guard++) {
        NSData *q = ch.sent.lastObject;
        uint8_t seid = ((const uint8_t *)q.bytes)[2] >> 2;
        [asked addObject:[NSString stringWithFormat:@"%d:%d", SignalOf(q), seid]];
        if ([silent containsObject:@(seid)]) {
            NSUInteger n = ch.sent.count;
            [self spinUntil:^BOOL { return ch.sent.count > n || s.state == HBSessionFailed; } timeout:2];
        } else if ([reject containsObject:@(seid)]) {
            Answer(ch, 3, @"12");
        } else {
            Answer(ch, 2, XM4Caps(seid));
        }
    }
    return asked;
}

- (void)testXM4SixEndpointSweepConfiguresTheLDACEndpoint {
    [_session startWithSampleRateBit:0x10];
    Answer(_fake, 2, kXM4Discover);
    NSArray *asked = [self answerXM4SweepOn:_fake session:_session reject:[NSSet set] silent:[NSSet set]];
    XCTAssertEqualObjects(asked, (@[ @"12:1", @"12:2", @"12:3", @"12:4", @"12:5", @"12:6" ]),
                          @"GET_ALL_CAPABILITIES on all six before configuring");
    XCTAssertTrue(_session.discoveryComplete);
    XCTAssertEqual(_session.discoveredSinkCount, 6u);
    NSData *conf = _fake.sent.lastObject;
    XCTAssertEqual(SignalOf(conf), HBAVDTPSetConfiguration);
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(2, conf.length - 2)],
                          [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 ldacSampleRateBit:0x10 channelModeBit:0x01],
                          @"seid 3, no Delay Reporting (the XM4 lists none)");
    Answer(_fake, 2, @"");
    XCTAssertEqualObjects([_fake.sent.lastObject subdataWithRange:NSMakeRange(1, 2)], HEX(@"06 0c"), @"OPEN seid 3");
    Answer(_fake, 2, @"");
    Answer(_fake, 2, @"");
    XCTAssertEqual(_session.state, HBSessionStreaming);
    XCTAssertEqualObjects(_session.discoveredCapabilities, (@{ @"ldacRates": @0x3c, @"aptxHDRates": @0, @"aptxHDChannels": @0 }));
}

- (void)testRejectedEndpointDuringTheSweepDoesNotFailTheStart {
    NSMutableArray<NSString *> *logged = [NSMutableArray array];
    _session.logHandler = ^(NSString *m) { [logged addObject:m]; };
    [_session startWithSampleRateBit:0x10];
    Answer(_fake, 2, kXM4Discover);
    NSArray *asked = [self answerXM4SweepOn:_fake session:_session reject:[NSSet setWithObject:@5] silent:[NSSet set]];
    XCTAssertEqualObjects(asked, (@[ @"12:1", @"12:2", @"12:3", @"12:4", @"12:5", @"2:5", @"12:6" ]),
                          @"seid 5 refuses GET_ALL_CAPABILITIES, then GET_CAPABILITIES; the sweep goes on");
    XCTAssertFalse(_session.discoveryComplete, @"seid 5 is unknown: not the headphones' whole offer");
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPSetConfiguration, @"the LDAC endpoint is still configured");
    XCTAssertEqual(((const uint8_t *)_fake.sent.lastObject.bytes)[2] >> 2, 3);
    Answer(_fake, 2, @"");
    Answer(_fake, 2, @"");
    Answer(_fake, 2, @"");
    XCTAssertEqual(_session.state, HBSessionStreaming);
    XCTAssertNil(_recorder.lastError);
    NSPredicate *unknown = [NSPredicate predicateWithFormat:@"SELF CONTAINS 'seid=5: capabilities unknown'"];
    XCTAssertEqual([logged filteredArrayUsingPredicate:unknown].count, 1u);
}

- (void)testUnansweredEndpointDuringTheSweepIsSkipped {
    _session.transactionTimeout = 0.05;
    [_session startWithSampleRateBit:0x10];
    Answer(_fake, 2, kXM4Discover);
    NSArray *asked = [self answerXM4SweepOn:_fake session:_session reject:[NSSet set] silent:[NSSet setWithObject:@1]];
    XCTAssertEqualObjects(asked, (@[ @"12:1", @"2:1", @"2:2", @"2:3", @"2:4", @"2:5", @"2:6" ]),
                          @"no answer to either query: skipped; GET_CAPABILITIES only from then on");
    XCTAssertFalse(_session.discoveryComplete);
    XCTAssertEqual(SignalOf(_fake.sent.lastObject), HBAVDTPSetConfiguration);
    XCTAssertNotEqual(_session.state, HBSessionFailed);
}

- (void)testSweepWithoutAFitAfterATimeoutFailsAsATimeout {
    _session.transactionTimeout = 0.05;
    [_session startWithCodec:HBCodecConfig.aptxHD sampleRateBit:0x10];
    Answer(_fake, 2, kXM4Discover);
    [self answerXM4SweepOn:_fake session:_session reject:[NSSet set] silent:[NSSet setWithObject:@4]];
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorTimeout, @"not a 'no aptX HD' verdict: seid 4 never answered");
    XCTAssertFalse(_session.discoveryComplete);
}

- (void)testXM4ReopenSweepsAllSixEndpointsAgain {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array], *provided = [NSMutableArray array];
    HBFakeSignalingChannel *ch = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOn:ch provided:provided peers:peers];
    HBSessionRecorder *rec = [HBSessionRecorder new];
    s.delegate = rec;
    [s startWithSampleRateBit:0x10];
    Answer(ch, 2, kXM4Discover);
    [self answerXM4SweepOn:ch session:s reject:[NSSet set] silent:[NSSet set]];
    Answer(ch, 2, @"");                                               // SET_CONFIGURATION seid 3
    Answer(ch, 2, @"");                                               // OPEN → transport #1 → START
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);

    [s reconfigureWithSampleRateBit:0x04];
    Answer(ch, 2, @"");                                               // SUSPEND
    Answer(ch, 3, @"07 29");                                          // RECONFIGURE rejected → CLOSE
    Answer(ch, 2, @"");
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPDiscover);
    Answer(ch, 2, kXM4Discover);
    XCTAssertFalse(s.discoveryComplete, @"a new sweep");
    NSArray *asked = [self answerXM4SweepOn:ch session:s reject:[NSSet set] silent:[NSSet set]];
    XCTAssertEqual(asked.count, 6u);
    XCTAssertTrue(s.discoveryComplete);
    NSData *conf = ch.sent.lastObject;
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(2, conf.length - 2)],
                          [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 ldacSampleRateBit:0x04 channelModeBit:0x01]);
    Answer(ch, 2, @"");
    Answer(ch, 2, @"");                                               // OPEN → transport #2 → START
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    XCTAssertEqual(s.negotiatedSampleRateBit, 0x04);
    XCTAssertEqual(provided.count, 2u);
    XCTAssertNil(rec.lastError);
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

#pragma mark - Delay Reporting negotiation

- (void)testGetAllCapabilitiesRefusedFallsBackToGetCapabilities {
    [_session startWithSampleRateBit:0x10];
    [_fake reply:HEX(@"12 01 0c 08")];                                // one free sink, seid 3
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"20 0c 0c"), @"GET_ALL_CAPABILITIES first");
    [_fake reply:HEX(@"21 0c")];                                      // general reject (AVDTP < 1.3)
    XCTAssertEqualObjects(_fake.sent.lastObject, HEX(@"30 02 0c"), @"then GET_CAPABILITIES for that endpoint");
    [_fake reply:HEX(@"32 02 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 08 00")];   // category 8 from GET_CAPABILITIES
    XCTAssertTrue(_session.discoveryComplete);
    NSData *conf = _fake.sent.lastObject;
    HBCodecConfig *ldac = [HBCodecConfig ldacWithSampleRateBit:0x10 channelModeBit:0x01];
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(2, conf.length - 2)],
                          [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:ldac delayReporting:YES]);
}

- (void)testDelayReportingFromGetAllCapabilitiesIsConfigured {
    [_session startWithSampleRateBit:0x10];
    [_fake reply:HEX(@"12 01 0c 08")];
    [_fake reply:HEX(@"22 0c 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 08 00")];
    NSData *conf = _fake.sent.lastObject;
    XCTAssertEqual(SignalOf(conf), HBAVDTPSetConfiguration);
    XCTAssertEqualObjects([conf subdataWithRange:NSMakeRange(conf.length - 2, 2)], HEX(@"08 00"));
    [_fake reply:HEX(@"32 03")];
    XCTAssertTrue(_session.delayReportingConfigured);
}

- (void)testSetConfigurationWithDelayReportingRejectedIsRetriedWithout {
    [_session startWithSampleRateBit:0x10];
    [_fake reply:HEX(@"12 01 0c 08")];
    [_fake reply:HEX(@"22 0c 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 08 00")];
    HBCodecConfig *ldac = [HBCodecConfig ldacWithSampleRateBit:0x10 channelModeBit:0x01];
    XCTAssertEqualObjects([_fake.sent.lastObject subdataWithRange:NSMakeRange(2, _fake.sent.lastObject.length - 2)],
                          [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:ldac delayReporting:YES]);
    [_fake reply:HEX(@"33 03 08 29")];                                // refused (category 8, UNSUPPORTED_CONFIGURATION)
    XCTAssertNotEqual(_session.state, HBSessionFailed, @"no failure: the test init cannot restart the negotiation");
    NSData *again = _fake.sent.lastObject;
    XCTAssertEqual(SignalOf(again), HBAVDTPSetConfiguration);
    XCTAssertEqualObjects([again subdataWithRange:NSMakeRange(2, again.length - 2)],
                          [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:ldac delayReporting:NO],
                          @"once more without Delay Reporting");
    [_fake reply:HEX(@"43 03 31")];                                   // refused again: the usual handling (fail here)
    XCTAssertEqual(_session.state, HBSessionFailed);
    XCTAssertEqual(_recorder.lastError.code, HBErrorSinkRejected);
}

- (void)testSetConfigurationWithoutDelayReportingRejectedIsNotRetriedThatWay {
    [_session startWithSampleRateBit:0x10];
    [self replyDiscoverAndCaps:YES];                                  // the XM4: no Delay Reporting
    [_fake reply:HEX(@"53 03 31")];
    XCTAssertEqual(_session.state, HBSessionFailed);
}

#pragma mark - START delay: first transport only

- (void)testStartDelayAppliesOnlyToTheFirstTransport {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array], *provided = [NSMutableArray array];
    HBFakeSignalingChannel *ch = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOn:ch provided:provided peers:peers];
    s.startDelayAfterTakeover = 0.2;
    [s setValue:@YES forKey:@"tookOver"];
    s.restoreHook = ^{};
    [s startWithSampleRateBit:0x10];
    [self negotiateUpToOpenOn:ch];
    Answer(ch, 2, @"");                                               // OPEN → transport #1: START waits
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPOpen);
    [self spinUntil:^BOOL { return SignalOf(ch.sent.lastObject) == HBAVDTPStart; } timeout:2];
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);

    [s switchToCodec:HBCodecConfig.aptxHD sampleRateBit:0x10];        // CLOSE and reopen on the same link
    Answer(ch, 2, @"");                                               // CLOSE
    Answer(ch, 2, @"10 08");
    Answer(ch, 2, @"01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00");
    Answer(ch, 2, @"");                                               // SET_CONFIGURATION
    Answer(ch, 2, @"");                                               // OPEN → transport #2
    XCTAssertEqual(SignalOf(ch.sent.lastObject), HBAVDTPStart, @"START at once on a reopen");
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    XCTAssertEqual(provided.count, 2u);
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

#pragma mark - Transport MTU

- (void)testTransportMTUComesWithTheTransport {
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array];
    HBFakeSignalingChannel *ch = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [[HBAVDTPSession alloc] initWithSignalingChannel:ch mtuTransportProvider:^(void (^done)(int, uint16_t)) {
        int tv[2];
        socketpair(AF_UNIX, SOCK_STREAM, 0, tv);
        [peers addObject:@(tv[1])];
        done(tv[0], 672);
    }];
    XCTAssertEqual(s.transportMTU, 0);
    [s startWithSampleRateBit:0x10];
    [self negotiateUpToOpenOn:ch];
    Answer(ch, 2, @"");
    Answer(ch, 2, @"");
    XCTAssertEqual(s.state, HBSessionStreaming);
    XCTAssertEqual(s.transportMTU, 672);
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testSinkThatIgnoresGetAllCapabilitiesCostsOneTimeout {
    // A sink older than AVDTP 1.3 drops 0x0c silently but answers GET_CAPABILITIES.
    _session.transactionTimeout = 0.05;
    NSMutableArray<NSString *> *logged = [NSMutableArray array];
    _session.logHandler = ^(NSString *m) { [logged addObject:m]; };
    [_session startWithSampleRateBit:0x10];
    Answer(_fake, 2, kXM4Discover);
    NSMutableArray<NSString *> *asked = [NSMutableArray array];
    for (int guard = 0; guard < 30 && IsCapabilityQuery(_fake.sent.lastObject) && _session.state != HBSessionFailed; guard++) {
        NSData *q = _fake.sent.lastObject;
        uint8_t seid = ((const uint8_t *)q.bytes)[2] >> 2;
        [asked addObject:[NSString stringWithFormat:@"%d:%d", SignalOf(q), seid]];
        if (SignalOf(q) == HBAVDTPGetAllCapabilities) {
            NSUInteger n = _fake.sent.count;
            [self spinUntil:^BOOL { return self->_fake.sent.count > n; } timeout:2];
        } else {
            Answer(_fake, 2, XM4Caps(seid));
        }
    }
    XCTAssertEqualObjects(asked, (@[ @"12:1", @"2:1", @"2:2", @"2:3", @"2:4", @"2:5", @"2:6" ]),
                          @"one GET_ALL_CAPABILITIES timeout, GET_CAPABILITIES for the rest");
    NSPredicate *timeouts = [NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'no answer to signal'"];
    XCTAssertEqual([logged filteredArrayUsingPredicate:timeouts].count, 1u, @"exactly one timeout");
    XCTAssertTrue(_session.discoveryComplete, @"every endpoint answered GET_CAPABILITIES");
    NSData *conf = _fake.sent.lastObject;
    XCTAssertEqual(SignalOf(conf), HBAVDTPSetConfiguration);
    XCTAssertEqual(((const uint8_t *)conf.bytes)[2] >> 2, 3, @"SET_CONFIGURATION on seid 3");
    Answer(_fake, 2, @"");
    Answer(_fake, 2, @"");
    Answer(_fake, 2, @"");
    XCTAssertEqual(_session.state, HBSessionStreaming);
}

- (void)testBadStateRejectKeepsDelayReportingForTheNegotiationRetry {
    // BAD_STATE (bluetoothd's race) is not about Delay Reporting: the negotiation restarts with `08 00` kept.
    NSMutableArray<NSNumber *> *peers = [NSMutableArray array];
    HBFakeSignalingChannel *first = [self newFakeChannelKeepingPeerIn:peers];
    HBFakeSignalingChannel *second = [self newFakeChannelKeepingPeerIn:peers];
    HBAVDTPSession *s = [self sessionOpeningChannels:@[ first, second ] opens:NULL];
    HBCodecConfig *ldac = [HBCodecConfig ldacWithSampleRateBit:0x10 channelModeBit:0x01];
    NSData *withDR = [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:ldac delayReporting:YES];
    [s startWithSampleRateBit:0x10];
    Answer(first, 2, @"0c 08");
    Answer(first, 2, @"01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 08 00");
    XCTAssertEqualObjects([first.sent.lastObject subdataWithRange:NSMakeRange(2, first.sent.lastObject.length - 2)], withDR);
    Answer(first, 3, @"00 31");                                       // BAD_STATE
    XCTAssertEqual(SignalOf(first.sent.lastObject), HBAVDTPAbort, @"the usual negotiation retry, no resend without 08 00");
    [self spinUntil:^BOOL { return second.sent.count > 0; } timeout:2];
    Answer(second, 2, @"0c 08");
    Answer(second, 2, @"01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 08 00");
    XCTAssertEqualObjects([second.sent.lastObject subdataWithRange:NSMakeRange(2, second.sent.lastObject.length - 2)],
                          withDR, @"Delay Reporting kept on the retry");
    s = nil;
    for (NSNumber *fd in peers) close(fd.intValue);
}

- (void)testUnsupportedConfigurationWithoutCategoryStillDropsDelayReporting {
    [_session startWithSampleRateBit:0x10];
    [_fake reply:HEX(@"12 01 0c 08")];
    [_fake reply:HEX(@"22 0c 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 08 00")];
    [_fake reply:HEX(@"33 03 07 29")];                                // 0x29 UNSUPPORTED_CONFIGURATION
    NSData *again = _fake.sent.lastObject;
    XCTAssertEqual(SignalOf(again), HBAVDTPSetConfiguration);
    XCTAssertNotEqualObjects([again subdataWithRange:NSMakeRange(again.length - 2, 2)], HEX(@"08 00"));
}

@end
