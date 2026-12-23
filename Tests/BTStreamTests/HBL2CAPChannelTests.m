#import <XCTest/XCTest.h>
#import <CoreBluetooth/CoreBluetooth.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#import "BTStream.h"

@interface HBChannelRecorder : NSObject <HBL2CAPChannelDelegate>
@property(strong) NSMutableData *received;
@property(strong) XCTestExpectation *dataExpectation;
@property(strong) XCTestExpectation *closeExpectation;
@property BOOL receivedOnMainThread;
@end

@implementation HBChannelRecorder
- (instancetype)init { if ((self = [super init])) _received = [NSMutableData data]; return self; }
- (void)channel:(HBL2CAPChannel *)c didReceive:(NSData *)data {
    self.receivedOnMainThread = NSThread.isMainThread;
    [self.received appendData:data];
    [self.dataExpectation fulfill];
    self.dataExpectation = nil;
}
- (void)channelDidClose:(HBL2CAPChannel *)c { [self.closeExpectation fulfill]; self.closeExpectation = nil; }
@end

/// Stands in for CBClassicPeer's CBManager.
@interface HBFakeManager : NSObject
@property CBManagerState state;
@end
@implementation HBFakeManager
@end

/// Stands in for CBClassicPeer and for the IOBluetoothDevice it comes from. Like macOS, it drops an open made before
/// the manager is powered on without a callback; any other open answers with `answer` and no channel.
@interface HBFakePeer : NSObject
@property(strong) HBFakeManager *manager;
@property(copy) void (^connectL2CAPCallback)(CBL2CAPChannel *ch, long code);
@property(strong) NSMutableArray<NSNumber *> *opened;
@property long answer;
@end

@implementation HBFakePeer
- (instancetype)initWithState:(CBManagerState)state {
    if ((self = [super init])) {
        _manager = [HBFakeManager new];
        _manager.state = state;
        _opened = [NSMutableArray array];
        _answer = 42;
    }
    return self;
}
- (id)classicPeer { return self; }
- (id)openL2CAPChannel:(unsigned long)psm {
    if (self.manager.state != CBManagerStatePoweredOn) return @(psm);
    [self.opened addObject:@(psm)];
    self.connectL2CAPCallback(nil, self.answer);
    return @(psm);
}
@end

@interface BTStreamTests_HBL2CAPChannelTests : XCTestCase
@end

@implementation BTStreamTests_HBL2CAPChannelTests {
    int _peer;
    HBL2CAPChannel *_channel;
    HBChannelRecorder *_recorder;
}

- (void)setUp {
    int sv[2];
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, sv), 0);
    _peer = sv[1];
    _recorder = [HBChannelRecorder new];
    _channel = [[HBL2CAPChannel alloc] initWithSocketFD:sv[0] name:@"test"];
    _channel.delegate = _recorder;
}

- (void)tearDown {
    [_channel close];
    if (_peer >= 0) close(_peer);
}

- (void)testSocketFDAndUnknownMTU {
    XCTAssertGreaterThanOrEqual(_channel.socketFD, 0);
    XCTAssertEqual(_channel.outgoingMTU, 0);
}

- (void)testReceivesBytesWrittenByPeerOnMainThread {
    _recorder.dataExpectation = [self expectationWithDescription:@"data"];
    const uint8_t msg[] = { 0x12, 0x01, 0x04, 0x08 };
    XCTAssertEqual(write(_peer, msg, sizeof msg), (ssize_t)sizeof msg);
    [self waitForExpectationsWithTimeout:2 handler:nil];
    XCTAssertEqualObjects(_recorder.received, [NSData dataWithBytes:msg length:sizeof msg]);
    XCTAssertTrue(_recorder.receivedOnMainThread);
}

- (void)testWriteSendsOneMessageToPeer {
    NSData *sdu = [NSData dataWithBytes:(uint8_t[]){ 0x10, 0x01 } length:2];
    XCTAssertTrue([_channel write:sdu]);
    struct pollfd p = { .fd = _peer, .events = POLLIN };
    XCTAssertEqual(poll(&p, 1, 2000), 1, @"nothing arrived at the peer within 2 s");
    uint8_t buf[16];
    ssize_t n = (p.revents & POLLIN) ? read(_peer, buf, sizeof buf) : -1;
    XCTAssertEqualObjects([NSData dataWithBytes:buf length:MAX(n, 0)], sdu);
}

- (void)testPeerCloseNotifiesDelegate {
    _recorder.closeExpectation = [self expectationWithDescription:@"close"];
    close(_peer); _peer = -1;
    [self waitForExpectationsWithTimeout:2 handler:nil];
}

- (void)testWriteAfterCloseFailsAndResetsSocketFD {
    [_channel close];
    XCTAssertEqual(_channel.socketFD, -1);
    XCTAssertFalse([_channel write:[NSData dataWithBytes:"x" length:1]]);
}

- (void)testWriteToClosedPeerFailsWithoutSIGPIPE {
    _channel.delegate = nil;            // the close event may arrive while the run loop spins elsewhere
    close(_peer); _peer = -1;
    // Without SO_NOSIGPIPE this write raises SIGPIPE and kills the test process.
    XCTAssertFalse([_channel write:[NSData dataWithBytes:"x" length:1]]);
}

#pragma mark - Opening

/// The code `openPSM:` completes with on `peer`, or NSNotFound when it does not within 5 s.
- (NSInteger)codeFromOpening:(HBFakePeer *)peer {
    XCTestExpectation *done = [self expectationWithDescription:@"open completed"];
    __block NSInteger result = NSNotFound;
    [HBL2CAPChannel openPSM:0x19 onDevice:(IOBluetoothDevice *)peer completion:^(HBL2CAPChannel *ch, NSInteger code) {
        result = code;
        [done fulfill];
    }];
    [self waitForExpectations:@[ done ] timeout:5];
    return result;
}

- (void)testOpenWaitsForAManagerThatPowersOnLate {
    HBFakePeer *peer = [[HBFakePeer alloc] initWithState:CBManagerStateUnknown];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        peer.manager.state = CBManagerStatePoweredOn;
    });
    XCTAssertEqual([self codeFromOpening:peer], 42);
    XCTAssertEqualObjects(peer.opened, @[ @0x19 ]);
}

- (void)testOpenFailsWhenTheManagerNeverPowersOn {
    HBFakePeer *peer = [[HBFakePeer alloc] initWithState:CBManagerStateUnknown];
    XCTAssertEqual([self codeFromOpening:peer], -4);
    XCTAssertEqualObjects(peer.opened, @[]);
}

- (void)testOpenIsImmediateWhenTheManagerIsPoweredOn {
    // A takeover has to ask for its channel before the headphones' link drops: no detour through the run loop.
    HBFakePeer *peer = [[HBFakePeer alloc] initWithState:CBManagerStatePoweredOn];
    [HBL2CAPChannel openPSM:0x19 onDevice:(IOBluetoothDevice *)peer completion:^(HBL2CAPChannel *ch, NSInteger code) {}];
    XCTAssertEqualObjects(peer.opened, @[ @0x19 ]);
}

@end
