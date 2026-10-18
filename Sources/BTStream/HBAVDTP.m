#import "BTStream.h"

static const uint8_t kMsgCommand = 0, kMsgAccept = 2;
static const uint8_t kCatMediaTransport = 1, kCatMediaCodec = 7, kCatDelayReporting = 8;
static const uint8_t kCodecVendor = 0xff;
static const uint8_t kCodecSBC = 0x00, kCodecAAC = 0x02, kCodecNone = 0xfe;
static const uint32_t kLDACVendor = 0x0000012d, kAptXHDVendor = 0x000000d7;
static const uint16_t kLDACCodec = 0x00aa, kAptXHDCodec = 0x0024;
static const uint8_t kLDACRates = 0x3c, kAptXHDRates = 0x30;   // 44.1–96 / 44.1–48 kHz
static const uint8_t kLDACStereo = 0x01, kAptXHDStereo = 0x02;
static const NSUInteger kVendorHeader = 8;                     // [mediaType, codecType, vendor LE32, codec LE16]

static NSString *HBVendorCodecName(uint32_t vendor, uint16_t codec) {
    if (vendor == kLDACVendor && codec == kLDACCodec) return @"LDAC";
    if (vendor == kAptXHDVendor && codec == kAptXHDCodec) return @"aptX HD";
    return [NSString stringWithFormat:@"vendor 0x%08x/0x%04x", vendor, codec];
}

@implementation HBAVDTPEndpoint
- (instancetype)init {
    if ((self = [super init])) _codecType = kCodecNone;
    return self;
}

- (NSString *)codecName {
    switch (_codecType) {
    case kCodecSBC: return @"SBC";
    case kCodecAAC: return @"AAC";
    case kCodecVendor: return HBVendorCodecName(_vendorID, _vendorCodecID);
    case kCodecNone: return @"none";
    default: return [NSString stringWithFormat:@"codec type 0x%02x", _codecType];
    }
}
@end

@implementation HBCodecConfig

+ (HBCodecConfig *)ldac { return [self ldacWithSampleRateBit:0 channelModeBit:kLDACStereo]; }
+ (HBCodecConfig *)aptxHD { return [self aptxHDWithSampleRateBit:0 channelModeBit:kAptXHDStereo]; }

+ (instancetype)ldacWithSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit {
    uint8_t caps[] = { sfBit, cmBit };
    return [[self alloc] initWithVendorID:kLDACVendor codecID:kLDACCodec caps:[NSData dataWithBytes:caps length:sizeof caps]];
}

+ (instancetype)aptxHDWithSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit {
    uint8_t caps[] = { (uint8_t)((sfBit & 0xf0) | (cmBit & 0x0f)), 0, 0, 0, 0 };
    return [[self alloc] initWithVendorID:kAptXHDVendor codecID:kAptXHDCodec caps:[NSData dataWithBytes:caps length:sizeof caps]];
}

- (instancetype)initWithVendorID:(uint32_t)vendorID codecID:(uint16_t)codecID caps:(NSData *)caps {
    if (!(self = [super init])) return nil;
    _vendorID = vendorID;
    _codecID = codecID;
    _caps = [caps copy];
    return self;
}

- (id)copyWithZone:(NSZone *)zone { return self; }   // immutable

- (uint8_t)codecType { return kCodecVendor; }
- (BOOL)isLDAC { return _vendorID == kLDACVendor && _codecID == kLDACCodec; }
- (BOOL)isAptXHD { return _vendorID == kAptXHDVendor && _codecID == kAptXHDCodec; }
- (NSString *)name { return HBVendorCodecName(_vendorID, _codecID); }

- (uint8_t)capsByte:(NSUInteger)i { return i < _caps.length ? ((const uint8_t *)_caps.bytes)[i] : 0; }

- (uint8_t)sampleRateBit {
    if (self.isLDAC) return [self capsByte:0];
    if (self.isAptXHD) return [self capsByte:0] & 0xf0;
    return 0;
}

- (uint8_t)channelModeBit {
    if (self.isLDAC) return [self capsByte:1];
    if (self.isAptXHD) return [self capsByte:0] & 0x0f;
    return 0;
}

