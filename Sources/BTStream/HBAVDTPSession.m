#import "BTStream.h"
#include <os/log.h>
#include <unistd.h>

@interface HBAVDTPSession () <HBL2CAPChannelDelegate>
@end

NSErrorDomain const HBErrorDomain = @"HBErrorDomain";

// os_log rather than NSLog: visible in Console / `log stream --predicate 'subsystem == "HiResBuddy"'`, quiet in tests.
static os_log_t HBLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("HiResBuddy", "avdtp"); });
    return log;
}
#define HBLOG(fmt, ...) os_log(HBLog(), "%{public}@", [NSString stringWithFormat:fmt, ##__VA_ARGS__])
/// Instance-side logging: os_log plus the session's logHandler.
#define SLOG(fmt, ...) [self log:[NSString stringWithFormat:fmt, ##__VA_ARGS__]]

static const uint16_t kAVDTPPSM = 0x19;
static const uint8_t kIntSEID = 1;
static const uint8_t kMsgCommand = 0, kMsgAccept = 2;
static const int64_t kTakeoverDelay = 1000 * NSEC_PER_MSEC;   // first signaling attempt after dropping the link
static const NSTimeInterval kConnectPollInterval = 0.2;        // while paging: how often isConnected is checked
static const NSTimeInterval kConnectTimeout = 10.0;            // paging deadline per attempt
static const int64_t kReconnectDelay = 1500 * NSEC_PER_MSEC;
static const NSTimeInterval kStopStepTimeout = 1.0;
static const int64_t kRediscoverDelay = 500 * NSEC_PER_MSEC;   // reopen fallback: sink still lists the endpoint in use
static const int kMaxRediscovers = 3;

static const int kLinkDownChecks = 75;                        // 15 s of 200 ms checks for the ACL to drop
static const int kReconnectPages = 3;                         // pages for system audio, including the first
static int sReconnectPagesLeft;                               // main thread only

/// Sessions waiting for their own page, by device address (weak values): openConnection: targets the class object
/// (it outlives any session), and +connectionComplete:status: forwards to the session if it is still around.
static NSMapTable<NSString *, HBAVDTPSession *> *HBPagingSessions(void) {
    static NSMapTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSMapTable strongToWeakObjectsMapTable]; });
    return table;
}

/// Main queue: waits (up to `checksLeft` × 200 ms) for the baseband link to drop, then pages the device again
/// kReconnectDelay later. The class object is the async target: it outlives any session.
static void HBReconnectWhenDown(IOBluetoothDevice *dev, int checksLeft) {
    if (dev.isConnected && checksLeft > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            HBReconnectWhenDown(dev, checksLeft - 1);
        });
        return;
    }
    HBLOG(@"restore: link %@, reconnecting", dev.isConnected ? @"still up after 15 s" : @"down");
    sReconnectPagesLeft = kReconnectPages - 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kReconnectDelay), dispatch_get_main_queue(), ^{
        [dev openConnection:HBAVDTPSession.class];
    });
}

@implementation HBAVDTPSession {
    IOBluetoothDevice *_dev;                    // nil for the test init
    HBTransportHelperClient *_helper;
    void (^_transportProvider)(void (^)(int fd, uint16_t mtu));
    void (^_signalingOpener)(void (^)(HBL2CAPChannel *ch, NSInteger code));   // openPSM stand-in (test init)
    HBL2CAPChannel *_sig;
    uint8_t _label;
    uint8_t _sfBit;
    HBCodecConfig *_codec;                      // the codec asked for, at _sfBit
    NSMutableArray<HBAVDTPEndpoint *> *_sinks;  // free sink endpoints still to query
    uint8_t _acp;                               // the sink's seid for our codec (the one queried, while querying)
    uint8_t _fitSEID;                           // first queried endpoint that offers our codec; 0 = none yet
    BOOL _fitDelayReporting;                    // that endpoint offers Delay Reporting
    BOOL _requestedDelayReporting;              // the SET_CONFIGURATION in flight includes it
    BOOL _discoveryComplete;                    // every free sink of the last DISCOVER answered GET_CAPABILITIES
    BOOL _sweepIncomplete;                      // an endpoint of this sweep rejected or ignored both capability queries
    BOOL _sweepTimedOut;                        // ... at least one by not answering in time
    BOOL _sinkIgnoresGetAll;                    // GET_ALL_CAPABILITIES went unanswered once: GET_CAPABILITIES only
    BOOL _startDelayDone;                       // startDelayAfterTakeover was spent (first transport only)
    HBAVDTPSignal _pending;                     // command we wait a response for; 0 = none
    uint8_t _pendingLabel;
    NSUInteger _txToken;                        // bumped per response/timeout: stale transaction deadlines bail out
    int _openAttempts;                          // signaling open attempts made so far (this negotiation)
    int _negotiationRetries;                    // negotiations restarted after a setup reject
    NSUInteger _attemptToken;                   // bumped when an attempt ends: stale callbacks/deadlines bail out
    NSUInteger _pagingToken;                    // attempt waiting for the baseband connection; 0 = none
    NSUInteger _epoch;                          // bumped on stop/failure: stale timers and callbacks bail out
    BOOL _stopping;
    BOOL _tookOver;                             // we dropped macOS's link: failure must give A2DP back too
    BOOL _restored;                             // restoreHook runs at most once
    BOOL _reconfiguring;                        // reconfigureWithSampleRateBit: in progress
    BOOL _reopening;                            // ... on its CLOSE + renegotiation fallback
    int _rediscovers;                           // DISCOVER retries on the fallback (endpoint still in use)
}

