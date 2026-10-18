// libFuzzer target: HBAVDTPSession driven by a fake sink. The input is a script of sink messages and app calls,
// replayed against a session built with the test init (no Bluetooth). Built by scripts/fuzz.sh.
//
// Input: byte 0 picks the codec (bit 0: aptX HD, else LDAC) and the start rate (bits 1-2: 0x20/0x10/0x08/0x04).
// Then ops, one byte each (op & 7):
//   0-3  sink message: next byte = length n, then n bytes. With op bit 3 set, byte 0's label nibble and byte 1's
//        signal are replaced by those of the session's last command (so the fuzzer reaches the answer paths
//        without guessing labels); the message type bits stay the fuzzer's.
//   4    run the main queue once (deadlines and delayed steps are all 0 s here, so they fire)
//   5    app call by the next byte: suspend / resume / reconfigure / switch codec / stop
//   6    the signaling channel closes
//   7    sink command echoing the next byte as signal (SUSPEND, START, CLOSE, ABORT, delay report...)
#import <CoreFoundation/CoreFoundation.h>
#include <sys/socket.h>
#include <unistd.h>
#import "BTStream.h"

@interface HBFuzzChannel : HBL2CAPChannel
@property(nonatomic) NSData *lastSent;
@end
@implementation HBFuzzChannel
- (BOOL)write:(NSData *)data { self.lastSent = [data copy]; return YES; }
@end

static HBFuzzChannel *HBFuzzNewChannel(void) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) abort();
    close(sv[1]);                                  // the channel owns sv[0] and closes it
    HBFuzzChannel *ch = [[HBFuzzChannel alloc] initWithSocketFD:sv[0] name:@"fuzz"];
    if (!ch) abort();
    return ch;
}

static void HBFuzzDrainMainQueue(void) {
    for (int i = 0; i < 4; i++) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
}

static const uint8_t kRates[] = { 0x20, 0x10, 0x08, 0x04 };

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 1) return 0;
    @autoreleasepool {
        __block HBFuzzChannel *current = HBFuzzNewChannel();
        HBAVDTPSession *s = [[HBAVDTPSession alloc]
            initWithSignalingOpener:^(void (^done)(HBL2CAPChannel *, NSInteger)) {
                current = HBFuzzNewChannel();
                done(current, 0);
            }
            transportProvider:^(void (^done)(int)) {
                int tv[2];
                if (socketpair(AF_UNIX, SOCK_STREAM, 0, tv) != 0) abort();
                close(tv[1]);
                done(tv[0]);
            }];
        s.transactionTimeout = 0;
        s.signalingOpenTimeout = 0;
        s.openRetryInterval = 0;
        s.negotiationRetryInterval = 0;
        s.maxOpenAttempts = 2;
        s.maxNegotiationRetries = 2;
        BOOL trace = getenv("HB_FUZZ_TRACE") != NULL;   // HB_FUZZ_TRACE=1 .build/fuzz/avdtp_session <file>
        if (trace) s.logHandler = ^(NSString *m) { fprintf(stderr, "  %s\n", m.UTF8String); };
        HBCodecConfig *codec = (data[0] & 1) ? HBCodecConfig.aptxHD : HBCodecConfig.ldac;
        [s startWithCodec:codec sampleRateBit:kRates[(data[0] >> 1) & 3]];

        size_t i = 1;
        while (i < size) {
            uint8_t op = data[i++];
            switch (op & 7) {
            case 0: case 1: case 2: case 3: {
                if (i >= size) break;
                size_t n = data[i++];
                if (n > size - i) n = size - i;
                NSMutableData *msg = [NSMutableData dataWithBytes:data + i length:n];
                i += n;
                NSData *last = current.lastSent;
                if ((op & 8) && msg.length >= 2 && last.length >= 2) {
                    uint8_t *m = msg.mutableBytes;
                    const uint8_t *l = last.bytes;
                    m[0] = (uint8_t)((l[0] & 0xf0) | (m[0] & 0x0f));
                    m[1] = (uint8_t)((m[1] & 0xc0) | (l[1] & 0x3f));
                }
                [current.delegate channel:current didReceive:msg];
                break;
            }
            case 4:
                HBFuzzDrainMainQueue();
                break;
            case 5: {
                if (i >= size) break;
                uint8_t a = data[i++];
                switch (a % 5) {
                case 0: [s suspend]; break;
                case 1: [s resume]; break;
                case 2: [s reconfigureWithSampleRateBit:kRates[(a >> 3) & 3]]; break;
                case 3: [s switchToCodec:(a & 0x80) ? HBCodecConfig.aptxHD : HBCodecConfig.ldac
                           sampleRateBit:kRates[(a >> 3) & 3]]; break;
                case 4: [s stopAndRestoreSystemAudio]; break;
                }
                break;
            }
            case 6:
                [current close];
                [current.delegate channelDidClose:current];
                break;
            case 7: {
                if (i >= size) break;
                uint8_t cmd[2] = { (uint8_t)(op & 0xf0), (uint8_t)(data[i++] & 0x3f) };   // type 0: command
                [current.delegate channel:current didReceive:[NSData dataWithBytes:cmd length:2]];
                break;
            }
            }
        }
        if (trace) fprintf(stderr, "state before stop: %ld, codec %s\n", (long)s.state, s.negotiatedCodec.description.UTF8String);
        [s stopAndRestoreSystemAudio];
        HBFuzzDrainMainQueue();
        s = nil;
        current = nil;
        HBFuzzDrainMainQueue();
    }
    return 0;
}
