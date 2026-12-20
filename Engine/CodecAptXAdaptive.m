// aptX Adaptive (aptx-adaptive-linux native/clean by AKS-Logic, vendored in third_party/aptx-adaptive), source type 2 (host
// timed), 48 kHz, and 96 kHz in high quality for R2 headsets.
// Negotiation, RTP framing, the start mute and fade-in and the encode block size follow aptx-adaptive-linux native/plugin
// (caps.c, session.c at 3ed4d68), which matches the hardware-tested aptx-linux sender for the Bowers & Wilkins Px7 S2e.
// Media packet: 12-byte RTP header (SSRC 0xA3 high quality, 0xA1 low latency, timestamp = samples per channel of the packet)
// followed by one codec packet from aptx_stream_push. Adaptive bitrate: BitrateAdapter moves the stream along its level ladder.
// A preset change between high quality and low latency switches in place, as aptx-adaptive-linux session.c does: 4800-frame
// fade-out, 900 ms of silence with packets flowing and the stream reset to the other profile 200 ms in, 4800-frame fade-in.
// The encode path allocates nothing, takes no lock and logs nothing. Packet slots for both profiles, the PCM block and the fade
// table are made beforehand, and a returned packet stays valid until the encode call after next.

#import "A2DPCodec.h"
#import "A2DPProtocol.h"
#import "BBLog.h"
#import "BitrateAdapter.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
// The vendored header mixes _Nullable with unannotated pointers, and objc_library passes its include path as -I, not -isystem
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#include "aptx_clean.h"
#pragma clang diagnostic pop

static CodecID const kCodecIDAptXAdaptive = @"aptx-adaptive";

// Offsets counted from the media type byte: media type, 0xFF, then the vendor block (aptx-adaptive-linux caps.c offsets plus 2)
enum {
    kRateByte = 8,          // sample rate bits (top five) and source type (low three)
    kChannelByte = 9,
    kDataByte = 10,         // target latencies, then the rest of the decoder data
    kExtensionByte = 17,    // 1 means an R2 decoder
    kDataEnd = 28,
    kBitsByte = 28,         // R2: bits per sample of the source
    kElementBytes = 2 + kAptxAdaptiveInfoBytes,
};

static const uint8_t kRateMask = 0xF8;
static const uint8_t kRate48000 = 0x10;
// 96 kHz is listed as 0x20 or 0x80 and configured with both bits set (BlueCaster, EarFun Air Pro 4+ lists only 0x80)
static const uint8_t kRate96000 = 0xA0;
static const uint8_t kSourceTypeHost = 0x02;
static const uint8_t kChannelMask = 0x3F;
static const uint8_t kChannelStereo = 0x02;
static const uint8_t kChannelJointStereo = 0x08;

// R1: zero target latencies (LL0, LL1, HQ, TWS) are replaced, and LL0 is at least 80 ms. A zero HQ byte made the Px7 S2e stutter
static const uint8_t kLatencyDefaults[4] = { 0x50, 0x64, 0x64, 0x64 };
static const uint8_t kMinimumLowLatency = 0x50;
// R2: the fixed decoder data of AKS and BlueCaster. Features low byte 0x92 (zero rebooted a Bose QC Ultra 2), 24-bit source
static const uint8_t kR2Data[kDataEnd - kDataByte] = {
    0x50, 0x64, 0x64, 0x64, 0xFF, 0xFF, 0x00, 0x01, 0x92, 0x00, 0x00, 0x0F, 0x02, 0x03, 0x03, 0x03, 0x00, 0xAA,
};
static const uint8_t kR2Bits24 = 0x02;

static const uint32_t kSSRCHighQuality = 0xA3;
static const uint32_t kSSRCLowLatency = 0xA1;

enum { kStartLevel = 3, kLowestLevel = 2, kHighestLevel = 7 };
enum { kFadeFrames = 4800, kChannels = 2 };
// A switch between high quality and low latency: fade-out, 900 ms of silence with the reset 200 ms in, fade-in
enum { kSwitchSilenceMs = 900, kSwitchResetMs = 200 };