- (instancetype)initWithDevice:(IOBluetoothDevice *)dev helper:(HBTransportHelperClient *)helper {
    if (!(self = [super init])) return nil;
    _dev = dev;
    _helper = helper;
    _transportFD = -1;
    _transactionTimeout = 5.0;
    _signalingOpenTimeout = 3.0;
    _openRetryInterval = 1.0;
    _maxOpenAttempts = 10;
    _negotiationRetryInterval = 2.0;
    _maxNegotiationRetries = 3;
    _privateAPIPreflight = ^BOOL { return [HBL2CAPChannel privateAPIAvailableForDevice:dev]; };
    __weak IOBluetoothDevice *weakDev = dev;
    _linkProbe = ^BOOL { return weakDev.isConnected; };
    NSString *addr = dev.addressString;
    _transportProvider = ^(void (^done)(int, uint16_t)) {
        [helper openTransportForAddress:addr psm:kAVDTPPSM mtuCompletion:^(int fd, uint16_t mtu, NSInteger code) {
            if (fd < 0) HBLOG(@"transport helper failed, code %ld", (long)code);
            done(fd, mtu);
        }];
    };
    _restoreHook = ^{
        // Dropping and re-paging the link makes bluetoothd set its own A2DP up again. closeConnection blocks,
        // so it runs off the main queue. It can return seconds before the ACL is actually gone (6.5 s seen on the
        // XM4), and openConnection: on a link that is still up is a no-op — so page only once it is down.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [dev closeConnection];
            dispatch_async(dispatch_get_main_queue(), ^{ HBReconnectWhenDown(dev, kLinkDownChecks); });
        });
    };
    return self;
}

- (instancetype)initWithSignalingChannel:(nullable HBL2CAPChannel *)sig transportProvider:(void (^)(void (^)(int)))provider {
    if (!(self = [super init])) return nil;
    void (^fdOnly)(void (^)(int)) = [provider copy];
    [self setUpTestSessionOn:sig provider:^(void (^done)(int, uint16_t)) { fdOnly(^(int fd) { done(fd, 0); }); }];
    return self;
}

- (instancetype)initWithSignalingChannel:(nullable HBL2CAPChannel *)sig
                    mtuTransportProvider:(void (^)(void (^)(int, uint16_t)))provider {
    if (!(self = [super init])) return nil;
    [self setUpTestSessionOn:sig provider:provider];
    return self;
}

/// Shared by the test inits (not one init calling the other: a Swift subclass overriding only one would trap).
- (void)setUpTestSessionOn:(HBL2CAPChannel *)sig provider:(void (^)(void (^)(int, uint16_t)))provider {
    _transportFD = -1;
    _transactionTimeout = 5.0;
    _signalingOpenTimeout = 3.0;
    _openRetryInterval = 1.0;
    _maxOpenAttempts = 10;
    _negotiationRetryInterval = 2.0;
    _maxNegotiationRetries = 3;
    _transportProvider = [provider copy];
    [self adoptSignaling:sig];
}

- (instancetype)initWithSignalingOpener:(void (^)(void (^)(HBL2CAPChannel *, NSInteger)))opener
                      transportProvider:(void (^)(void (^)(int)))provider {
    if (!(self = [self initWithSignalingChannel:nil transportProvider:provider])) return nil;
    _signalingOpener = [opener copy];
    return self;
}

- (void)log:(NSString *)msg {
    os_log(HBLog(), "%{public}@", msg);
    if (self.logHandler) self.logHandler(msg);
}

- (void)dealloc {
    _sig.delegate = nil;
    [_sig close];
    if (_transportFD >= 0) close(_transportFD);
    [_helper terminate];
}

// Target for every asynchronous openConnection: (a class object outlives any session): a session's own page while
// it is still around and waiting for it, else the restore hook's reconnect.
+ (void)connectionComplete:(IOBluetoothDevice *)dev status:(IOReturn)status {
    NSString *addr = dev.addressString;
    HBAVDTPSession *waiting = addr ? [HBPagingSessions() objectForKey:addr] : nil;
    if (waiting && waiting->_pagingToken) {
        [waiting basebandConnected:dev status:status];
        return;
    }
    HBLOG(@"reconnect for system audio: status 0x%x", status);
    // Right after a stream the XM4 sometimes refuses the first page (status 0xa after ~15 s): page again.
    if (status != kIOReturnSuccess && sReconnectPagesLeft > 0) {
        sReconnectPagesLeft--;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kReconnectDelay), dispatch_get_main_queue(), ^{
            [dev openConnection:HBAVDTPSession.class];
        });
    }
}

#pragma mark - State

- (void)setState:(HBSessionState)state error:(NSError *)err {
    [self setState:state error:err then:nil];
}

/// Delegate first, then `after` — so the transport fd stays valid until the callback has returned.
- (void)setState:(HBSessionState)state error:(NSError *)err then:(void (^)(void))after {
    if (_state == state && !err) { if (after) after(); return; }
    _state = state;
    void (^notify)(void) = ^{
        [self.delegate session:self didChangeState:state error:err];
        if (after) after();
    };
    if (NSThread.isMainThread) notify(); else dispatch_async(dispatch_get_main_queue(), notify);
}

/// Stops all activity except the transport fd, which `finishWithState:` closes after notifying.
- (void)shutDown {
    _epoch++;
    _txToken++;
    _pending = 0;
    _reconfiguring = NO;
    _reopening = NO;
    _sig.delegate = nil;
    [_sig close];
    _sig = nil;
    [_helper terminate];
    [self endPaging];
}

/// The attempt no longer waits for its page: later completions go to the restore logic.
- (void)endPaging {
    _pagingToken = 0;
    NSString *addr = _dev.addressString;
    if (addr && [HBPagingSessions() objectForKey:addr] == self) [HBPagingSessions() removeObjectForKey:addr];
}

