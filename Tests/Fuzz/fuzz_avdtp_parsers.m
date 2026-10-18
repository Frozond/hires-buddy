// libFuzzer target: the AVDTP parsers that read the headphones' signaling bytes (HBAVDTP.m), plus the codec-config
// accessors the session runs on what they produce. Built by scripts/fuzz.sh (clang -fsanitize=fuzzer,address).
#import "BTStream.h"

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    @autoreleasepool {
        NSData *msg = [NSData dataWithBytes:data length:size];

        uint8_t label = 0, type = 0;
        HBAVDTPSignal sig = 0;
        [HBAVDTP parseHeader:msg label:&label messageType:&type signal:&sig];
        [HBAVDTP acceptResponseForCommand:msg];

        for (HBAVDTPEndpoint *ep in [HBAVDTP parseDiscover:msg]) (void)ep.codecName;

        HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
        [HBAVDTP parseCapabilities:msg into:ep];
        (void)ep.codecName;

        // The same bytes as a vendor codec's caps (what a SET_CONFIGURATION would carry), checked against the
        // endpoint just parsed.
        uint32_t vendor = size > 0 && (data[0] & 1) ? 0x0000012d : 0x000000d7;
        uint16_t codec = vendor == 0x0000012d ? 0x00aa : 0x0024;
        NSData *caps = size > 1 ? [NSData dataWithBytes:data + 1 length:size - 1] : [NSData data];
        HBCodecConfig *cfg = [[HBCodecConfig alloc] initWithVendorID:vendor codecID:codec caps:caps];
        (void)cfg.sampleRateBit;
        (void)cfg.channelModeBit;
        (void)cfg.description;
        [cfg fitsEndpoint:ep];
        HBCodecConfig *other = [cfg configWithSampleRateBit:size > 2 ? data[2] : 0];
        [HBAVDTP setConfigurationPayloadForSEID:size > 3 ? data[3] : 1 intSEID:1 codec:other];
        [HBAVDTP reconfigurePayloadForSEID:1 codec:other];
        (void)[other isEqual:cfg];
    }
    return 0;
}