typedef enum { FadeSteady, FadeStartMute, FadeOut, FadeSilence, FadeIn } FadeKind;

enum { kPresetAdaptive = 0, kPresetLowLatency = 1 };

static double gFadeGain[kFadeFrames];

static void PrepareFadeGain(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t j = 0; j < kFadeFrames; j++) {
            double x = (double)(j + 1) / (double)(kFadeFrames + 1);
            gFadeGain[j] = 0.5 * (1.0 - cos(M_PI * x));
        }
    });
}

static BOOL IsR2(const uint8_t *element) {
    return element[kExtensionByte] == 1;
}

static uint8_t ChannelMode(const uint8_t *element) {
    uint8_t modes = element[kChannelByte] & kChannelMask;
    return (modes & kChannelStereo) ? kChannelStereo : (modes & kChannelJointStereo) ? kChannelJointStereo : 0;
}

static uint8_t RateBits(const uint8_t *element, double rate) {
    uint8_t rates = element[kRateByte] & kRateMask;
    if (rate == 48000) return (rates & kRate48000) ? kRate48000 : 0;
    if (rate == 96000 && IsR2(element)) return (rates & kRate96000) ? kRate96000 : 0;
    return 0;
}

static struct aptx_config StreamConfig(enum aptx_profile profile, double rate, BOOL r2) {
    return (struct aptx_config){ profile, (uint32_t)rate, kChannels, r2 ? APTX_LEVEL_R2 : APTX_LEVEL_R1 };
}

static size_t PacketBudget(uint16_t outMTU) {
    return aptx_packet_budget(outMTU > 4 ? (size_t)outMTU - 4 : 0);
}

static NSString *ProfileName(enum aptx_profile profile) {
    return profile == APTX_PROFILE_LL ? @"low latency" : @"high quality";
}

static size_t GreatestCommonDivisor(size_t a, size_t b) {
    while (b) {
        size_t t = a % b;
        a = b;
        b = t;
    }
    return a;
}

// Every packet period the profile can reach at this budget: its start row and the level rows of the same packet size
static size_t PeriodDivisorMs(struct aptx_config config, size_t budget) {
    struct aptx_row start;
    if (aptx_table_row_for(config, budget, &start) != APTX_OK) return 0;
    size_t divisor = start.period_ms;
    for (uint8_t level = kLowestLevel; level <= kHighestLevel; level++) {
        struct aptx_row row;
        if (aptx_table_row_at_level(config, budget, level, &row) != APTX_OK || row.packet_bytes != start.packet_bytes) continue;
        divisor = GreatestCommonDivisor(divisor, row.period_ms);
    }
    return divisor;
}

// Frames per encode call: the block divides every packet period of both profiles, so the stream never has to hold back more
// than one block and a switch between profiles keeps the same block (aptx-adaptive-linux session.c row_period_gcd)
static size_t FramesPerCall(double rate, BOOL r2, size_t budget) {
    size_t divisor = 0;
    for (int profile = APTX_PROFILE_HQ; profile <= APTX_PROFILE_LL; profile++) {
        divisor = GreatestCommonDivisor(divisor, PeriodDivisorMs(StreamConfig((enum aptx_profile)profile, rate, r2), budget));
    }
    return (size_t)(rate * (double)divisor / 1000);
}

// Bitrate for display: the top of the level ladder in high quality, the fixed row in low latency
static double NominalKbps(struct aptx_config config) {
    struct aptx_row start;
    if (aptx_table_row_for(config, APTX_CLEAN_MAX_PACKET, &start) != APTX_OK) return 0;
    uint32_t bitrate = start.bitrate;
    for (uint8_t level = kLowestLevel; config.profile == APTX_PROFILE_HQ && level <= kHighestLevel; level++) {
        struct aptx_row row;
        if (aptx_table_row_at_level(config, APTX_CLEAN_MAX_PACKET, level, &row) != APTX_OK || row.packet_bytes != start.packet_bytes) continue;
        bitrate = MAX(bitrate, row.bitrate);
    }
    return bitrate / 1000.0;
}