- (BOOL)linkIsUp { return self.linkProbe ? self.linkProbe() : YES; }

- (BOOL)restoredSystemAudio { return _restored; }

- (void)runRestoreHookOnce {
    if (_restored) return;
    _restored = YES;
    if (self.restoreHook) self.restoreHook();
}

/// Closed or Failed: restore (when asked), tell the delegate, then close the transport fd.
- (void)finishWithState:(HBSessionState)state error:(NSError *)err restore:(BOOL)restore {
    [self shutDown];
    _stopping = NO;
    if (restore) [self runRestoreHookOnce];
    __weak HBAVDTPSession *weakSelf = self;
    [self setState:state error:err then:^{
        HBAVDTPSession *me = weakSelf;
        if (me && me->_transportFD >= 0) close(me->_transportFD);
        if (me) me->_transportFD = -1;
    }];
}

- (void)failWithCode:(HBSessionError)code message:(NSString *)msg {
    if (self.isFinished) return;
    SLOG(@"failed: %@", msg);
    BOOL restore = _tookOver;
    if (restore && code == HBErrorSinkDisconnected && !self.linkIsUp) {
        // The headphones left on their own: dropping or paging the link would only drag them back.
        SLOG(@"link already down: not restoring");
        restore = NO;
    }
    [self finishWithState:HBSessionFailed
                    error:[NSError errorWithDomain:HBErrorDomain code:code userInfo:@{ NSLocalizedDescriptionKey: msg }]
                  restore:restore];
}

- (BOOL)isFinished { return _state == HBSessionClosed || _state == HBSessionFailed; }

#pragma mark - Signaling

/// Sends a command and arms its deadline (transactionTimeout; 1 s while stopping). NO if the write failed.
- (BOOL)send:(HBAVDTPSignal)sig payload:(NSData *)payload {
    _label = (_label + 1) & 0x0f;
    _pending = sig;
    _pendingLabel = _label;
    if (![_sig write:[HBAVDTP command:sig label:_label payload:payload]]) return NO;
    NSUInteger token = ++_txToken;
    NSTimeInterval timeout = _stopping ? kStopStepTimeout : self.transactionTimeout;
    __weak HBAVDTPSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        HBAVDTPSession *me = weakSelf;
        if (me && me->_txToken == token) [me transactionTimedOut:sig];
    });
    return YES;
}

/// Setup/suspend/resume send: a failed write means the link is gone.
- (void)sendOrFail:(HBAVDTPSignal)sig payload:(NSData *)payload {
    if (![self send:sig payload:payload])
        [self failWithCode:HBErrorSinkDisconnected message:[NSString stringWithFormat:@"cannot send signal %d", sig]];
}

- (void)transactionTimedOut:(HBAVDTPSignal)sig {
    SLOG(@"no answer to signal %d", sig);
    if (_stopping) { [self stopStepDone]; return; }
    if (sig == HBAVDTPGetAllCapabilities || sig == HBAVDTPGetCapabilities) {
        _pending = 0;
        [self capabilityQueryFailed:sig reason:@"not answered in time" timedOut:YES];
        return;
    }
    [self failWithCode:HBErrorTimeout message:[NSString stringWithFormat:@"sink did not answer signal %d", sig]];
}

- (NSData *)acpPayload {
    uint8_t p = (uint8_t)(_acp << 2);
    return [NSData dataWithBytes:&p length:1];
}

- (void)adoptSignaling:(HBL2CAPChannel *)ch {
    _sig = ch;
    _sig.delegate = self;
}

#pragma mark - Start

- (void)startWithSampleRateBit:(uint8_t)sfBit {
    [self startWithCodec:HBCodecConfig.ldac sampleRateBit:sfBit];
}

- (void)startWithCodec:(HBCodecConfig *)codec sampleRateBit:(uint8_t)sfBit {
    if (_state != HBSessionIdle) { SLOG(@"start ignored in state %ld", (long)_state); return; }
    _sfBit = sfBit;
    _codec = [codec configWithSampleRateBit:sfBit];
    SLOG(@"start: %@", _codec);
    NSUInteger epoch = _epoch;
    [self setState:HBSessionConnecting error:nil];
    if (_epoch != epoch) return;                                // the delegate stopped us
    // Before anything touches the link: without these pieces a takeover could not be undone by a stream.
    if (self.privateAPIPreflight && !self.privateAPIPreflight()) {
        [self failWithCode:HBErrorPrivateAPIUnavailable
                   message:@"private Bluetooth API (CBClassicPeer / CBL2CAPChannel) unavailable on this macOS"];
        return;
    }
    if (_sig) { [self sendOrFail:HBAVDTPDiscover payload:nil]; return; }
    if (!_dev.isConnected) { [self openSignalingAttempt]; return; }
    // The sink holds one AVDTP session and macOS owns it: drop the baseband link and ask for the channel early,
    // after bluetoothd has torn down its A2DP channels but (ideally) before the ACL goes — our channel then keeps
    // the link up. If the ACL drops anyway, the attempt loop pages the device again.
    SLOG(@"taking over: dropping the baseband link");
    _tookOver = YES;
    [_dev closeConnection];
    [self after:kTakeoverDelay do:^(HBAVDTPSession *me) { [me openSignalingAttempt]; }];
}

/// Runs `block` on the main queue after `delay` unless the session was stopped/failed or released meanwhile.
- (void)after:(int64_t)delay do:(void (^)(HBAVDTPSession *me))block {
    NSUInteger epoch = _epoch;
    __weak HBAVDTPSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(), ^{
        HBAVDTPSession *me = weakSelf;
        if (me && me->_epoch == epoch) block(me);
    });
}

