#import <XCTest/XCTest.h>
#import "BTStream.h"

// "12 01 04" -> NSData with bytes 0x12 0x01 0x04
static NSData *HEX(NSString *s) {
    NSMutableData *d = [NSMutableData data];
    for (NSString *tok in [s componentsSeparatedByString:@" "]) {
        if (tok.length == 0) continue;
        uint8_t b = (uint8_t)strtoul(tok.UTF8String, NULL, 16);
        [d appendBytes:&b length:1];
    }
    return d;
}

// ObjC test names carry no module prefix; the BTStreamTests_ prefix makes `swift test --filter BTStreamTests` select them.
@interface BTStreamTests_HBAVDTPTests : XCTestCase
@end

@implementation BTStreamTests_HBAVDTPTests

- (void)testParseDiscoverFromXM4 {
    NSArray<HBAVDTPEndpoint *> *eps = [HBAVDTP parseDiscover:HEX(@"12 01 04 08 08 08 0c 08 10 08 14 08 18 08")];
    XCTAssertEqual(eps.count, 6);
    XCTAssertEqual(eps[2].seid, 3);
    XCTAssertTrue(eps[2].isSink);
    XCTAssertFalse(eps[2].inUse);
}

- (void)testParseDiscoverReadsInUseAndSourceFlags {
    // seid 1 in use (0x06), source tsep (0x00); seid 2 free sink
    NSArray<HBAVDTPEndpoint *> *eps = [HBAVDTP parseDiscover:HEX(@"12 01 06 00 08 08")];
    XCTAssertEqual(eps.count, 2);
    XCTAssertEqual(eps[0].seid, 1);
    XCTAssertTrue(eps[0].inUse);
    XCTAssertFalse(eps[0].isSink);
    XCTAssertFalse(eps[1].inUse);
    XCTAssertTrue(eps[1].isSink);
}

- (void)testParseLDACCapabilities {
    HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"42 02 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00") into:ep];
    XCTAssertTrue(ep.supportsLDAC);
    XCTAssertEqual(ep.ldacSampleRates, 0x3c);
    XCTAssertEqual(ep.ldacChannelModes, 0x07);
    XCTAssertFalse(ep.supportsDelayReporting, @"the XM4's LDAC endpoint lists no category 8");
}

- (void)testParseDelayReportingCapability {
    HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"42 02 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00 08 00") into:ep];
    XCTAssertTrue(ep.supportsDelayReporting);
    XCTAssertTrue(ep.supportsLDAC, @"the codec is still read");
    XCTAssertEqual(ep.ldacSampleRates, 0x3c);
}

- (void)testSetConfigurationCarriesDelayReportingOnlyWhenOffered {
    HBCodecConfig *c = [HBCodecConfig ldacWithSampleRateBit:0x10 channelModeBit:0x01];
    NSData *plain = [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:c];
    XCTAssertEqualObjects([HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:c delayReporting:NO], plain);
    NSMutableData *withDelay = [plain mutableCopy];
    [withDelay appendData:HEX(@"08 00")];
    XCTAssertEqualObjects([HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:c delayReporting:YES], withDelay);
    NSData *reconf = [HBAVDTP reconfigurePayloadForSEID:3 codec:c];
    XCTAssertEqual(((const uint8_t *)reconf.bytes)[1], 7, @"RECONFIGURE: media codec only");
    XCTAssertEqual(reconf.length, 3 + c.mediaCodecValue.length, @"no delay reporting in RECONFIGURE");
}

- (void)testParseAACCapabilitiesIsNotLDAC {
    HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"32 02 01 00 07 08 00 02 c0 01 8c 84 e2 00 04 02 02 00") into:ep];
    XCTAssertFalse(ep.supportsLDAC);
    XCTAssertEqual(ep.ldacSampleRates, 0);
    XCTAssertEqual(ep.ldacChannelModes, 0);
}

- (void)testParseTruncatedCapabilitiesDoesNotCrash {
    HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"42 02 01 00 07 0a 00 ff 2d 01") into:ep];
    XCTAssertFalse(ep.supportsLDAC);
}

- (void)testSetConfigurationPayloadMatchesPrototype {
    XCTAssertEqualObjects([HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 ldacSampleRateBit:0x04 channelModeBit:0x01],
                          HEX(@"0c 04 01 00 07 0a 00 ff 2d 01 00 00 aa 00 04 01"));
}

// aptX HD media codec capability as bluez/PipeWire/Android lay it out: LOSC 13 = [audio, 0xff, vendor 0x000000D7
// LE32, codec 0x0024 LE16, rates<<4 | channel modes, 4 reserved]. (The task brief's "07 0a …" carried LDAC's LOSC
// with aptX HD's 13 value bytes; 0x0d is the length that matches them.) 0x32: 44.1 + 48 kHz, stereo.
- (void)testParseAptXHDCapabilities {
    HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"52 02 01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00") into:ep];
    XCTAssertTrue(ep.supportsAptXHD);
    XCTAssertFalse(ep.supportsLDAC);
    XCTAssertEqual(ep.aptxHDSampleRates, 0x30);
    XCTAssertEqual(ep.aptxHDChannelModes, 0x02);
    XCTAssertEqualObjects(ep.codecName, @"aptX HD");
}

- (void)testParseAptXHDCapabilitiesWithoutReservedBytes {
    HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"52 02 01 00 07 09 00 ff d7 00 00 00 24 00 12") into:ep];
    XCTAssertTrue(ep.supportsAptXHD);
    XCTAssertEqual(ep.aptxHDSampleRates, 0x10);
    XCTAssertEqual(ep.aptxHDChannelModes, 0x02);
}