// The gain of the next frame, moving through the start mute and the switch's phases
static double NextGain(FadeKind *fade, uint32_t *frame, BOOL switching, uint32_t mute, uint32_t silence) {
    double gain = 0;
    switch (*fade) {
        case FadeSteady:
            return 1;
        case FadeStartMute:
            if (++*frame >= mute) {
                *fade = FadeIn;
                *frame = 0;
            }
            break;
        case FadeOut:
            gain = gFadeGain[kFadeFrames - 1 - *frame];
            if (++*frame >= kFadeFrames) {
                *fade = FadeSilence;
                *frame = 0;
            }
            break;
        case FadeSilence:
            if (++*frame >= silence && !switching) {
                *fade = FadeIn;
                *frame = 0;
            }
            break;
        case FadeIn:
            gain = gFadeGain[*frame];
            if (++*frame >= kFadeFrames) {
                *fade = FadeSteady;
                *frame = 0;
            }
            break;
    }
    return gain;
}

static BOOL Switching(const struct aptx_stream *stream, struct aptx_config config) {
    return aptx_stream_config(stream).profile != config.profile;
}

#pragma mark - Encoder

@interface AptXAdaptiveEncoder : NSObject <A2DPEncoder>
- (instancetype)initWithConfig:(struct aptx_config)config outMTU:(uint16_t)outMTU guardKey:(NSString *)guardKey
                                  error:(NSString **)error;
@property (nonatomic, readonly) struct aptx_row row;
@property (nonatomic, readonly) size_t budget;
@end

@implementation AptXAdaptiveEncoder {
    struct aptx_stream *_stream;
    struct aptx_config _config;     // its profile is the last applied configuration's, which the stream reaches at a switch's reset
    size_t _budget;
    uint16_t _outMTU;
    size_t _framesPerCall;
    int32_t *_pcm;
    uint32_t _muteFrames;
    uint32_t _silenceFrames;
    uint32_t _resetFrames;
    FadeKind _fade;
    uint32_t _fadeFrame;        // frames into the current fade phase
    BOOL _atPacketBoundary;     // the stream holds no PCM of a packet under way
    BOOL _encodedSinceStart;
    NSMutableData *_slots[2][2];
    NSArray<NSData *> *_slotPackets[2][2];
    uint8_t *_slotBytes[2][2];
    size_t _slotPayload[2];
    NSArray<NSData *> *_noPackets;
    unsigned _nextSlot;
    uint16_t _sequence;
    uint32_t _timestamp;
    BitrateAdapter *_adapter;   // while the configured profile is high quality
    uint8_t _tierLevels[kHighestLevel + 1];
    NSString *_guardKey;
}

- (instancetype)initWithConfig:(struct aptx_config)config outMTU:(uint16_t)outMTU guardKey:(NSString *)guardKey error:(NSString **)error {
    if ((self = [super init])) {
        PrepareFadeGain();
        _config = config;
        _outMTU = outMTU;
        _budget = PacketBudget(outMTU);
        _guardKey = [guardKey copy];
        _stream = aptx_stream_new(_config, _budget);
        if (!_stream || aptx_stream_row(_stream).packet_bytes + kRTPHeaderBytes > outMTU) {
            if (error) *error = [NSString stringWithFormat:@"aptX Adaptive %@ does not fit the media channel MTU %u (packet budget %zu bytes)",
                                 ProfileName(config.profile), outMTU, _budget];
            return nil;
        }
        _framesPerCall = FramesPerCall(config.sample_rate, config.level == APTX_LEVEL_R2, _budget);
        _pcm = calloc(_framesPerCall * kChannels, sizeof(int32_t));
        _muteFrames = config.sample_rate / 50;
        _silenceFrames = config.sample_rate / 1000 * kSwitchSilenceMs;
        _resetFrames = config.sample_rate / 1000 * kSwitchResetMs;
        _fade = FadeStartMute;
        _atPacketBoundary = YES;
        _noPackets = @[];
        [self makeSlotsForProfile:config.profile row:aptx_stream_row(_stream)];
        if (config.profile == APTX_PROFILE_HQ) {
            [self makeAdapter];
            [self followAdapter];
        }
    }
    return self;
}