- (int64_t)nanoseconds:(NSTimeInterval)t { return (int64_t)(t * NSEC_PER_SEC); }

/// One attempt: page the device if its baseband link is down, then open the signaling PSM. Every attempt ends in
/// exactly one of signalingOpened:, or attemptFailed: (open error, open deadline, paging failure/deadline).
- (void)openSignalingAttempt {
    if (self.isFinished) return;
    _openAttempts++;
    NSUInteger token = ++_attemptToken;
    if (_dev && !_dev.isConnected) {
        SLOG(@"signaling attempt %d/%ld: device not connected, paging", _openAttempts, (long)self.maxOpenAttempts);
        _pagingToken = token;
        NSString *addr = _dev.addressString;
        if (addr) [HBPagingSessions() setObject:self forKey:addr];
        IOReturn rc = [_dev openConnection:HBAVDTPSession.class];
        if (rc != kIOReturnSuccess) SLOG(@"openConnection returned 0x%x", rc);
        [self pollConnectedForAttempt:token deadline:[NSDate dateWithTimeIntervalSinceNow:kConnectTimeout]];
        return;
    }
    SLOG(@"signaling attempt %d/%ld: opening PSM 0x19", _openAttempts, (long)self.maxOpenAttempts);
    [self openPSMForAttempt:token];
}

- (void)pollConnectedForAttempt:(NSUInteger)token deadline:(NSDate *)deadline {
    [self after:[self nanoseconds:kConnectPollInterval] do:^(HBAVDTPSession *me) {
        if (me->_pagingToken != token || me->_attemptToken != token) return;   // connectionComplete got there first
        if (me->_dev.isConnected) {
            [me endPaging];
            [me openPSMForAttempt:token];
        } else if (deadline.timeIntervalSinceNow <= 0) {
            [me endPaging];
            [me attemptFailed:token reason:@"paging timed out"];
        } else {
            [me pollConnectedForAttempt:token deadline:deadline];
        }
    }];
}

/// Forwarded by +connectionComplete:status: (the openConnection: target). Main thread.
- (void)basebandConnected:(IOBluetoothDevice *)dev status:(IOReturn)status {
    SLOG(@"baseband connect: status 0x%x", status);
    NSUInteger token = _pagingToken;
    [self endPaging];
    if (!token || token != _attemptToken || _stopping || self.isFinished) return;
    if (status == kIOReturnSuccess) [self openPSMForAttempt:token];
    else [self attemptFailed:token reason:[NSString stringWithFormat:@"paging failed (0x%x)", status]];
}

- (void)openPSMForAttempt:(NSUInteger)token {
    NSUInteger epoch = _epoch;
    __weak HBAVDTPSession *weakSelf = self;
    void (^done)(HBL2CAPChannel *, NSInteger) = ^(HBL2CAPChannel *ch, NSInteger code) {
        HBAVDTPSession *me = weakSelf;
        if (!me || me->_epoch != epoch || me->_attemptToken != token) {   // stopped, or this attempt timed out
            [ch close];
            return;
        }
        me->_attemptToken++;
        if (ch) [me signalingOpened:ch];
        else [me attemptFailed:0 reason:[NSString stringWithFormat:@"open failed (code %ld)", (long)code]];
    };
    if (_signalingOpener) _signalingOpener(done);
    else [HBL2CAPChannel openPSM:kAVDTPPSM onDevice:_dev completion:done];
    [self after:[self nanoseconds:self.signalingOpenTimeout] do:^(HBAVDTPSession *me) {
        if (me->_attemptToken == token) [me attemptFailed:token reason:@"open did not complete in time"];
    }];
}

/// `token` 0: the caller already ended the attempt.
- (void)attemptFailed:(NSUInteger)token reason:(NSString *)reason {
    if (token) {
        if (_attemptToken != token) return;
        _attemptToken++;
    }
    if (_openAttempts < self.maxOpenAttempts) {
        SLOG(@"signaling attempt %d: %@, retrying in %.1f s", _openAttempts, reason, self.openRetryInterval);
        [self after:[self nanoseconds:self.openRetryInterval] do:^(HBAVDTPSession *me) { [me openSignalingAttempt]; }];
    } else {
        [self failWithCode:HBErrorChannelOpenFailed
                   message:[NSString stringWithFormat:@"signaling channel open failed after %d attempts (%@)",
                                                      _openAttempts, reason]];
    }
}

- (void)signalingOpened:(HBL2CAPChannel *)ch {
    [self adoptSignaling:ch];
    [self sendOrFail:HBAVDTPDiscover payload:nil];
}

- (BOOL)discoveryComplete { return _discoveryComplete; }

/// Asks every free sink endpoint (so discoveredCapabilities is complete), then configures the first that fits.
/// Each endpoint is asked GET_ALL_CAPABILITIES (AVDTP 1.3: the only answer that lists Delay Reporting), and
/// GET_CAPABILITIES when it refuses that. An endpoint that refuses both, or does not answer in time, is skipped as
/// unknown: the sweep goes on, but discoveryComplete stays NO.
- (void)queryNextCapabilities {
    if (_sinks.count == 0) {
        _discoveryComplete = !_sweepIncomplete;
        if (_fitSEID) {
            _acp = _fitSEID;
            _requestedDelayReporting = _fitDelayReporting;
            [self sendSetConfiguration];
            return;
        }
        if (_sweepTimedOut) {
            [self failWithCode:HBErrorTimeout
                       message:[NSString stringWithFormat:@"sink did not answer every capability query, and none of "
                                                          @"those that answered supports %@ at this rate in stereo",
                                                          _codec.name]];
            return;
        }
        [self failWithCode:HBErrorNoHiResCodec
                   message:[NSString stringWithFormat:@"no sink endpoint supports %@ at this rate in stereo", _codec.name]];
        return;
    }
    _acp = _sinks.firstObject.seid;
    [_sinks removeObjectAtIndex:0];
    // A sink that let GET_ALL_CAPABILITIES time out once (older than AVDTP 1.3, dropping unknown signals) is
    // asked GET_CAPABILITIES from then on: one timeout per session, not one per endpoint.
    [self sendOrFail:_sinkIgnoresGetAll ? HBAVDTPGetCapabilities : HBAVDTPGetAllCapabilities payload:self.acpPayload];
}