- (uint8_t)supportedSampleRateBits { return self.isLDAC ? kLDACRates : self.isAptXHD ? kAptXHDRates : 0; }

- (HBCodecConfig *)configWithSampleRateBit:(uint8_t)sfBit {
    if (self.isLDAC) return [HBCodecConfig ldacWithSampleRateBit:sfBit channelModeBit:self.channelModeBit];
    if (self.isAptXHD) return [HBCodecConfig aptxHDWithSampleRateBit:sfBit channelModeBit:self.channelModeBit];
    return self;
}

- (BOOL)fitsEndpoint:(HBAVDTPEndpoint *)ep {
    uint8_t sf = self.sampleRateBit, cm = self.channelModeBit;
    if (!sf || !cm) return NO;
    if (self.isLDAC) return ep.supportsLDAC && (ep.ldacSampleRates & sf) && (ep.ldacChannelModes & cm);
    if (self.isAptXHD) return ep.supportsAptXHD && (ep.aptxHDSampleRates & sf) && (ep.aptxHDChannelModes & cm);
    return NO;
}

- (NSData *)mediaCodecValue {
    uint8_t head[kVendorHeader] = { 0x00 /* audio */, kCodecVendor,
                                    (uint8_t)_vendorID, (uint8_t)(_vendorID >> 8), (uint8_t)(_vendorID >> 16),
                                    (uint8_t)(_vendorID >> 24), (uint8_t)_codecID, (uint8_t)(_codecID >> 8) };
    NSMutableData *d = [NSMutableData dataWithBytes:head length:sizeof head];
    [d appendData:_caps];
    return d;
}

- (BOOL)isEqual:(id)other {
    if (![other isKindOfClass:HBCodecConfig.class]) return NO;
    HBCodecConfig *o = other;
    return o.vendorID == _vendorID && o.codecID == _codecID && [o.caps isEqualToData:_caps];
}

- (NSUInteger)hash { return _vendorID ^ ((NSUInteger)_codecID << 16) ^ _caps.hash; }

- (NSString *)description {
    return [NSString stringWithFormat:@"%@ rate 0x%02x mode 0x%02x", self.name, self.sampleRateBit, self.channelModeBit];
}

@end

@implementation HBAVDTP

+ (NSData *)command:(HBAVDTPSignal)sig label:(uint8_t)label payload:(NSData *)payload {
    uint8_t hdr[2] = { (uint8_t)(((label & 0x0f) << 4) | kMsgCommand), sig };
    NSMutableData *d = [NSMutableData dataWithBytes:hdr length:2];
    if (payload) [d appendData:payload];
    return d;
}

+ (NSData *)acceptResponseForCommand:(NSData *)cmd {
    const uint8_t *b = cmd.bytes;
    uint8_t rsp[2] = { (uint8_t)((cmd.length > 0 ? b[0] & 0xf0 : 0) | kMsgAccept), cmd.length > 1 ? (uint8_t)(b[1] & 0x3f) : 0 };
    return [NSData dataWithBytes:rsp length:2];
}

+ (BOOL)parseHeader:(NSData *)msg label:(uint8_t *)label messageType:(uint8_t *)type signal:(HBAVDTPSignal *)sig {
    if (msg.length < 2) return NO;
    const uint8_t *b = msg.bytes;
    if (label) *label = b[0] >> 4;
    if (type) *type = b[0] & 0x03;
    if (sig) *sig = b[1] & 0x3f;
    return YES;
}

+ (NSArray<HBAVDTPEndpoint *> *)parseDiscover:(NSData *)rsp {
    NSMutableArray *eps = [NSMutableArray array];
    const uint8_t *b = rsp.bytes;
    for (NSUInteger i = 2; i + 1 < rsp.length; i += 2) {
        HBAVDTPEndpoint *ep = [HBAVDTPEndpoint new];
        ep.seid = b[i] >> 2;
        ep.inUse = (b[i] >> 1) & 1;
        ep.isSink = (b[i + 1] >> 3) & 1;
        [eps addObject:ep];
    }
    return eps;
}