- (void)dealloc {
    aptx_stream_free(_stream);
    free(_pcm);
}

- (void)makeSlotsForProfile:(enum aptx_profile)profile row:(struct aptx_row)row {
    size_t payload = row.packet_bytes;
    if (_slots[profile][0] && _slotPayload[profile] == payload) return;
    for (int i = 0; i < 2; i++) {
        _slots[profile][i] = [NSMutableData dataWithLength:kRTPHeaderBytes + payload];
        _slotPackets[profile][i] = @[_slots[profile][i]];
        _slotBytes[profile][i] = _slots[profile][i].mutableBytes;
    }
    _slotPayload[profile] = payload;
}

// Tiers are the high-quality levels from 2 up whose row keeps the packet size and changes the bitrate, highest first (R1:
// levels 4, 3, 2)
- (void)makeAdapter {
    struct aptx_config config = _config;
    config.profile = APTX_PROFILE_HQ;
    struct aptx_row start;
    _adapter = nil;
    if (aptx_table_row_for(config, _budget, &start) != APTX_OK) return;
    uint8_t levels[kHighestLevel + 1];
    NSMutableArray<NSNumber *> *kbps = [NSMutableArray array];
    int count = 0;
    uint32_t last = 0;
    for (uint8_t level = kLowestLevel; level <= kHighestLevel; level++) {
        struct aptx_row row;
        if (aptx_table_row_at_level(config, _budget, level, &row) != APTX_OK || row.packet_bytes != start.packet_bytes ||
            (count && row.bitrate == last)) {
            continue;
        }
        levels[count++] = level;
        last = row.bitrate;
        [kbps insertObject:@(row.bitrate / 1000.0) atIndex:0];
    }
    if (count == 0) return;
    int first = 0;
    for (int i = 0; i < count; i++) {
        _tierLevels[i] = levels[count - 1 - i];
        if (_tierLevels[i] > kStartLevel) first = i + 1;
    }
    first = MIN(first, count - 1);
    _adapter = [[BitrateAdapter alloc] initWithName:@"aptX Adaptive" tierKbps:kbps startTier:first key:_guardKey];
}

// The stream's level is the adapter's tier, also when a saved lockout starts the adapter below level 3. Called where no packet
// is under way: at the start, at a switch's reset, and after the start hook
- (void)followAdapter {
    if (!_adapter || !_stream) return;
    aptx_stream_request_level(_stream, _tierLevels[_adapter.tier]);
    aptx_stream_apply_level_now(_stream);
}

- (size_t)framesPerCall { return _framesPerCall; }
- (struct aptx_row)row { return aptx_stream_row(_stream); }
- (size_t)budget { return _budget; }

- (double)bitrateKbps {
    return _stream ? aptx_stream_row(_stream).bitrate / 1000.0 : 0;
}

- (uint16_t)rtpSequence { return _sequence; }
- (void)setRtpSequence:(uint16_t)sequence { _sequence = sequence; }
// Carried over to a replacement encoder like the other codecs. The header itself carries each packet's length in samples
- (uint32_t)rtpTimestamp { return _timestamp; }
- (void)setRtpTimestamp:(uint32_t)timestamp { _timestamp = timestamp; }

// Only a high-quality stream takes levels. During a switch to high quality the reset sets the level from the tier instead
- (void)tickAdaptiveBitrate:(double)dt queueDepth:(NSUInteger)depth {
    if (_adapter && _stream && [_adapter updateWithDepth:depth seconds:dt] && aptx_stream_config(_stream).profile == APTX_PROFILE_HQ) {
        aptx_stream_request_level(_stream, _tierLevels[_adapter.tier]);
    }
}

- (void)braceFor:(double)seconds {
    [_adapter braceFor:seconds];
}