- (void)sendSetConfiguration {
    [self sendOrFail:HBAVDTPSetConfiguration
             payload:[HBAVDTP setConfigurationPayloadForSEID:_acp intSEID:kIntSEID codec:_codec
                                             delayReporting:_requestedDelayReporting]];
}

/// The endpoint being asked refused (or did not answer) a capability query: GET_ALL_CAPABILITIES refused or
/// unanswered -> ask GET_CAPABILITIES (unanswered: the session asks only GET_CAPABILITIES from then on); a
/// GET_CAPABILITIES refused or unanswered -> the endpoint stays unknown and the sweep goes on.
- (void)capabilityQueryFailed:(HBAVDTPSignal)sig reason:(NSString *)reason timedOut:(BOOL)timedOut {
    if (sig == HBAVDTPGetAllCapabilities) {
        if (timedOut) {
            _sinkIgnoresGetAll = YES;
            SLOG(@"endpoint seid=%d: GET_ALL_CAPABILITIES %@: the sink does not answer it, GET_CAPABILITIES from now on",
                 _acp, reason);
        } else {
            SLOG(@"endpoint seid=%d: GET_ALL_CAPABILITIES %@, asking GET_CAPABILITIES", _acp, reason);
        }
        [self sendOrFail:HBAVDTPGetCapabilities payload:self.acpPayload];
        return;
    }
    SLOG(@"endpoint seid=%d: capabilities unknown (%@ %@), skipped", _acp,
         sig == HBAVDTPGetAllCapabilities ? @"GET_ALL_CAPABILITIES" : @"GET_CAPABILITIES", reason);
    _sweepIncomplete = YES;
    if (timedOut) _sweepTimedOut = YES;
    [self queryNextCapabilities];
}

- (void)requestTransport {
    NSUInteger epoch = _epoch;
    __weak HBAVDTPSession *weakSelf = self;
    _transportProvider(^(int fd, uint16_t mtu) {
        HBAVDTPSession *me = weakSelf;
        if (!me || me->_epoch != epoch) { if (fd >= 0) close(fd); return; }
        [me transportOpened:fd mtu:mtu];
    });
}

- (void)transportOpened:(int)fd mtu:(uint16_t)mtu {
    if (fd < 0) { [self failWithCode:HBErrorTransportFailed message:@"transport channel could not be opened"]; return; }
    _transportFD = fd;
    _transportMTU = mtu;
    _transportGeneration++;
    SLOG(@"transport ready: fd %d, MTU %@", fd, mtu ? [NSString stringWithFormat:@"%u", mtu] : @"unknown");
    if (self.startDelayAfterTakeover > 0 && _tookOver && !_reconfiguring && !_startDelayDone) {
        // Let bluetoothd's own A2DP retry (rejected by the sink ~10 s after the takeover) happen in silence: the
        // state stays Configured; a stop bumps the epoch and cancels the START. Only the session's first
        // transport: a reconfigure's reopen or a codec switch starts at once.
        _startDelayDone = YES;
        SLOG(@"delaying START by %.1f s (startDelayAfterTakeover)", self.startDelayAfterTakeover);
        [self after:[self nanoseconds:self.startDelayAfterTakeover] do:^(HBAVDTPSession *me) {
            [me sendOrFail:HBAVDTPStart payload:me.acpPayload];
        }];
        return;
    }
    [self sendOrFail:HBAVDTPStart payload:self.acpPayload];
}

#pragma mark - HBL2CAPChannelDelegate

- (void)channel:(HBL2CAPChannel *)c didReceive:(NSData *)msg {
    uint8_t type = 0, label = 0;
    HBAVDTPSignal sig = 0;
    // One socket read is taken as one message (as in the prototype); anything shorter than a header is dropped.
    if (![HBAVDTP parseHeader:msg label:&label messageType:&type signal:&sig]) return;
    if (type == kMsgCommand) { [self handleSinkCommand:msg signal:sig channel:c]; return; }
    if (!_pending || sig != _pending || label != _pendingLabel) {
        // not an answer to our open transaction: e.g. bluetoothd's own A2DP retries (~every 10 s) land here
        SLOG(@"ignoring response type %d to signal %d label %d", type, sig, label);
        return;
    }
    if (_stopping) { [self stopStepDone]; return; }   // accept or reject: either way the step is over
    _pending = 0;
    _txToken++;                                   // the deadline no longer applies
    if (type != kMsgAccept) {
        uint8_t errCode = msg.length > 2 ? ((const uint8_t *)msg.bytes)[msg.length - 1] : 0;
        if (sig == HBAVDTPGetAllCapabilities || sig == HBAVDTPGetCapabilities) {
            [self capabilityQueryFailed:sig reason:[NSString stringWithFormat:@"rejected (error 0x%02x)", errCode]
                               timedOut:NO];
            return;
        }
        // SET_CONFIGURATION reject payload: [service category, error code].
        uint8_t rejectedCategory = msg.length >= 4 ? ((const uint8_t *)msg.bytes)[2] : 0;
        if (sig == HBAVDTPSetConfiguration && _requestedDelayReporting &&
            (errCode == 0x29 || rejectedCategory == 0x08)) {
            // A sink that lists Delay Reporting may still refuse it in SET_CONFIGURATION (UNSUPPORTED_CONFIGURATION,
            // or the reject names category 8): once more without it, before anything else. Any other reject (e.g.
            // BAD_STATE from bluetoothd's race) takes the usual path and keeps Delay Reporting.
            SLOG(@"sink rejected SET_CONFIGURATION with Delay Reporting (error 0x%02x): retrying without it", errCode);
            _requestedDelayReporting = NO;
            [self sendSetConfiguration];
            return;
        }
        if (_reconfiguring) { [self reconfigureRejected:sig error:errCode]; return; }
        if (_state == HBSessionConnecting || _state == HBSessionConfigured) {
            NSString *why = [NSString stringWithFormat:@"sink rejected signal %d (error 0x%02x)", sig, errCode];
            BOOL streamStep = sig == HBAVDTPSetConfiguration || sig == HBAVDTPOpen || sig == HBAVDTPStart;
            BOOL canReopen = _dev != nil || _signalingOpener != nil;
            if (streamStep && canReopen && _negotiationRetries < self.maxNegotiationRetries) [self restartNegotiation:why];
            else [self failWithCode:HBErrorSinkRejected message:why];
        } else {
            SLOG(@"sink refused signal %d (error 0x%02x), state unchanged", sig, errCode);
        }
        return;
    }
    [self handleAccept:sig message:msg];
}