+ (void)parseCapabilities:(NSData *)rsp into:(HBAVDTPEndpoint *)ep {
    const uint8_t *b = rsp.bytes;
    NSUInteger n = rsp.length;
    for (NSUInteger i = 2; i + 1 < n;) {
        uint8_t cat = b[i], len = b[i + 1];
        const uint8_t *v = b + i + 2;
        if (i + 2 + len > n) return;                     // truncated TLV
        i += 2 + len;
        if (cat == kCatDelayReporting) { ep.supportsDelayReporting = YES; continue; }   // AVDTP 1.3, LOSC 0
        // value: [mediaType<<4, codecType, codec-specific…]; vendor codecs: [.., 0xff, vendor LE32, codec LE16, caps…]
        if (cat != kCatMediaCodec || len < 2) continue;
        ep.codecType = v[1];
        if (v[1] != kCodecVendor || len < kVendorHeader) continue;
        uint32_t vendor = (uint32_t)v[2] | (uint32_t)v[3] << 8 | (uint32_t)v[4] << 16 | (uint32_t)v[5] << 24;
        uint16_t codec = (uint16_t)(v[6] | v[7] << 8);
        ep.vendorID = vendor;
        ep.vendorCodecID = codec;
        if (vendor == kLDACVendor && codec == kLDACCodec && len >= kVendorHeader + 2) {
            ep.supportsLDAC = YES;
            ep.ldacSampleRates = v[kVendorHeader];
            ep.ldacChannelModes = v[kVendorHeader + 1];
        } else if (vendor == kAptXHDVendor && codec == kAptXHDCodec && len >= kVendorHeader + 1) {
            // [rates<<4 | channel modes] then 4 reserved bytes (not required here)
            ep.supportsAptXHD = YES;
            ep.aptxHDSampleRates = v[kVendorHeader] & 0xf0;
            ep.aptxHDChannelModes = v[kVendorHeader] & 0x0f;
        }
    }
}

+ (NSData *)setConfigurationPayloadForSEID:(uint8_t)acp intSEID:(uint8_t)intSeid codec:(HBCodecConfig *)codec {
    return [self setConfigurationPayloadForSEID:acp intSEID:intSeid codec:codec delayReporting:NO];
}

+ (NSData *)setConfigurationPayloadForSEID:(uint8_t)acp intSEID:(uint8_t)intSeid codec:(HBCodecConfig *)codec
                            delayReporting:(BOOL)delayReporting {
    NSData *value = codec.mediaCodecValue;
    NSMutableData *d = [NSMutableData data];
    uint8_t head[] = { (uint8_t)(acp << 2), (uint8_t)(intSeid << 2),
                       kCatMediaTransport, 0x00,
                       kCatMediaCodec, (uint8_t)value.length };
    [d appendBytes:head length:sizeof head];
    [d appendData:value];
    if (delayReporting) {
        uint8_t delay[] = { kCatDelayReporting, 0x00 };
        [d appendBytes:delay length:sizeof delay];
    }
    return d;
}

+ (NSData *)reconfigurePayloadForSEID:(uint8_t)acp codec:(HBCodecConfig *)codec {
    // AVDTP 8.10: ACP SEID, then only application service capabilities (media codec here); media transport and
    // delay reporting are transport-level categories, not reconfigurable, and would be rejected
    // (INVALID_CAPABILITIES): a delay reporting set up by SET_CONFIGURATION simply stays.
    NSData *value = codec.mediaCodecValue;
    NSMutableData *d = [NSMutableData data];
    uint8_t head[] = { (uint8_t)(acp << 2), kCatMediaCodec, (uint8_t)value.length };
    [d appendBytes:head length:sizeof head];
    [d appendData:value];
    return d;
}

+ (NSData *)setConfigurationPayloadForSEID:(uint8_t)acp intSEID:(uint8_t)intSeid ldacSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit {
    return [self setConfigurationPayloadForSEID:acp intSEID:intSeid
                                          codec:[HBCodecConfig ldacWithSampleRateBit:sfBit channelModeBit:cmBit]];
}

+ (NSData *)reconfigurePayloadForSEID:(uint8_t)acp ldacSampleRateBit:(uint8_t)sfBit channelModeBit:(uint8_t)cmBit {
    return [self reconfigurePayloadForSEID:acp codec:[HBCodecConfig ldacWithSampleRateBit:sfBit channelModeBit:cmBit]];
}

@end