// A fresh stream for every START: no PCM, deficit or predictor state from before the pause, and the start mute and fade-in
// again. A switch in progress ends here, at the profile of the last applied configuration. The RTP sequence keeps counting
- (void)streamWillStart {
    BOOL switching = _stream && Switching(_stream, _config);
    _fade = FadeStartMute;
    _fadeFrame = 0;
    if (_stream && !_encodedSinceStart && !switching) return;
    aptx_stream_free(_stream);
    _stream = aptx_stream_new(_config, _budget);
    if (!_stream) {
        BBLog(@"aptX Adaptive: could not reopen the stream for the restart");
        return;
    }
    [self followAdapter];
    _atPacketBoundary = YES;
    _encodedSinceStart = NO;
    BBLog(@"aptX Adaptive: stream restarted in %@%@ at level %u, opening with the start mute and fade-in", ProfileName(_config.profile),
          switching ? @" (ending the switch in progress)" : @"", aptx_stream_level(_stream));
}

// A preset change between high quality and low latency at the same rate and R level switches in place. Everything the switch
// needs on the media thread (the packet slots, the adapter) is made here, and the media thread runs the fade-out, the silence
// with the reset and the fade-in. Asking for the streaming profile again mid-switch reverses it
- (BOOL)applyConfiguration:(CodecConfiguration *)configuration {
    NSDictionary *p = configuration.parameters;
    if (!_stream || ![configuration.codec isEqualToString:kCodecIDAptXAdaptive] || configuration.sampleRate != _config.sample_rate ||
        [p[@"r2"] boolValue] != (_config.level == APTX_LEVEL_R2)) {
        return NO;
    }
    enum aptx_profile target = [p[@"profile"] intValue] == APTX_PROFILE_LL ? APTX_PROFILE_LL : APTX_PROFILE_HQ;
    if (target == _config.profile) return YES;
    struct aptx_config config = _config;
    config.profile = target;
    struct aptx_row row;
    if (aptx_table_row_for(config, _budget, &row) != APTX_OK || row.packet_bytes + kRTPHeaderBytes > _outMTU) {
        BBLog(@"aptX Adaptive: %@ has no packet that fits the media MTU %u at this rate, opening a new encoder", ProfileName(target), _outMTU);
        return NO;
    }
    [self makeSlotsForProfile:target row:row];
    _config.profile = target;
    BOOL switching = Switching(_stream, _config);
    if (target == APTX_PROFILE_HQ) {
        [self makeAdapter];
        if (!switching && _adapter) aptx_stream_request_level(_stream, _tierLevels[_adapter.tier]);
    } else {
        _adapter = nil;
    }
    [self steerFade:switching];
    if (switching) {
        BBLog(@"aptX Adaptive: switching to %@ in place (%u kbps, %zu-byte packets): fade-out, %u ms of silence with the reset, fade-in",
              ProfileName(target), row.bitrate / 1000, row.packet_bytes, kSwitchSilenceMs);
    } else {
        BBLog(@"aptX Adaptive: back to %@ before the reset, reversing the switch", ProfileName(target));
    }
    return YES;
}

// A new target: fading out or in turns around from the mirrored point, the silence goes straight to the fade-in when the
// stream is already at the target, and the start mute runs into the silence when it is not
- (void)steerFade:(BOOL)switching {
    switch (_fade) {
        case FadeSteady:
            if (switching) {
                _fade = FadeOut;
                _fadeFrame = 0;
            }
            break;
        case FadeStartMute:
            if (switching) {
                _fade = FadeSilence;
                _fadeFrame = 0;
            }
            break;
        case FadeOut:
            if (!switching) {
                _fade = FadeIn;
                _fadeFrame = kFadeFrames - 1 - _fadeFrame;
            }
            break;
        case FadeIn:
            if (switching) {
                _fade = FadeOut;
                _fadeFrame = kFadeFrames - 1 - _fadeFrame;
            }
            break;
        case FadeSilence:
            if (!switching) {
                _fade = FadeIn;
                _fadeFrame = 0;
            }
            break;
    }
}