/// ABORT the stream we configured (answer ignored), drop the signaling channel and transport, and after
/// negotiationRetryInterval start over with a fresh round of signaling-open attempts.
- (void)restartNegotiation:(NSString *)why {
    _negotiationRetries++;
    SLOG(@"%@: restarting negotiation %d/%ld in %.1f s", why, _negotiationRetries, (long)self.maxNegotiationRetries,
         self.negotiationRetryInterval);
    if (_sig) [_sig write:[HBAVDTP command:HBAVDTPAbort label:(_label = (_label + 1) & 0x0f) payload:self.acpPayload]];
    _epoch++;                                     // stale transport/attempt callbacks bail out
    _txToken++;
    _pending = 0;
    _sig.delegate = nil;
    [_sig close];
    _sig = nil;
    [_helper terminate];
    if (_transportFD >= 0) close(_transportFD);
    _transportFD = -1;
    _transportMTU = 0;
    _negotiatedSampleRateBit = 0;
    _negotiatedCodec = nil;
    [self resetDiscoveredCodecs];
    _discoveredSinkCount = 0;
    _fitSEID = 0;
    _fitDelayReporting = NO;
    _discoveryComplete = NO;
    _sweepIncomplete = NO;
    _sweepTimedOut = NO;
    _openAttempts = 0;
    NSUInteger epoch = _epoch;
    [self setState:HBSessionConnecting error:nil];
    if (_epoch != epoch) return;                  // the delegate stopped us
    [self after:[self nanoseconds:self.negotiationRetryInterval] do:^(HBAVDTPSession *me) { [me openSignalingAttempt]; }];
}

- (void)handleSinkCommand:(NSData *)msg signal:(HBAVDTPSignal)sig channel:(HBL2CAPChannel *)c {
    [c write:[HBAVDTP acceptResponseForCommand:msg]];
    if (_stopping || self.isFinished) return;
    switch (sig) {
    case HBAVDTPSuspend:
        if (_state == HBSessionStreaming && !_reconfiguring) [self setState:HBSessionSuspended error:nil];
        break;
    case HBAVDTPStart:
        if (_state == HBSessionSuspended && !_reconfiguring) [self setState:HBSessionStreaming error:nil];
        break;
    case HBAVDTPClose:
    case HBAVDTPAbort:
        [self failWithCode:HBErrorSinkDisconnected
                   message:[NSString stringWithFormat:@"sink sent %@", sig == HBAVDTPClose ? @"CLOSE" : @"ABORT"]];
        break;
    case HBAVDTPDelayReport:
        [self handleDelayReport:msg];
        break;
    default:                                      // acknowledged only
        break;
    }
}

/// DELAY_REPORT payload: [ACP SEID << 2, delay high, delay low], the delay in 1/10 ms. A shorter one is ignored.
- (void)handleDelayReport:(NSData *)msg {
    if (msg.length < 5) {
        SLOG(@"ignoring a %lu-byte delay report", (unsigned long)msg.length);
        return;
    }
    const uint8_t *b = msg.bytes;
    NSUInteger tenths = (NSUInteger)b[3] << 8 | b[4];
    if (tenths != _sinkDelayTenthsMs) SLOG(@"sink delay %.1f ms", tenths / 10.0);
    _sinkDelayTenthsMs = tenths;
    void (^report)(NSUInteger) = self.onSinkDelayReport;
    if (!report) return;
    if (NSThread.isMainThread) report(tenths); else dispatch_async(dispatch_get_main_queue(), ^{ report(tenths); });
}

- (BOOL)endpointFits:(HBAVDTPEndpoint *)ep { return [_codec fitsEndpoint:ep]; }

- (void)resetDiscoveredCodecs {
    _discoveredLDACRates = 0;
    _discoveredAptXHDRates = 0;
    _discoveredAptXHDChannelModes = 0;
}

- (NSDictionary<NSString *, NSNumber *> *)discoveredCapabilities {
    return @{ @"ldacRates": @(_discoveredLDACRates), @"aptxHDRates": @(_discoveredAptXHDRates),
              @"aptxHDChannels": @(_discoveredAptXHDChannelModes) };
}