- (void)testPlainAptXAndOtherCodecsAreNamedButNotAptXHD {
    HBAVDTPEndpoint *aptx = [HBAVDTPEndpoint new];   // aptX classic: vendor 0x4f codec 0x0001
    [HBAVDTP parseCapabilities:HEX(@"22 02 01 00 07 09 00 ff 4f 00 00 00 01 00 32") into:aptx];
    XCTAssertFalse(aptx.supportsAptXHD);
    XCTAssertEqualObjects(aptx.codecName, @"vendor 0x0000004f/0x0001");
    HBAVDTPEndpoint *aac = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"32 02 01 00 07 08 00 02 c0 01 8c 84 e2 00 04 02 02 00") into:aac];
    XCTAssertEqualObjects(aac.codecName, @"AAC");
    HBAVDTPEndpoint *ldac = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"42 02 01 00 07 0a 00 ff 2d 01 00 00 aa 00 3c 07 04 02 02 00") into:ldac];
    XCTAssertEqualObjects(ldac.codecName, @"LDAC");
    XCTAssertEqualObjects([HBAVDTPEndpoint new].codecName, @"none");
}

- (void)testSetConfigurationForAptXHD {
    HBCodecConfig *c = [HBCodecConfig aptxHDWithSampleRateBit:0x10 channelModeBit:0x02];
    XCTAssertTrue(c.isAptXHD);
    XCTAssertEqual(c.codecType, 0xff);
    XCTAssertEqual(c.vendorID, 0x000000d7u);
    XCTAssertEqual(c.codecID, 0x0024);
    XCTAssertEqualObjects(c.caps, HEX(@"12 00 00 00 00"));
    XCTAssertEqual(c.sampleRateBit, 0x10);
    XCTAssertEqual(c.channelModeBit, 0x02);
    XCTAssertEqualObjects([HBAVDTP setConfigurationPayloadForSEID:5 intSEID:1 codec:c],
                          HEX(@"14 04 01 00 07 0d 00 ff d7 00 00 00 24 00 12 00 00 00 00"));
    XCTAssertEqualObjects([HBAVDTP reconfigurePayloadForSEID:5 codec:[c configWithSampleRateBit:0x20]],
                          HEX(@"14 07 0d 00 ff d7 00 00 00 24 00 22 00 00 00 00"));
}

- (void)testCodecConfigLDACMatchesTheLDACBuilders {
    HBCodecConfig *c = [HBCodecConfig.ldac configWithSampleRateBit:0x04];
    XCTAssertTrue(c.isLDAC);
    XCTAssertEqualObjects(c.caps, HEX(@"04 01"));
    XCTAssertEqualObjects([HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 codec:c],
                          [HBAVDTP setConfigurationPayloadForSEID:3 intSEID:1 ldacSampleRateBit:0x04 channelModeBit:0x01]);
    XCTAssertEqualObjects([HBAVDTP reconfigurePayloadForSEID:3 codec:c],
                          [HBAVDTP reconfigurePayloadForSEID:3 ldacSampleRateBit:0x04 channelModeBit:0x01]);
}

- (void)testCodecConfigFitsOnlyItsCodecRateAndMode {
    HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
    [HBAVDTP parseCapabilities:HEX(@"52 02 01 00 07 0d 00 ff d7 00 00 00 24 00 32 00 00 00 00") into:ep];
    XCTAssertTrue([[HBCodecConfig.aptxHD configWithSampleRateBit:0x10] fitsEndpoint:ep]);
    XCTAssertFalse([HBCodecConfig.aptxHD fitsEndpoint:ep]);                               // no rate chosen
    XCTAssertFalse([[HBCodecConfig.aptxHD configWithSampleRateBit:0x04] fitsEndpoint:ep]);  // 96 kHz
    XCTAssertFalse([[HBCodecConfig aptxHDWithSampleRateBit:0x10 channelModeBit:0x01] fitsEndpoint:ep]);   // mono
    XCTAssertFalse([[HBCodecConfig.ldac configWithSampleRateBit:0x10] fitsEndpoint:ep]);
    XCTAssertEqual(HBCodecConfig.aptxHD.supportedSampleRateBits, 0x30);
    XCTAssertEqual(HBCodecConfig.ldac.supportedSampleRateBits, 0x3c);
}

- (void)testCommandAndAcceptFraming {
    XCTAssertEqualObjects([HBAVDTP command:HBAVDTPDiscover label:1 payload:nil], HEX(@"10 01"));
    XCTAssertEqualObjects([HBAVDTP command:HBAVDTPOpen label:2 payload:HEX(@"0c")], HEX(@"20 06 0c"));
    XCTAssertEqualObjects([HBAVDTP acceptResponseForCommand:HEX(@"00 0d")], HEX(@"02 0d"));
}

- (void)testParseHeaderRejectIs0x03 {
    uint8_t label = 0xff, type = 0xff;
    HBAVDTPSignal sig = 0;
    XCTAssertTrue([HBAVDTP parseHeader:HEX(@"73 01 31") label:&label messageType:&type signal:&sig]);
    XCTAssertEqual(label, 7);
    XCTAssertEqual(type, 3);
    XCTAssertEqual(sig, HBAVDTPDiscover);
}

- (void)testParseHeaderRejectsShortMessage {
    uint8_t label, type;
    HBAVDTPSignal sig;
    XCTAssertFalse([HBAVDTP parseHeader:HEX(@"73") label:&label messageType:&type signal:&sig]);
}

@end