// In place when the new budget gives the same packets and the same encode block, otherwise a new encoder opens at the new MTU.
// Mid-switch a new encoder opens at the target profile
- (BOOL)applyOutMTU:(uint16_t)outMTU {
    if (!_stream || Switching(_stream, _config)) return NO;
    size_t budget = PacketBudget(outMTU);
    struct aptx_row now, next;
    if (aptx_table_row_for(_config, _budget, &now) != APTX_OK || aptx_table_row_for(_config, budget, &next) != APTX_OK) return NO;
    if (next.packet_bytes != now.packet_bytes || next.packet_bytes + kRTPHeaderBytes > outMTU) return NO;
    if (FramesPerCall(_config.sample_rate, _config.level == APTX_LEVEL_R2, budget) != _framesPerCall) return NO;
    aptx_stream_set_budget(_stream, budget);
    BBLog(@"aptX Adaptive: media MTU %u → %u applied in place, packet budget %zu → %zu bytes", _outMTU, outMTU, _budget, budget);
    _budget = budget;
    _outMTU = outMTU;
    return YES;
}

// The in-place reset to the configured profile at a packet boundary, so packet size, period, timestamp and SSRC change from
// the next packet. Queued PCM (silent by now) is kept. A stream that refuses the row stays where it is and the switch ends
- (void)resetToConfiguredProfile {
    struct aptx_row row;
    if (aptx_table_row_for(_config, _budget, &row) != APTX_OK || aptx_stream_reset(_stream, _config, row) != APTX_OK) {
        _config.profile = aptx_stream_config(_stream).profile;
        return;
    }
    aptx_stream_hold_level(_stream, 0);
    if (_config.profile == APTX_PROFILE_HQ) [self followAdapter];
}

- (void)readPCM:(const uint8_t *)pcm switching:(BOOL)switching {
    size_t frames = _framesPerCall;
    for (size_t i = 0; i < frames * kChannels; i++, pcm += 3) {
        _pcm[i] = (int32_t)((uint32_t)pcm[0] << 8 | (uint32_t)pcm[1] << 16 | (uint32_t)pcm[2] << 24) >> 8;
    }
    for (size_t f = 0; f < frames && _fade != FadeSteady; f++) {
        double gain = NextGain(&_fade, &_fadeFrame, switching, _muteFrames, _silenceFrames);
        for (uint32_t c = 0; c < kChannels; c++) _pcm[f * kChannels + c] = (int32_t)((double)_pcm[f * kChannels + c] * gain);
    }
}

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    if (!_stream) {
        if (error) *error = @"aptX Adaptive stream could not be reopened";
        return nil;
    }
    _encodedSinceStart = YES;
    if (Switching(_stream, _config) && _fade == FadeSilence && _fadeFrame >= _resetFrames && _atPacketBoundary) [self resetToConfiguredProfile];
    BOOL switching = Switching(_stream, _config);
    aptx_stream_hold_level(_stream, switching);
    if (!switching && aptx_stream_pending_level(_stream) >= 0) aptx_stream_apply_level_now(_stream);
    [self readPCM:pcm switching:switching];
    enum aptx_profile profile = aptx_stream_config(_stream).profile;
    size_t samples = aptx_stream_samples_per_packet(_stream) / kChannels;
    uint8_t *bytes = _slotBytes[profile][_nextSlot];
    size_t payload = _slotPayload[profile];
    size_t written = 0;
    int result = aptx_stream_push(_stream, _pcm, _framesPerCall * kChannels, bytes + kRTPHeaderBytes, payload, &written);
    if (result != APTX_OK) {
        if (error) *error = [NSString stringWithFormat:@"aptX Adaptive encoding error %d", result];
        return nil;
    }
    _atPacketBoundary = written > 0;
    if (written == 0) return _noPackets;
    if (written != payload) {
        if (error) *error = [NSString stringWithFormat:@"aptX Adaptive packet of %zu bytes, expected %zu", written, payload];
        return nil;
    }
    uint32_t timestamp = (uint32_t)MIN(samples, (size_t)0xFFFF);
    A2DPWriteRTPHeader(bytes, _sequence++, timestamp, profile == APTX_PROFILE_LL ? kSSRCLowLatency : kSSRCHighQuality, NO);
    _timestamp += timestamp;
    NSArray<NSData *> *packets = _slotPackets[profile][_nextSlot];
    _nextSlot ^= 1;
    return packets;
}