- (void)handleAccept:(HBAVDTPSignal)sig message:(NSData *)msg {
    switch (sig) {
    case HBAVDTPDiscover: {
        NSArray<HBAVDTPEndpoint *> *eps = [HBAVDTP parseDiscover:msg];
        _sinks = [NSMutableArray array];
        BOOL ourEndpointBusy = NO;
        for (HBAVDTPEndpoint *ep in eps) {
            if (ep.isSink && !ep.inUse) [_sinks addObject:ep];
            if (ep.seid == _acp && ep.inUse) ourEndpointBusy = YES;
        }
        if (_reopening && (ourEndpointBusy || _sinks.count == 0) && _rediscovers < kMaxRediscovers) {
            // Right after CLOSE some sinks still list the stream's endpoint as in use: ask again shortly.
            _rediscovers++;
            SLOG(@"reopen: endpoint %d still in use, DISCOVER again (%d/%d)", _acp, _rediscovers, kMaxRediscovers);
            [self after:kRediscoverDelay do:^(HBAVDTPSession *me) { [me sendOrFail:HBAVDTPDiscover payload:nil]; }];
            break;
        }
        _discoveredSinkCount = _sinks.count;
        _fitSEID = 0;
        _fitDelayReporting = NO;
        _discoveryComplete = NO;
        _sweepIncomplete = NO;
        _sweepTimedOut = NO;
        [self resetDiscoveredCodecs];
        [self queryNextCapabilities];
        break;
    }
    case HBAVDTPGetAllCapabilities:
    case HBAVDTPGetCapabilities: {
        HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
        [HBAVDTP parseCapabilities:msg into:ep];
        if (ep.supportsLDAC) {
            SLOG(@"endpoint seid=%d: LDAC rates=0x%02x modes=0x%02x", _acp, ep.ldacSampleRates, ep.ldacChannelModes);
            _discoveredLDACRates |= ep.ldacSampleRates;
        } else if (ep.supportsAptXHD) {
            SLOG(@"endpoint seid=%d: aptX HD rates=0x%02x modes=0x%02x", _acp, ep.aptxHDSampleRates, ep.aptxHDChannelModes);
            _discoveredAptXHDRates |= ep.aptxHDSampleRates;
            _discoveredAptXHDChannelModes |= ep.aptxHDChannelModes;
        } else {
            SLOG(@"endpoint seid=%d: %@", _acp, ep.codecName);
        }
        if (ep.supportsDelayReporting) SLOG(@"endpoint seid=%d: offers Delay Reporting", _acp);
        if (!_fitSEID && [self endpointFits:ep]) {
            _fitSEID = _acp;
            _fitDelayReporting = ep.supportsDelayReporting;
        }
        [self queryNextCapabilities];
        break;
    }
    case HBAVDTPSetConfiguration: {
        _negotiatedSampleRateBit = _sfBit;
        _negotiatedCodec = _codec;
        _delayReportingConfigured = _requestedDelayReporting;
        SLOG(@"delay reporting %@", _delayReportingConfigured ? @"configured" : @"not offered by the sink");
        if (_reopening) { [self sendOrFail:HBAVDTPOpen payload:self.acpPayload]; break; }   // stays Suspended
        NSUInteger epoch = _epoch;
        [self setState:HBSessionConfigured error:nil];
        if (_epoch != epoch) break;               // the delegate stopped us
        [self sendOrFail:HBAVDTPOpen payload:self.acpPayload];
        break;
    }
    case HBAVDTPOpen:
        [self requestTransport];
        break;
    case HBAVDTPStart:
        if (_reconfiguring) SLOG(@"reconfigured: streaming %@", _negotiatedCodec);
        _reconfiguring = NO;
        _reopening = NO;
        [self setState:HBSessionStreaming error:nil];
        break;
    case HBAVDTPSuspend: {
        NSUInteger epoch = _epoch;
        [self setState:HBSessionSuspended error:nil];
        if (_reconfiguring && _epoch == epoch) [self sendReconfigure];
        break;
    }
    case HBAVDTPReconfigure:
        _negotiatedSampleRateBit = _sfBit;
        _negotiatedCodec = _codec;
        [self sendOrFail:HBAVDTPStart payload:self.acpPayload];
        break;
    case HBAVDTPClose:                            // reconfigure fallback: the stream is gone, set it up again
        if (!_reopening) break;
        [self closeTransport];
        [self sendOrFail:HBAVDTPDiscover payload:nil];
        break;
    default:
        break;
    }
}

- (void)channelDidClose:(HBL2CAPChannel *)c {
    if (c != _sig) return;
    _sig.delegate = nil;
    _sig = nil;
    if (_stopping) { [self stopStepDone]; return; }
    [self failWithCode:HBErrorSinkDisconnected message:@"signaling channel closed"];
}

#pragma mark - Suspend / resume

- (void)suspend {
    if (_state != HBSessionStreaming || _stopping || _pending || _reconfiguring) return;
    [self sendOrFail:HBAVDTPSuspend payload:self.acpPayload];
}

- (void)resume {
    if (_state != HBSessionSuspended || _stopping || _pending || _reconfiguring) return;
    [self sendOrFail:HBAVDTPStart payload:self.acpPayload];
}

#pragma mark - Reconfigure

- (BOOL)reconfiguring { return _reconfiguring; }