@end

#pragma mark - Codec

@interface AptXAdaptiveCodec : A2DPCodec
@end

@implementation AptXAdaptiveCodec

+ (void)load { [A2DPCodec registerCodecClass:self]; }

- (CodecID)identifier { return kCodecIDAptXAdaptive; }
- (NSString *)displayName { return @"aptX Adaptive"; }
- (NSString *)vendorName { return @"Qualcomm"; }
- (NSInteger)rank { return 20; }
- (BOOL)isPremium { return YES; }
- (NSArray<NSNumber *> *)badgeColors { return @[@0xF7872E, @0xE5457A]; }
- (NSString *)credit { return @"aptX Adaptive encoder by AKS-Logic (Prateek Mittal) · MIT"; }
- (NSString *)trademark { return @"aptX is a trademark of Qualcomm Technologies, Inc."; }
- (NSURL *)creditURL { return [NSURL URLWithString:@"https://github.com/AKS-LOGIC/aptx-adaptive-linux"]; }

- (NSArray<CodecPreset *> *)presets {
    return @[
        [CodecPreset adaptivePresetWithID:kPresetAdaptive kbps:427 kbps44:427 minimumKbps:318],
        [CodecPreset presetWithID:kPresetLowLatency name:@"Low latency" kbps:265 kbps44:265],
    ];
}

- (NSInteger)defaultPresetID { return kPresetAdaptive; }

// The Bowers & Wilkins Px7 S2e's capabilities (R1, 48 kHz, stereo and joint stereo)
- (NSData *)fullCapabilityElement {
    uint8_t element[kElementBytes] = {
        0x00, 0xFF, 0xD7, 0x00, 0x00, 0x00, 0xAD, 0x00, 0x19, 0x0A, 0x37, 0x6A, 0x00, 0xAF, 0x64, 0x4B, 0x00, 0x00, 0xAA,
    };
    return [NSData dataWithBytes:element length:sizeof element];
}

- (BOOL)matchesElement:(NSData *)element {
    return A2DPIsVendorElement(element, kAptxAdaptiveVendorID, kAptxAdaptiveCodecID, kElementBytes);
}

- (NSArray<NSNumber *> *)sampleRatesInCapability:(NSData *)element {
    const uint8_t *bytes = element.bytes;
    if (!ChannelMode(bytes)) return @[];
    NSMutableArray<NSNumber *> *rates = [NSMutableArray array];
    if (RateBits(bytes, 48000)) [rates addObject:@48000];
    if (RateBits(bytes, 96000)) [rates addObject:@96000];
    return rates;
}

// R2 headsets that need source type 0 restart or stay silent on type 2, so R2 is used only when the user picked aptX Adaptive
- (CodecConfiguration *)configurationForCapability:(NSData *)element sampleRate:(double)rate options:(CodecOptions *)options {
    const uint8_t *capability = element.bytes;
    uint8_t rateBits = RateBits(capability, rate);
    uint8_t mode = ChannelMode(capability);
    BOOL r2 = IsR2(capability);
    if (!rateBits || !mode || (r2 && ![options.preferredCodec isEqualToString:self.identifier])) return nil;
    CodecPreset *preset = [self presetForOptions:options];
    enum aptx_profile profile = preset.identifier == kPresetLowLatency && rate == 48000 ? APTX_PROFILE_LL : APTX_PROFILE_HQ;

    NSMutableData *config = [NSMutableData dataWithLength:element.length];
    uint8_t *bytes = config.mutableBytes;
    memcpy(bytes, capability, kRateByte);
    bytes[0] = kMediaAudio << 4;
    bytes[kRateByte] = rateBits | kSourceTypeHost;
    bytes[kChannelByte] = mode;
    if (r2) {
        memcpy(bytes + kDataByte, kR2Data, sizeof kR2Data);
        bytes[kBitsByte] = kR2Bits24;
    } else {
        memcpy(bytes + kDataByte, capability + kDataByte, kDataEnd - kDataByte);
        for (size_t i = 0; i < sizeof kLatencyDefaults; i++) {
            if (bytes[kDataByte + i] == 0) bytes[kDataByte + i] = kLatencyDefaults[i];
        }
        bytes[kDataByte] = MAX(bytes[kDataByte], kMinimumLowLatency);
    }

    double kbps = NominalKbps(StreamConfig(profile, rate, r2));
    NSString *quality = profile == APTX_PROFILE_LL ? [NSString stringWithFormat:@"low latency, %.0f kbps", kbps]
                                                  : [NSString stringWithFormat:@"high quality, adaptive bitrate up to %.0f kbps", kbps];
    NSString *summary = [NSString stringWithFormat:@"aptX Adaptive %@ %g kHz/24-bit %@, %@", r2 ? @"R2" : @"R1", rate / 1000,
                         mode == kChannelStereo ? @"stereo" : @"joint stereo", quality];
    NSDictionary *parameters = @{ @"profile": @(profile), @"r2": @(r2), @"preset": @(preset.identifier) };
    return [[CodecConfiguration alloc] initWithCodec:self.identifier element:config sampleRate:rate bitsPerSample:24
                                         nominalKbps:kbps summary:summary parameters:parameters];
}