- (void)reconfigureWithSampleRateBit:(uint8_t)sfBit {
    if (_state != HBSessionStreaming || _stopping || _pending || _reconfiguring || !_sig) {
        SLOG(@"reconfigure to 0x%02x ignored in state %ld%@", sfBit, (long)_state, _pending ? @" (busy)" : @"");
        return;
    }
    if (sfBit == _negotiatedSampleRateBit) return;
    if (!(sfBit & _codec.supportedSampleRateBits) || (sfBit & (sfBit - 1))) {
        SLOG(@"reconfigure to 0x%02x ignored: %@ cannot run at that rate", sfBit, _codec.name);
        return;
    }
    if (_codec.isAptXHD) {
        // RECONFIGURE is not assumed to work for aptX HD: the stream is closed and set up again at the new rate.
        SLOG(@"reconfiguring aptX HD: rate bit 0x%02x -> 0x%02x (CLOSE and renegotiate, the link stays)",
             _negotiatedSampleRateBit, sfBit);
        [self reopenWithCodec:[_codec configWithSampleRateBit:sfBit] sampleRateBit:sfBit];
        return;
    }
    SLOG(@"reconfiguring: rate bit 0x%02x -> 0x%02x", _negotiatedSampleRateBit, sfBit);
    _reconfiguring = YES;
    _sinkDelayTenthsMs = 0;
    _reopening = NO;
    _rediscovers = 0;
    _sfBit = sfBit;
    _codec = [_codec configWithSampleRateBit:sfBit];
    [self sendOrFail:HBAVDTPSuspend payload:self.acpPayload];
}

- (void)switchToCodec:(HBCodecConfig *)codec sampleRateBit:(uint8_t)sfBit {
    if (_state != HBSessionStreaming || _stopping || _pending || _reconfiguring || !_sig) {
        SLOG(@"switch to %@ ignored in state %ld%@", codec.name, (long)_state, _pending ? @" (busy)" : @"");
        return;
    }
    if (codec.vendorID == _codec.vendorID && codec.codecID == _codec.codecID) {
        [self reconfigureWithSampleRateBit:sfBit];
        return;
    }
    if (!(sfBit & codec.supportedSampleRateBits) || (sfBit & (sfBit - 1))) {
        SLOG(@"switch to %@ at 0x%02x ignored: the codec cannot run at that rate", codec.name, sfBit);
        return;
    }
    HBCodecConfig *target = [codec configWithSampleRateBit:sfBit];
    SLOG(@"switching codec: %@ -> %@ (CLOSE and renegotiate, the link stays)", _codec, target);
    [self reopenWithCodec:target sampleRateBit:sfBit];
}

/// Suspended for the delegate, then CLOSE; the CLOSE accept leads to DISCOVER … START on a new transport.
- (void)reopenWithCodec:(HBCodecConfig *)target sampleRateBit:(uint8_t)sfBit {
    _reconfiguring = YES;
    _sinkDelayTenthsMs = 0;
    _reopening = YES;
    _rediscovers = 0;
    _sfBit = sfBit;
    _codec = target;
    NSUInteger epoch = _epoch;
    [self setState:HBSessionSuspended error:nil];   // the delegate stops sending before the transport goes
    if (_epoch != epoch) return;                    // the delegate stopped us
    [self sendOrFail:HBAVDTPClose payload:self.acpPayload];
}

- (void)sendReconfigure {
    [self sendOrFail:HBAVDTPReconfigure
             payload:[HBAVDTP reconfigurePayloadForSEID:_acp codec:_codec]];
}

/// A reject while reconfiguring: SUSPEND or RECONFIGURE -> the CLOSE + renegotiation fallback; anything later fails.
- (void)reconfigureRejected:(HBAVDTPSignal)sig error:(uint8_t)errCode {
    NSString *why = [NSString stringWithFormat:@"sink rejected signal %d (error 0x%02x) while reconfiguring", sig, errCode];
    if (_reopening || !(sig == HBAVDTPSuspend || sig == HBAVDTPReconfigure)) {
        [self failWithCode:HBErrorSinkRejected message:why];
        return;
    }
    SLOG(@"%@: closing the stream and setting it up again", why);
    _reopening = YES;
    if (_state == HBSessionStreaming) {           // SUSPEND refused: the delegate must still see the pause
        NSUInteger epoch = _epoch;
        [self setState:HBSessionSuspended error:nil];
        if (_epoch != epoch) return;              // the delegate stopped us
    }
    [self sendOrFail:HBAVDTPClose payload:self.acpPayload];
}

/// The stream's transport is gone after CLOSE: close our fd and let the helper drop its channel.
- (void)closeTransport {
    [_helper terminate];
    if (_transportFD >= 0) close(_transportFD);
    _transportFD = -1;
    _transportMTU = 0;
}

#pragma mark - Stop

- (void)stopAndRestoreSystemAudio {
    if (_stopping || _state == HBSessionIdle || _state == HBSessionClosed) return;
    BOOL streamOpen = _state == HBSessionStreaming || _state == HBSessionSuspended || _state == HBSessionConfigured;
    BOOL wasStreaming = _state == HBSessionStreaming;
    _stopping = YES;
    _epoch++;                                     // cancels pending retries and transport callbacks
    _txToken++;
    _pending = 0;
    if (!_sig || !streamOpen) [self finishStop];
    else [self stopStep:wasStreaming ? HBAVDTPSuspend : HBAVDTPClose];
}

/// Sends SUSPEND or CLOSE; the answer, its 1 s deadline or a failed write all lead to stopStepDone.
- (void)stopStep:(HBAVDTPSignal)sig {
    if (!_sig || ![self send:sig payload:self.acpPayload]) { _pending = sig; [self stopStepDone]; }
}

- (void)stopStepDone {
    HBAVDTPSignal done = _pending;
    _pending = 0;
    _txToken++;
    if (done == HBAVDTPSuspend) [self stopStep:HBAVDTPClose];
    else [self finishStop];
}

- (void)finishStop {
    BOOL restore = YES;
    if (_negotiatedSampleRateBit != 0 && !self.linkIsUp) {
        // The stream had been configured (our channels held the link), so a down link means the headphones left.
        SLOG(@"link already down at stop: not restoring");
        restore = NO;
    }
    [self finishWithState:HBSessionClosed error:nil restore:restore];
}

@end