- (BOOL)prefersLowLatencyCaptureForConfiguration:(CodecConfiguration *)configuration {
    return [configuration.parameters[@"profile"] intValue] == APTX_PROFILE_LL;
}

- (A2DPOutputDelay)outputDelayForConfiguration:(CodecConfiguration *)configuration deviceID:(A2DPDeviceID)deviceID {
    if (configuration.sampleRate != 48000) return (A2DPOutputDelay){0};
    BOOL lowLatency = [self prefersLowLatencyCaptureForConfiguration:configuration];
    BOOL px7S2e = deviceID.vendorSource == 1 && deviceID.vendor == 0x19B5 && deviceID.product == 0x0030 &&
                  ![configuration.parameters[@"r2"] boolValue];
    return (A2DPOutputDelay){
        .senderMs = lowLatency ? 7 : 20,
        .calibratedHeadsetMs = px7S2e ? (lowLatency ? 80 : 200) : 0,
    };
}

- (id<A2DPEncoder>)encoderForConfiguration:(CodecConfiguration *)configuration outMTU:(uint16_t)outMTU options:(CodecOptions *)options error:(NSString **)error {
    NSDictionary *p = configuration.parameters;
    enum aptx_profile profile = [p[@"profile"] intValue] == APTX_PROFILE_LL ? APTX_PROFILE_LL : APTX_PROFILE_HQ;
    BOOL r2 = [p[@"r2"] boolValue];
    AptXAdaptiveEncoder *encoder = [[AptXAdaptiveEncoder alloc] initWithConfig:StreamConfig(profile, configuration.sampleRate, r2) outMTU:outMTU
                                                                      guardKey:A2DPGuardKey(self.identifier, options) error:error];
    if (!encoder) return nil;
    struct aptx_row row = encoder.row;
    BBLog(@"aptX Adaptive stream parameters: %@ %@ at %g kHz, %u kbps, %u ms (%u samples per channel), %zu-byte packets (%zu with RTP), "
          @"media MTU %u, packet budget %zu bytes, %zu frames per encode call", r2 ? @"R2" : @"R1", ProfileName(profile),
          configuration.sampleRate / 1000, row.bitrate / 1000, row.period_ms, row.samples_per_channel, row.packet_bytes,
          row.packet_bytes + kRTPHeaderBytes, outMTU, encoder.budget, encoder.framesPerCall);
    if (r2) BBLog(@"aptX Adaptive: these headphones have an R2 decoder, untested with this sender (source type 2)");
    if ([p[@"preset"] integerValue] == kPresetLowLatency && profile == APTX_PROFILE_HQ) {
        BBLog(@"aptX Adaptive: Low latency is not available at %g kHz, streaming in high quality", configuration.sampleRate / 1000);
    }
    return encoder;
}

@end
