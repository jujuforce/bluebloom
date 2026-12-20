// aptX Adaptive offline test (Engine/CodecAptXAdaptive.m through the codec registry, no headphones): configuration bytes for
// the Px7 S2e (R1) and for R2 headsets, the sample rates offered, RTP header, packet sizes and timestamps for R1 and R2 at 48 and
// 96 kHz, payload bytes equal to the vendored encoder's own stream fed the same PCM with the start mute and fade-in (so the
// first 20 ms are silent and the next 4800 frames follow the raised-cosine curve), a fresh stream after streamWillStart,
// BitrateAdapter moving the level ladder (with slow recovery pinned off) and braceFor:, the start level following a saved
// lockout, applyConfiguration: in place for the same rate and R level, the HQ and LL switch in place (fade-out, silence, reset
// at a packet boundary, fade-in, reversal, level hold, a restart during a switch), MTU refusals, and no allocation on the encode
// path, also across a whole switch: the malloc-family entries of every malloc zone are swapped for counters that count only on
// this thread, with a control allocation through Foundation.
// bazel test //tools/codectest:aptx_adaptive_stream (or bazel run). Exit code is 0 when everything passes.
// APTX_TEST_VERBOSE=1 also prints the engine log.

#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <malloc/malloc.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>

#import "A2DPCodec.h"
#import "BBExperiments.h"
#import "BBLog.h"
#import "Coexistence.h"
#import "PCMSource.h"
// The vendored header mixes _Nullable with unannotated pointers, and objc_library passes its include path as -I, not -isystem
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#include "aptx_clean.h"
#pragma clang diagnostic pop

static CodecID const kAptxAdaptive = @"aptx-adaptive";
static const NSInteger kAdaptive = 0;
static const NSInteger kLowLatency = 1;
static const uint32_t kFade = 4800;

static int gFailures;
static NSMutableArray<NSString *> *gLog;
static NSLock *gLogLock;

static void Check(BOOL ok, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
static void Check(BOOL ok, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    printf("  [%s] %s\n", ok ? "PASS" : "FAIL", text.UTF8String);
    if (!ok) gFailures++;
}

static BOOL LogContains(NSString *text) {
    [gLogLock lock];
    BOOL found = NO;
    for (NSString *line in gLog) found = found || [line containsString:text];
    [gLogLock unlock];
    return found;
}

static NSString *Hex(NSData *data) {
    return BBHex(data.bytes, data.length);
}

#pragma mark - Elements

static NSData *Element(const uint8_t *vendor, size_t length) {
    NSMutableData *element = [NSMutableData dataWithLength:42];
    uint8_t *bytes = element.mutableBytes;
    bytes[1] = 0xFF;
    memcpy(bytes + 2, vendor, length);
    return element;
}

static NSData *Px7Caps(void) {
    static const uint8_t caps[] = { 0xD7, 0x00, 0x00, 0x00, 0xAD, 0x00, 0x19, 0x0A, 0x37, 0x6A, 0x00, 0xAF, 0x64, 0x4B, 0x00, 0x00, 0xAA };
    return Element(caps, sizeof caps);
}

static NSData *R1Caps(uint8_t channels, const uint8_t latency[4]) {
    uint8_t caps[] = { 0xD7, 0x00, 0x00, 0x00, 0xAD, 0x00, 0x19, channels, latency[0], latency[1], latency[2], latency[3], 0x64, 0x4B, 0x00, 0x00, 0xAA };
    return Element(caps, sizeof caps);
}

static NSData *R2Caps(uint8_t rates) {
    uint8_t caps[] = { 0xD7, 0x00, 0x00, 0x00, 0xAD, 0x00, rates, 0x0A, 0x3C, 0x50, 0x64, 0x64, 0x00, 0x00, 0x00, 0x01, 0xAA, 0x00, 0x00, 0x0F };
    return Element(caps, sizeof caps);
}

static CodecOptions *Options(NSInteger preset, BOOL preferred, NSString *address) {
    CodecOptions *options = [CodecOptions new];
    options.presets = @{ kAptxAdaptive: @(preset) };
    options.preferredCodec = preferred ? kAptxAdaptive : nil;
    options.deviceAddress = address;
    return options;
}

static A2DPCodec *Codec(void) {
    return [A2DPCodec codecWithID:kAptxAdaptive];
}

#pragma mark - PCM and the reference stream

typedef struct {
    double rate;
    uint64_t frame;
} Tone;

// Left 440 Hz, right 660 Hz at half scale, as 24-bit little-endian bytes for the encoder and as int32 for the reference
static void ToneFill(Tone *tone, size_t frames, uint8_t *bytes, int32_t *values) {
    for (size_t f = 0; f < frames; f++) {
        double t = (double)(tone->frame + f) / tone->rate;
        int32_t sample[2] = { (int32_t)lround(sin(2 * M_PI * 440 * t) * 0.5 * 8388607), (int32_t)lround(sin(2 * M_PI * 660 * t) * 0.5 * 8388607) };
        for (int c = 0; c < 2; c++) {
            values[f * 2 + c] = sample[c];
            uint8_t *p = bytes + f * kPCMBytesPerSample + c * 3;
            p[0] = (uint8_t)sample[c];
            p[1] = (uint8_t)(sample[c] >> 8);
            p[2] = (uint8_t)(sample[c] >> 16);
        }
    }
    tone->frame += frames;
}

// The vendored stream on its own, fed the same PCM with the start mute (rate / 50 frames) and the 4800-frame fade-in of
// gain 0.5 * (1 - cos(pi * (j + 1) / 4801)) applied here, truncated toward zero
typedef struct {
    struct aptx_stream *stream;
    uint32_t frame;
    uint32_t mute;
    BOOL fade;
} Reference;

static Reference ReferenceOpen(struct aptx_config config, uint16_t mtu, uint8_t level, BOOL fade) {
    Reference reference = { aptx_stream_new(config, aptx_packet_budget(mtu - 4)), 0, config.sample_rate / 50, fade };
    if (reference.stream && level) {
        aptx_stream_request_level(reference.stream, level);
        aptx_stream_apply_level_now(reference.stream);
    }
    return reference;
}

static NSData *ReferencePush(Reference *reference, const int32_t *pcm, size_t frames) {
    int32_t block[2 * 192];
    for (size_t f = 0; f < frames; f++, reference->frame++) {
        double gain = 1;
        if (reference->fade && reference->frame < reference->mute) gain = 0;
        else if (reference->fade && reference->frame < reference->mute + kFade) {
            double x = (double)(reference->frame - reference->mute + 1) / (double)(kFade + 1);
            gain = 0.5 * (1.0 - cos(M_PI * x));
        }
        for (int c = 0; c < 2; c++) block[f * 2 + c] = gain == 1 ? pcm[f * 2 + c] : (int32_t)((double)pcm[f * 2 + c] * gain);
    }
    uint8_t out[APTX_CLEAN_MAX_PACKET];
    size_t written = 0;
    if (aptx_stream_push(reference->stream, block, frames * 2, out, sizeof out, &written) != APTX_OK || written == 0) return nil;
    return [NSData dataWithBytes:out length:written];
}

#pragma mark - Encoding

typedef struct {
    size_t calls;
    size_t packets;
    size_t payloadMismatches;   // packets whose payload differs from the reference, or emitted when it emitted none
    size_t badHeaders;          // V=2, no marker, payload type 96 (bytes 80 60) not seen
    BOOL sequenceContinuous;
    uint16_t firstSequence;
    BOOL sameLength, sameTimestamp, sameSSRC;
    size_t length;
    uint32_t timestamp;
    uint32_t ssrc;
    NSString *error;
    NSData *first;
} Run;

static uint32_t ReadBE32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

// Encode calls of the tone. Each packet goes to inspect and is compared with the reference, when given
static Run Encode(id<A2DPEncoder> encoder, Tone *tone, size_t calls, Reference *reference, void (^inspect)(NSData *packet)) {
    Run run = { .sequenceContinuous = YES, .sameLength = YES, .sameTimestamp = YES, .sameSSRC = YES };
    size_t frames = encoder.framesPerCall;
    NSMutableData *bytes = [NSMutableData dataWithLength:frames * kPCMBytesPerSample];
    int32_t *values = calloc(frames * 2, sizeof(int32_t));
    uint16_t expected = 0;
    for (size_t i = 0; i < calls; i++) @autoreleasepool {
        ToneFill(tone, frames, bytes.mutableBytes, values);
        NSString *error = nil;
        NSArray<NSData *> *packets = [encoder encode:bytes.bytes error:&error];
        run.calls++;
        if (!packets) {
            run.error = error ?: @"no packets and no error";
            break;
        }
        NSData *expectedPayload = reference ? ReferencePush(reference, values, frames) : nil;
        if (reference && packets.count != (expectedPayload ? 1 : 0)) run.payloadMismatches++;
        for (NSData *packet in packets) {
            const uint8_t *p = packet.bytes;
            uint16_t sequence = (uint16_t)(p[2] << 8 | p[3]);
            uint32_t timestamp = ReadBE32(p + 4), ssrc = ReadBE32(p + 8);
            if (run.packets == 0) {
                run.first = [packet copy];
                run.firstSequence = sequence;
                run.length = packet.length;
                run.timestamp = timestamp;
                run.ssrc = ssrc;
            } else {
                if (sequence != expected) run.sequenceContinuous = NO;
                if (packet.length != run.length) run.sameLength = NO;
                if (timestamp != run.timestamp) run.sameTimestamp = NO;
                if (ssrc != run.ssrc) run.sameSSRC = NO;
            }
            expected = (uint16_t)(sequence + 1);
            if (p[0] != 0x80 || p[1] != 0x60) run.badHeaders++;
            if (expectedPayload && ![[packet subdataWithRange:NSMakeRange(12, packet.length - 12)] isEqualToData:expectedPayload]) {
                run.payloadMismatches++;
            }
            if (inspect) inspect(packet);
            run.packets++;
        }
    }
    free(values);
    return run;
}

static id<A2DPEncoder> MakeEncoder(NSData *caps, double rate, NSInteger preset, BOOL preferred, uint16_t mtu, NSString *address,
                                   NSString **error) {
    CodecOptions *options = Options(preset, preferred, address);
    CodecConfiguration *configuration = [Codec() configurationForCapability:caps sampleRate:rate options:options];
    if (!configuration) {
        if (error) *error = @"no configuration";
        return nil;
    }
    return [Codec() encoderForConfiguration:configuration outMTU:mtu options:options error:error];
}

#pragma mark - Tests

static void TestRegistration(void) {
    printf("registration\n");
    A2DPCodec *codec = Codec();
    Check(codec != nil, @"aptx-adaptive is registered");
    Check(codec && [A2DPCodec codecForElement:Px7Caps()] == codec, @"the Px7 S2e element (D7/AD) is recognized as aptX Adaptive");
    Check([codec.fullCapabilityElement isEqualToData:Px7Caps()], @"fullCapabilityElement is the Px7 S2e caps: %@", Hex(codec.fullCapabilityElement));
    Check(codec.rank == 20 && codec.isPremium, @"rank 20, premium");
    NSArray<CodecPreset *> *presets = codec.presets;
    Check(presets.count == 2 && presets[0].adaptive && presets[0].kbps == 427 && presets[0].minimumKbps == 318 &&
          codec.defaultPresetID == presets[0].identifier, @"default preset Adaptive, 427 kbps down to 318");
    Check(presets.count == 2 && !presets[1].adaptive && [presets[1].name isEqualToString:@"Low latency"] && presets[1].kbps == 265 &&
          presets[1].kbps44 == 265, @"Low latency preset, 265 kbps");
    Check([codec.credit isEqualToString:@"aptX Adaptive encoder by AKS-Logic (Prateek Mittal) · MIT"] &&
          [codec.creditURL.absoluteString isEqualToString:@"https://github.com/AKS-LOGIC/aptx-adaptive-linux"] &&
          [codec.trademark isEqualToString:@"aptX is a trademark of Qualcomm Technologies, Inc."], @"credit line, link and trademark");
}

static void TestR1Configuration(void) {
    printf("R1 configuration\n");
    A2DPCodec *codec = Codec();
    NSData *px7 = Px7Caps();
    Check([[codec sampleRatesInCapability:px7] isEqualToArray:@[@48000]], @"Px7 S2e: 48 kHz only (%@)",
          [[codec sampleRatesInCapability:px7] componentsJoinedByString:@","]);
    static const uint8_t expectedVendor[] = { 0xD7, 0x00, 0x00, 0x00, 0xAD, 0x00, 0x12, 0x02, 0x50, 0x6A, 0x64, 0xAF, 0x64, 0x4B, 0x00, 0x00, 0xAA };
    NSData *expected = Element(expectedVendor, sizeof expectedVendor);
    for (NSNumber *preset in @[@(kAdaptive), @(kLowLatency)]) {
        CodecConfiguration *configuration = [codec configurationForCapability:px7 sampleRate:48000 options:Options(preset.integerValue, NO, nil)];
        Check([configuration.element isEqualToData:expected], @"preset %@: configuration %@", preset, Hex(configuration.element));
    }
    Check([codec configurationForCapability:px7 sampleRate:44100 options:Options(kAdaptive, NO, nil)] == nil, @"no 44.1 kHz configuration");
    Check([codec configurationForCapability:px7 sampleRate:96000 options:Options(kAdaptive, YES, nil)] == nil, @"no 96 kHz configuration for R1");

    static const uint8_t zero[4] = { 0, 0, 0, 0 };
    const uint8_t *e = [codec configurationForCapability:R1Caps(0x0A, zero) sampleRate:48000 options:Options(kAdaptive, NO, nil)].element.bytes;
    Check(e && e[10] == 0x50 && e[11] == 0x64 && e[12] == 0x64 && e[13] == 0x64, @"zero target latencies become 50 64 64 64");
    static const uint8_t low[4] = { 0x20, 0x11, 0x22, 0x33 };
    e = [codec configurationForCapability:R1Caps(0x08, low) sampleRate:48000 options:Options(kAdaptive, NO, nil)].element.bytes;
    Check(e && e[10] == 0x50 && e[11] == 0x11 && e[12] == 0x22 && e[13] == 0x33, @"low-latency byte 0x20 raised to 0x50, others kept");
    Check(e && e[9] == 0x08, @"joint stereo when stereo is not listed");
    Check([codec sampleRatesInCapability:R1Caps(0x01, low)].count == 0, @"no rates without stereo or joint stereo");
}

static void TestR2Configuration(void) {
    printf("R2 configuration\n");
    A2DPCodec *codec = Codec();
    struct { uint8_t rates; NSArray *expected; } cases[] = {
        { 0x51, @[@48000] },             // Bose QC Ultra: 0x40 and 0x01 besides 48 kHz, rejects 96 kHz
        { 0xD1, @[@48000, @96000] },     // EarFun Air Pro 4+: 0x80
        { 0x71, @[@48000, @96000] },     // MOMENTUM True Wireless 5: 0x20
        { 0x18, @[@48000] },             // 0x08, 44.1 kHz in the Android header
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        NSArray *rates = [codec sampleRatesInCapability:R2Caps(cases[i].rates)];
        Check([rates isEqualToArray:cases[i].expected], @"rate byte 0x%02X: %@", cases[i].rates, [rates componentsJoinedByString:@","]);
    }
    static const uint8_t block[] = { 0x50, 0x64, 0x64, 0x64, 0xFF, 0xFF, 0x00, 0x01, 0x92, 0x00, 0x00, 0x0F, 0x02, 0x03, 0x03, 0x03, 0x00, 0xAA, 0x02 };
    for (NSNumber *preset in @[@(kAdaptive), @(kLowLatency)]) {
        NSData *caps = R2Caps(0xD1);
        CodecConfiguration *configuration = [codec configurationForCapability:caps sampleRate:48000 options:Options(preset.integerValue, YES, nil)];
        const uint8_t *e = configuration.element.bytes;
        BOOL rest = YES;
        for (size_t i = 29; e && i < configuration.element.length; i++) rest = rest && e[i] == 0;
        Check(e && configuration.element.length == caps.length && e[8] == 0x12 && e[9] == 0x02 && memcmp(e + 10, block, sizeof block) == 0 && rest,
              @"preset %@, 48 kHz: %@", preset, Hex(configuration.element));
    }
    CodecConfiguration *hi = [codec configurationForCapability:R2Caps(0xD1) sampleRate:96000 options:Options(kAdaptive, YES, nil)];
    Check(hi && ((const uint8_t *)hi.element.bytes)[8] == 0xA2, @"96 kHz configured as rate byte 0xA2");
    Check([codec configurationForCapability:R2Caps(0x51) sampleRate:96000 options:Options(kAdaptive, YES, nil)] == nil,
          @"no 96 kHz when the rate byte has neither 0x80 nor 0x20");
    Check([codec configurationForCapability:R2Caps(0x58) sampleRate:44100 options:Options(kAdaptive, YES, nil)] == nil, @"no 44.1 kHz");
    Check([codec configurationForCapability:R2Caps(0xD1) sampleRate:48000 options:Options(kAdaptive, NO, nil)] == nil &&
          [codec configurationForCapability:R2Caps(0xD1) sampleRate:96000 options:Options(kAdaptive, NO, nil)] == nil,
          @"without aptX Adaptive picked for the device, no R2 configuration");
}

static void CheckStream(NSString *name, NSData *caps, double rate, NSInteger preset, BOOL preferred, uint16_t mtu, size_t framesPerCall,
                        size_t length, uint32_t timestamp, uint32_t ssrc, struct aptx_config config) {
    NSString *error = nil;
    id<A2DPEncoder> encoder = MakeEncoder(caps, rate, preset, preferred, mtu, nil, &error);
    if (!encoder) {
        Check(NO, @"%@ at MTU %u: encoder failed (%@)", name, mtu, error);
        return;
    }
    encoder.rtpSequence = 0xFFF0;
    Tone tone = { rate, 0 };
    Reference reference = ReferenceOpen(config, mtu, 0, YES);
    Run run = Encode(encoder, &tone, (size_t)(rate * 2 / framesPerCall), &reference, nil);
    aptx_stream_free(reference.stream);
    Check(run.error == nil && encoder.framesPerCall == framesPerCall && run.packets > 50 && run.badHeaders == 0 && run.sameLength &&
          run.length == length && run.sameTimestamp && run.timestamp == timestamp && run.sameSSRC && run.ssrc == ssrc &&
          run.sequenceContinuous && run.firstSequence == 0xFFF0,
          @"%@ at MTU %u: framesPerCall %zu, %zu packets of %zu bytes, header %@, timestamp 0x%08X, SSRC 0x%02X, sequence from 0xFFF0 %@%@",
          name, mtu, encoder.framesPerCall, run.packets, run.length, run.first ? Hex([run.first subdataWithRange:NSMakeRange(0, 2)]) : @"-",
          run.timestamp, run.ssrc, run.sequenceContinuous ? @"continuous" : @"broken", run.error ? [@", error: " stringByAppendingString:run.error] : @"");
    Check(run.payloadMismatches == 0 && run.packets > 0, @"%@ at MTU %u: payload equals aptx_stream_push for the same PCM with the start mute "
          @"and fade-in (%zu of %zu packets differ)", name, mtu, run.payloadMismatches, run.packets);
}

static void TestPackets(void) {
    printf("packets\n");
    struct aptx_config r1hq = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R1 }, r1ll = { APTX_PROFILE_LL, 48000, 2, APTX_LEVEL_R1 };
    struct aptx_config r2hq = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R2 }, r2ll = { APTX_PROFILE_LL, 48000, 2, APTX_LEVEL_R2 };
    struct aptx_config r2hq96 = { APTX_PROFILE_HQ, 96000, 2, APTX_LEVEL_R2 };
    for (NSNumber *mtu in @[@895, @675]) {
        uint16_t m = mtu.unsignedShortValue;
        CheckStream(@"R1 HQ", Px7Caps(), 48000, kAdaptive, NO, m, 96, 668, 0x2A0, 0xA3, r1hq);
        CheckStream(@"R1 LL", Px7Caps(), 48000, kLowLatency, NO, m, 96, 360, 0x1E0, 0xA1, r1ll);
        CheckStream(@"R2 48 kHz HQ", R2Caps(0xD1), 48000, kAdaptive, YES, m, 48, 668, 0x390, 0xA3, r2hq);
        CheckStream(@"R2 48 kHz LL", R2Caps(0xD1), 48000, kLowLatency, YES, m, 48, 360, 0x1E0, 0xA1, r2ll);
        CheckStream(@"R2 96 kHz HQ", R2Caps(0xD1), 96000, kAdaptive, YES, m, 96, 668, 0x5A0, 0xA3, r2hq96);
    }
    [gLogLock lock];
    [gLog removeAllObjects];
    [gLogLock unlock];
    CheckStream(@"R2 96 kHz with Low latency picked", R2Caps(0xD1), 96000, kLowLatency, YES, 895, 96, 668, 0x5A0, 0xA3, r2hq96);
    Check(LogContains(@"Low latency is not available at 96 kHz"), @"Low latency at 96 kHz streams high quality and says so in the log");
    Check(LogContains(@"R2 decoder, untested"), @"R2 headphones are logged as untested");

    // The comparison above is not vacuous: without the fade the first packet differs
    NSString *error = nil;
    id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, nil, &error);
    Tone tone = { 48000, 0 };
    Reference plain = ReferenceOpen(r1hq, 895, 0, NO);
    Run run = Encode(encoder, &tone, 20, &plain, nil);
    aptx_stream_free(plain.stream);
    Check(run.packets > 0 && run.payloadMismatches > 0, @"a reference without the start mute and fade-in differs (%zu of %zu packets)",
          run.payloadMismatches, run.packets);

    // The first packet (672 frames) lies inside the 960-frame mute: a tone and silence give the same bytes
    NSData *(^firstPacket)(BOOL) = ^NSData *(BOOL silent) {
        NSString *message = nil;
        id<A2DPEncoder> e = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, nil, &message);
        NSMutableData *pcm = [NSMutableData dataWithLength:e.framesPerCall * kPCMBytesPerSample];
        int32_t values[2 * 96];
        Tone t = { 48000, 0 };
        for (int i = 0; i < 20; i++) {
            if (!silent) ToneFill(&t, e.framesPerCall, pcm.mutableBytes, values);
            NSArray<NSData *> *packets = [e encode:pcm.bytes error:&message];
            if (packets.count) return [packets.firstObject copy];
        }
        return nil;
    };
    NSData *tonePacket = firstPacket(NO), *silentPacket = firstPacket(YES);
    Check(tonePacket && [tonePacket isEqualToData:silentPacket], @"the first 20 ms are silent: the first packet of a tone equals that of silence");
}

static void TestStreamWillStart(void) {
    printf("streamWillStart\n");
    NSString *error = nil;
    id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, @"00:00:00:00:00:01", &error);
    Tone tone = { 48000, 0 };
    Run before = Encode(encoder, &tone, 500, NULL, nil);
    [encoder tickAdaptiveBitrate:0.6 queueDepth:3];
    Run lowered = Encode(encoder, &tone, 37, NULL, nil);
    uint16_t next = encoder.rtpSequence;
    Check(before.packets > 0 && lowered.packets > 0 && next == (uint16_t)(before.packets + lowered.packets),
          @"%zu packets before the restart, the last ones at level 2", before.packets + lowered.packets);
    [encoder streamWillStart];
    struct aptx_config r1hq = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R1 };
    Reference fresh = ReferenceOpen(r1hq, 895, 2, YES);
    Run after = Encode(encoder, &tone, 500, &fresh, nil);
    aptx_stream_free(fresh.stream);
    Check(after.packets > 0 && after.payloadMismatches == 0, @"after streamWillStart the payload equals a new stream at level 2 fed only the "
          @"new PCM, opening with 20 ms of silence and the fade-in (%zu of %zu packets differ)", after.payloadMismatches, after.packets);
    Check(after.firstSequence == next && after.sequenceContinuous, @"sequence continues: first packet %u, expected %u", after.firstSequence, next);
    Check(after.timestamp == 0x300 && after.sameTimestamp, @"the new stream starts at the adapter's level 2 (timestamp 0x%X)", after.timestamp);
    [encoder streamWillStart];
    [encoder streamWillStart];
    Run again = Encode(encoder, &tone, 50, NULL, nil);
    Check(again.packets > 0 && again.firstSequence == (uint16_t)(next + after.packets), @"a second restart also keeps the sequence counting");
}

// Timestamps of packets encoded after a tier change: at most one packet already under way keeps the old period
static BOOL Follows(NSArray<NSNumber *> *timestamps, uint32_t from, uint32_t to) {
    NSUInteger i = 0;
    if (i < timestamps.count && timestamps[i].unsignedIntValue == from) i++;
    if (i == timestamps.count) return NO;
    for (; i < timestamps.count; i++) {
        if (timestamps[i].unsignedIntValue != to) return NO;
    }
    return YES;
}

static NSArray<NSNumber *> *Timestamps(id<A2DPEncoder> encoder, Tone *tone, size_t calls) {
    NSMutableArray<NSNumber *> *timestamps = [NSMutableArray array];
    Encode(encoder, tone, calls, NULL, ^(NSData *packet) { [timestamps addObject:@(ReadBE32((const uint8_t *)packet.bytes + 4))]; });
    return timestamps;
}

static void TestAdaptiveBitrate(void) {
    printf("adaptive bitrate (slow recovery off)\n");
    NSString *address = @"00:00:00:00:00:02";
    @autoreleasepool {
        NSString *error = nil;
        id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, address, &error);
        Tone tone = { 48000, 0 };
        NSArray<NSNumber *> *start = Timestamps(encoder, &tone, 100);
        Check(start.count > 0 && start.firstObject.unsignedIntValue == 0x2A0 && encoder.bitrateKbps == 364,
              @"starts at level 3: 364 kbps, timestamp 0x2A0");
        for (int i = 0; i < 300; i++) [encoder tickAdaptiveBitrate:0.002 queueDepth:0];
        [encoder tickAdaptiveBitrate:0.002 queueDepth:3];
        NSArray<NSNumber *> *down = Timestamps(encoder, &tone, 100);
        Check(Follows(down, 0x2A0, 0x300) && encoder.bitrateKbps == 318, @"a queue of 3 moves level 3 to 2: 318 kbps, timestamp 0x300 from the next packet (%@)",
              [[down subarrayWithRange:NSMakeRange(0, MIN(4, down.count))] componentsJoinedByString:@","]);
        for (int i = 0; i < 3900; i++) [encoder tickAdaptiveBitrate:0.002 queueDepth:0];
        NSArray<NSNumber *> *held = Timestamps(encoder, &tone, 50);
        Check(held.count > 0 && Follows(held, 0x300, 0x300), @"7.8 clear seconds: still level 2");
        for (int i = 0; i < 150; i++) [encoder tickAdaptiveBitrate:0.002 queueDepth:0];
        NSArray<NSNumber *> *up = Timestamps(encoder, &tone, 100);
        Check(Follows(up, 0x300, 0x2A0) && encoder.bitrateKbps == 364, @"8 clear seconds move it back to level 3, timestamp 0x2A0");
        // The raise fails within 3 s: level 3 is locked out for 30 s, saved for these headphones when the encoder goes
        for (int i = 0; i < 300; i++) [encoder tickAdaptiveBitrate:0.002 queueDepth:0];
        [encoder tickAdaptiveBitrate:0.002 queueDepth:3];
        NSArray<NSNumber *> *again = Timestamps(encoder, &tone, 100);
        Check(Follows(again, 0x2A0, 0x300) && LogContains(@"aptX Adaptive adaptive bitrate: link cannot sustain 364 kbps"),
              @"a drop within 3 s of the raise locks level 3 out");
    }
    @autoreleasepool {
        NSString *error = nil;
        id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, @"00:00:00:00:00:06", &error);
        Tone tone = { 48000, 0 };
        NSArray<NSNumber *> *start = Timestamps(encoder, &tone, 50);
        [encoder braceFor:5];
        [encoder tickAdaptiveBitrate:0.002 queueDepth:0];
        NSArray<NSNumber *> *braced = Timestamps(encoder, &tone, 100);
        Check(start.count > 0 && Follows(start, 0x2A0, 0x2A0) && Follows(braced, 0x2A0, 0x300) && encoder.bitrateKbps == 318,
              @"braceFor: and one clear tick move level 3 to 2, timestamp 0x300 from the next packet");
    }
    NSString *error = nil;
    id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, address, &error);
    Tone tone = { 48000, 0 };
    NSArray<NSNumber *> *start = Timestamps(encoder, &tone, 100);
    Check(start.count > 0 && Follows(start, 0x300, 0x300) && encoder.bitrateKbps == 318,
          @"a new encoder for the same headphones starts at the saved lockout's level 2, as its adapter does (timestamp 0x%X)",
          start.firstObject.unsignedIntValue);
    id<A2DPEncoder> other = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, @"00:00:00:00:00:03", &error);
    NSArray<NSNumber *> *otherStart = Timestamps(other, &tone, 30);
    Check(otherStart.count > 0 && otherStart.firstObject.unsignedIntValue == 0x2A0, @"other headphones still start at level 3");
    id<A2DPEncoder> ll = MakeEncoder(Px7Caps(), 48000, kLowLatency, NO, 895, @"00:00:00:00:00:04", &error);
    [ll tickAdaptiveBitrate:0.6 queueDepth:6];
    NSArray<NSNumber *> *llStamps = Timestamps(ll, &tone, 100);
    Check(llStamps.count > 0 && Follows(llStamps, 0x1E0, 0x1E0), @"low latency has no levels: a backlog changes nothing");
}

static void TestApplyConfiguration(void) {
    printf("applyConfiguration\n");
    A2DPCodec *codec = Codec();
    NSString *error = nil;
    CodecConfiguration *hi = [codec configurationForCapability:R2Caps(0xD1) sampleRate:96000 options:Options(kAdaptive, YES, nil)];
    CodecConfiguration *hiLow = [codec configurationForCapability:R2Caps(0xD1) sampleRate:96000 options:Options(kLowLatency, YES, nil)];
    id<A2DPEncoder> hiEncoder = [codec encoderForConfiguration:hi outMTU:895 options:Options(kAdaptive, YES, nil) error:&error];
    Check(hiEncoder && [hiEncoder applyConfiguration:hiLow], @"96 kHz, Adaptive to Low latency (high quality either way): applied in place");

    CodecConfiguration *hq = [codec configurationForCapability:Px7Caps() sampleRate:48000 options:Options(kAdaptive, NO, nil)];
    CodecConfiguration *ll = [codec configurationForCapability:Px7Caps() sampleRate:48000 options:Options(kLowLatency, NO, nil)];
    id<A2DPEncoder> hqEncoder = [codec encoderForConfiguration:hq outMTU:895 options:Options(kAdaptive, NO, nil) error:&error];
    Check(hqEncoder && [hqEncoder applyConfiguration:ll], @"48 kHz, high quality to low latency: applied in place");
    Check(hqEncoder && [hqEncoder applyConfiguration:hq], @"48 kHz, back to high quality: applied in place");

    CodecConfiguration *r2 = [codec configurationForCapability:R2Caps(0xD1) sampleRate:48000 options:Options(kAdaptive, YES, nil)];
    id<A2DPEncoder> r2Encoder = [codec encoderForConfiguration:r2 outMTU:895 options:Options(kAdaptive, YES, nil) error:&error];
    Check(r2Encoder && ![r2Encoder applyConfiguration:hi], @"48 kHz to 96 kHz: a new encoder");
    Check(r2Encoder && ![r2Encoder applyConfiguration:hq], @"R2 to R1 at the same rate and profile: a new encoder");

    CodecConfiguration *hiForcedLow = [[CodecConfiguration alloc] initWithCodec:kAptxAdaptive element:hi.element sampleRate:96000 bitsPerSample:24
                                                                     nominalKbps:hi.nominalKbps summary:@"96 kHz low latency"
                                                                      parameters:@{ @"profile": @(APTX_PROFILE_LL), @"r2": @YES, @"preset": @(kLowLatency) }];
    Check(hiEncoder && ![hiEncoder applyConfiguration:hiForcedLow], @"low latency at 96 kHz (no row): a new encoder");
    id<A2DPEncoder> narrowLL = MakeEncoder(Px7Caps(), 48000, kLowLatency, NO, 400, nil, &error);
    Check(narrowLL && ![narrowLL applyConfiguration:hq], @"low latency to high quality when the high-quality packet does not fit MTU 400: a new encoder");
}

#pragma mark - HQ and LL switch

static double FadeGain(uint64_t j) {
    return 0.5 * (1.0 - cos(M_PI * (double)(j + 1) / (double)(kFade + 1)));
}

// Gain of frame f for a stream that opened at frame 0 with the start mute and fade-in
static double StartGain(uint64_t f, uint32_t mute) {
    if (f < mute) return 0;
    if (f < mute + kFade) return FadeGain(f - mute);
    return 1;
}

// The switch as the spec gives it: a 4800-frame fade-out from frame at, 900 ms of silence, a 4800-frame fade-in
static double SwitchGain(uint64_t f, uint64_t at, double rate) {
    uint64_t silence = (uint64_t)(rate * 0.9);
    if (f < at) return 1;
    if (f < at + kFade) return FadeGain(kFade - 1 - (f - at));
    if (f < at + kFade + silence) return 0;
    if (f < at + 2 * kFade + silence) return FadeGain(f - at - kFade - silence);
    return 1;
}

// The vendored stream fed the same PCM with gains from the test's schedule, reset in place to another profile at the first
// packet boundary once resetFrame frames are in, then set to resetLevel
typedef struct {
    struct aptx_stream *stream;
    size_t budget;
    uint64_t frame;
    BOOL boundary;
    uint64_t resetFrame;
    struct aptx_config resetConfig;
    uint8_t resetLevel;
} Model;

static Model ModelOpen(struct aptx_config config, uint16_t mtu) {
    size_t budget = aptx_packet_budget(mtu - 4);
    return (Model){ aptx_stream_new(config, budget), budget, 0, YES, UINT64_MAX, config, 0 };
}

static NSData *ModelPush(Model *model, const int32_t *pcm, size_t frames, double (^gain)(uint64_t frame)) {
    if (model->frame >= model->resetFrame && model->boundary) {
        struct aptx_row row;
        aptx_table_row_for(model->resetConfig, model->budget, &row);
        aptx_stream_reset(model->stream, model->resetConfig, row);
        if (model->resetLevel && aptx_stream_request_level(model->stream, model->resetLevel)) aptx_stream_apply_level_now(model->stream);
        model->resetFrame = UINT64_MAX;
    }
    int32_t block[2 * 192];
    for (size_t f = 0; f < frames; f++) {
        double g = gain(model->frame + f);
        for (int c = 0; c < 2; c++) block[f * 2 + c] = g == 1 ? pcm[f * 2 + c] : (int32_t)((double)pcm[f * 2 + c] * g);
    }
    model->frame += frames;
    uint8_t out[APTX_CLEAN_MAX_PACKET];
    size_t written = 0;
    if (aptx_stream_push(model->stream, block, frames * 2, out, sizeof out, &written) != APTX_OK) return nil;
    model->boundary = written > 0;
    return written ? [NSData dataWithBytes:out length:written] : nil;
}

typedef struct {
    size_t call;
    uint16_t sequence;
    uint32_t timestamp, ssrc;
    size_t length;
} Packet;

typedef struct {
    Packet *packets;
    size_t count;
    size_t mismatches;          // packets whose payload differs from the model, or calls where only one of the two emitted
    size_t longestGap;          // most encode calls in a row without a packet
    BOOL sequenceContinuous;
    NSString *error;
} Trace;

// Encode calls of the tone, comparing each packet with the model. before runs ahead of each call (configuration changes, ticks)
static Trace Drive(id<A2DPEncoder> encoder, Tone *tone, size_t calls, Model *model, double (^gain)(uint64_t frame),
                   void (^before)(size_t call)) {
    Trace trace = { calloc(calls, sizeof(Packet)), 0, 0, 0, YES, nil };
    size_t frames = encoder.framesPerCall, gap = 0;
    NSMutableData *bytes = [NSMutableData dataWithLength:frames * kPCMBytesPerSample];
    int32_t *values = calloc(frames * 2, sizeof(int32_t));
    for (size_t i = 0; i < calls; i++) @autoreleasepool {
        if (before) before(i);
        ToneFill(tone, frames, bytes.mutableBytes, values);
        NSString *error = nil;
        NSArray<NSData *> *packets = [encoder encode:bytes.bytes error:&error];
        if (!packets) {
            trace.error = error ?: @"no packets and no error";
            break;
        }
        NSData *expected = ModelPush(model, values, frames, gain);
        if (packets.count != (expected ? 1 : 0)) trace.mismatches++;
        gap = packets.count ? 0 : gap + 1;
        trace.longestGap = MAX(trace.longestGap, gap);
        for (NSData *packet in packets) {
            const uint8_t *p = packet.bytes;
            Packet record = { i, (uint16_t)(p[2] << 8 | p[3]), ReadBE32(p + 4), ReadBE32(p + 8), packet.length };
            if (trace.count && record.sequence != (uint16_t)(trace.packets[trace.count - 1].sequence + 1)) trace.sequenceContinuous = NO;
            if (expected && ![[packet subdataWithRange:NSMakeRange(12, packet.length - 12)] isEqualToData:expected]) trace.mismatches++;
            trace.packets[trace.count++] = record;
        }
    }
    free(values);
    return trace;
}

// Index of the first packet with this SSRC, or count when there is none
static size_t FirstWithSSRC(Trace trace, uint32_t ssrc) {
    size_t i = 0;
    while (i < trace.count && trace.packets[i].ssrc != ssrc) i++;
    return i;
}

static BOOL AllPackets(Trace trace, size_t from, size_t to, size_t length, uint32_t timestamp, uint32_t ssrc) {
    for (size_t i = from; i < to; i++) {
        Packet p = trace.packets[i];
        if (p.length != length || p.timestamp != timestamp || p.ssrc != ssrc) return NO;
    }
    return from < to;
}

typedef struct {
    NSString *name;
    NSData *caps;
    double rate;
    BOOL r2;
    NSInteger from;
    size_t fromLength;
    uint32_t fromTimestamp, fromSSRC;
    size_t toLength;
    uint32_t toTimestamp, toSSRC;
    uint8_t toLevel;
} SwitchCase;

// A whole switch from 200 encode calls in, checked packet by packet against the model of the spec's sequence
static void CheckSwitch(SwitchCase c, NSString *address) {
    NSString *error = nil;
    NSInteger to = c.from == kAdaptive ? kLowLatency : kAdaptive;
    id<A2DPEncoder> encoder = MakeEncoder(c.caps, c.rate, c.from, c.r2, 895, address, &error);
    CodecConfiguration *target = [Codec() configurationForCapability:c.caps sampleRate:c.rate options:Options(to, c.r2, address)];
    if (!encoder || !target) {
        Check(NO, @"%@: encoder or configuration missing (%@)", c.name, error);
        return;
    }
    encoder.rtpSequence = 0xFF00;
    enum aptx_profile fromProfile = c.from == kAdaptive ? APTX_PROFILE_HQ : APTX_PROFILE_LL;
    struct aptx_config fromConfig = { fromProfile, (uint32_t)c.rate, 2, c.r2 ? APTX_LEVEL_R2 : APTX_LEVEL_R1 };
    struct aptx_config toConfig = fromConfig;
    toConfig.profile = fromProfile == APTX_PROFILE_HQ ? APTX_PROFILE_LL : APTX_PROFILE_HQ;
    size_t frames = encoder.framesPerCall, startCall = 200;
    uint64_t at = startCall * frames;
    uint32_t mute = (uint32_t)c.rate / 50;
    Model model = ModelOpen(fromConfig, 895);
    model.resetFrame = at + kFade + (uint64_t)(c.rate * 0.2);
    model.resetConfig = toConfig;
    model.resetLevel = c.toLevel;
    double rate = c.rate;
    double (^gain)(uint64_t) = ^double(uint64_t f) { return StartGain(f, mute) * SwitchGain(f, at, rate); };
    __block BOOL applied = NO;
    Tone tone = { c.rate, 0 };
    size_t calls = startCall + (size_t)((2 * kFade + c.rate * 0.9) / frames) + 100;
    Trace trace = Drive(encoder, &tone, calls, &model, gain, ^(size_t call) {
        if (call == startCall) applied = [encoder applyConfiguration:target];
    });
    aptx_stream_free(model.stream);
    size_t first = FirstWithSSRC(trace, c.toSSRC);
    size_t resetCall = startCall + (size_t)((kFade + c.rate * 0.2) / frames);
    Check(applied && !trace.error && trace.mismatches == 0 && trace.count > 0,
          @"%@: payload equals the vendored stream with a 4800-frame fade-out, 900 ms of silence and a 4800-frame fade-in, reset in place at "
          @"the first packet boundary 200 ms into the silence (%zu of %zu packets differ)%@", c.name, trace.mismatches, trace.count,
          trace.error ? [@", error: " stringByAppendingString:trace.error] : @"");
    Check(first < trace.count && trace.packets[first].call >= resetCall && AllPackets(trace, 0, first, c.fromLength, c.fromTimestamp, c.fromSSRC) &&
          AllPackets(trace, first, trace.count, c.toLength, c.toTimestamp, c.toSSRC),
          @"%@: %zu-byte packets with timestamp 0x%04X and SSRC 0x%02X up to the reset, from call %zu (reset point call %zu) %zu-byte packets "
          @"with timestamp 0x%04X and SSRC 0x%02X", c.name, c.fromLength, c.fromTimestamp, c.fromSSRC,
          first < trace.count ? trace.packets[first].call : 0, resetCall, c.toLength, c.toTimestamp, c.toSSRC);
    size_t period = (MAX(c.fromTimestamp, c.toTimestamp) + frames - 1) / frames;
    Check(trace.sequenceContinuous && trace.packets[0].sequence == 0xFF00 && trace.longestGap <= period,
          @"%@: sequence numbers count on through the switch with no gap, and packets keep flowing (at most %zu calls without one, "
          @"one packet period is %zu calls)", c.name, trace.longestGap, period);

    Model plain = ModelOpen(fromConfig, 895);
    plain.resetFrame = model.resetFrame;
    plain.resetConfig = toConfig;
    plain.resetLevel = c.toLevel;
    id<A2DPEncoder> control = MakeEncoder(c.caps, c.rate, c.from, c.r2, 895, nil, &error);
    Tone controlTone = { c.rate, 0 };
    Trace unfaded = Drive(control, &controlTone, calls, &plain, ^double(uint64_t f) { return StartGain(f, mute); }, ^(size_t call) {
        if (call == startCall) [control applyConfiguration:target];
    });
    aptx_stream_free(plain.stream);
    Check(unfaded.mismatches > 0, @"%@: a model without the fade and silence differs (%zu packets), so the comparison is not vacuous", c.name,
          unfaded.mismatches);
    free(trace.packets);
    free(unfaded.packets);
}

static void TestSwitch(void) {
    printf("HQ and LL switch\n");
    CheckSwitch((SwitchCase){ @"R1 high quality to low latency", Px7Caps(), 48000, NO, kAdaptive, 668, 0x2A0, 0xA3, 360, 0x1E0, 0xA1, 0 },
                @"00:00:00:00:01:01");
    CheckSwitch((SwitchCase){ @"R1 low latency to high quality", Px7Caps(), 48000, NO, kLowLatency, 360, 0x1E0, 0xA1, 668, 0x2A0, 0xA3, 3 },
                @"00:00:00:00:01:02");
    CheckSwitch((SwitchCase){ @"R2 48 kHz high quality to low latency", R2Caps(0xD1), 48000, YES, kAdaptive, 668, 0x390, 0xA3, 360, 0x1E0, 0xA1, 0 },
                @"00:00:00:00:01:03");
}

// HQ encoder at steady state with a model at level 3, both 200 calls in
typedef struct {
    id<A2DPEncoder> encoder;
    CodecConfiguration *hq, *ll;
    Model model;
    Tone tone;
} Session;

static Session OpenSession(NSInteger preset, NSString *address) {
    NSString *error = nil;
    Session s = { MakeEncoder(Px7Caps(), 48000, preset, NO, 895, address, &error),
                  [Codec() configurationForCapability:Px7Caps() sampleRate:48000 options:Options(kAdaptive, NO, address)],
                  [Codec() configurationForCapability:Px7Caps() sampleRate:48000 options:Options(kLowLatency, NO, address)],
                  ModelOpen((struct aptx_config){ preset == kAdaptive ? APTX_PROFILE_HQ : APTX_PROFILE_LL, 48000, 2, APTX_LEVEL_R1 }, 895),
                  { 48000, 0 } };
    return s;
}

static void TestReversal(void) {
    printf("switch reversal\n");
    double (^start)(uint64_t) = ^double(uint64_t f) { return StartGain(f, 960); };
    uint64_t at = 200 * 96;

    Session s = OpenSession(kAdaptive, @"00:00:00:00:02:01");
    uint64_t back = at + 20 * 96;
    __block BOOL applied = YES;
    Trace trace = Drive(s.encoder, &s.tone, 400, &s.model, ^double(uint64_t f) {
        if (f < at || f > back + 1920) return start(f);
        if (f < back) return FadeGain(kFade - 1 - (f - at));
        return FadeGain(kFade - 1 - 1920 + (f - back));
    }, ^(size_t call) {
        if (call == 200) applied = applied && [s.encoder applyConfiguration:s.ll];
        if (call == 220) applied = applied && [s.encoder applyConfiguration:s.hq];
    });
    aptx_stream_free(s.model.stream);
    Check(applied && !trace.error && trace.mismatches == 0 && AllPackets(trace, 0, trace.count, 668, 0x2A0, 0xA3) && trace.sequenceContinuous,
          @"back to high quality 1920 frames into the fade-out: fades in from the mirrored point to full gain with no reset (%zu of %zu packets "
          @"differ, all 668 bytes, SSRC 0xA3)", trace.mismatches, trace.count);
    free(trace.packets);

    s = OpenSession(kAdaptive, @"00:00:00:00:02:02");
    back = at + kFade + 21 * 96;
    applied = YES;
    trace = Drive(s.encoder, &s.tone, 500, &s.model, ^double(uint64_t f) {
        if (f < at + kFade) return f < at ? start(f) : FadeGain(kFade - 1 - (f - at));
        if (f < back) return 0;
        return f < back + kFade ? FadeGain(f - back) : 1;
    }, ^(size_t call) {
        if (call == 200) applied = applied && [s.encoder applyConfiguration:s.ll];
        if (call == 271) applied = applied && [s.encoder applyConfiguration:s.hq];
    });
    aptx_stream_free(s.model.stream);
    Check(applied && !trace.error && trace.mismatches == 0 && AllPackets(trace, 0, trace.count, 668, 0x2A0, 0xA3) && trace.sequenceContinuous,
          @"back to high quality 2016 frames into the silence: fades in on high quality right away (%zu of %zu packets differ)",
          trace.mismatches, trace.count);
    free(trace.packets);
}

static void TestLevelHold(void) {
    printf("level hold during a switch\n");
    uint64_t at = 200 * 96;
    double (^gain)(uint64_t) = ^double(uint64_t f) { return StartGain(f, 960) * SwitchGain(f, at, 48000); };
    struct aptx_config r1ll = { APTX_PROFILE_LL, 48000, 2, APTX_LEVEL_R1 }, r1hq = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R1 };

    // A drop to level 2 requested just before the switch to low latency waits, and the reset drops it
    Session s = OpenSession(kAdaptive, @"00:00:00:00:03:01");
    s.model.resetFrame = at + kFade + 9600;
    s.model.resetConfig = r1ll;
    Trace trace = Drive(s.encoder, &s.tone, 800, &s.model, gain, ^(size_t call) {
        if (call != 200) return;
        [s.encoder tickAdaptiveBitrate:0.6 queueDepth:3];
        [s.encoder applyConfiguration:s.ll];
    });
    aptx_stream_free(s.model.stream);
    size_t first = FirstWithSSRC(trace, 0xA1);
    Check(!trace.error && trace.mismatches == 0 && AllPackets(trace, 0, first, 668, 0x2A0, 0xA3) && AllPackets(trace, first, trace.count, 360, 0x1E0, 0xA1),
          @"high quality to low latency: a level request from just before the switch is held, level 3 to the reset (%zu of %zu packets differ)",
          trace.mismatches, trace.count);
    free(trace.packets);

    // The adapter made for high quality drops a tier during the switch: the low-latency stream is held, the reset takes the tier
    s = OpenSession(kLowLatency, @"00:00:00:00:03:02");
    s.model.resetFrame = at + kFade + 9600;
    s.model.resetConfig = r1hq;
    s.model.resetLevel = 2;
    trace = Drive(s.encoder, &s.tone, 800, &s.model, gain, ^(size_t call) {
        if (call == 200) [s.encoder applyConfiguration:s.hq];
        if (call == 230) [s.encoder tickAdaptiveBitrate:0.6 queueDepth:3];
        if (call > 200) [s.encoder tickAdaptiveBitrate:0.002 queueDepth:0];
    });
    aptx_stream_free(s.model.stream);
    first = FirstWithSSRC(trace, 0xA3);
    Check(!trace.error && trace.mismatches == 0 && AllPackets(trace, 0, first, 360, 0x1E0, 0xA1) && AllPackets(trace, first, trace.count, 668, 0x300, 0xA3),
          @"low latency to high quality with a tier drop during the switch: low latency unchanged to the reset, then level 2 (timestamp 0x300, "
          @"%zu of %zu packets differ)", trace.mismatches, trace.count);
    free(trace.packets);
}

static void TestStreamWillStartDuringSwitch(void) {
    printf("streamWillStart during a switch\n");
    struct aptx_config r1ll = { APTX_PROFILE_LL, 48000, 2, APTX_LEVEL_R1 }, r1hq = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R1 };
    struct { NSString *name; NSInteger from; NSString *address; struct aptx_config to; uint8_t level; size_t length; uint32_t timestamp, ssrc; } cases[] = {
        { @"high quality to low latency", kAdaptive, @"00:00:00:00:04:01", r1ll, 0, 360, 0x1E0, 0xA1 },
        { @"low latency to high quality", kLowLatency, @"00:00:00:00:04:02", r1hq, 3, 668, 0x2A0, 0xA3 },
    };
    for (size_t c = 0; c < 2; c++) {
        Session s = OpenSession(cases[c].from, cases[c].address);
        CodecConfiguration *target = cases[c].from == kAdaptive ? s.ll : s.hq;
        Trace before = Drive(s.encoder, &s.tone, 300, &s.model, ^double(uint64_t f) { return StartGain(f, 960) * SwitchGain(f, 200 * 96, 48000); },
                             ^(size_t call) {
            if (call == 200) [s.encoder applyConfiguration:target];
        });
        aptx_stream_free(s.model.stream);
        uint16_t next = s.encoder.rtpSequence;
        [s.encoder streamWillStart];
        Reference fresh = ReferenceOpen(cases[c].to, 895, cases[c].level, YES);
        Run after = Encode(s.encoder, &s.tone, 700, &fresh, nil);
        aptx_stream_free(fresh.stream);
        Check(before.mismatches == 0 && after.error == nil && after.payloadMismatches == 0 && after.packets >= 100 && after.sameLength &&
              after.length == cases[c].length && after.sameTimestamp && after.timestamp == cases[c].timestamp && after.sameSSRC &&
              after.ssrc == cases[c].ssrc && after.firstSequence == next && after.sequenceContinuous,
              @"%@, restarted 100 calls into the switch: a new %zu-byte stream (timestamp 0x%04X, SSRC 0x%02X) with the start mute and fade-in "
              @"and no further fade or silence over 1.4 s, sequence from %u (%zu of %zu packets differ)", cases[c].name, after.length,
              after.timestamp, after.ssrc, next, after.payloadMismatches, after.packets);
        free(before.packets);
        if (cases[c].to.profile != APTX_PROFILE_HQ) continue;
        for (int i = 0; i < 300; i++) [s.encoder tickAdaptiveBitrate:0.002 queueDepth:0];
        [s.encoder tickAdaptiveBitrate:0.002 queueDepth:3];
        NSArray<NSNumber *> *down = Timestamps(s.encoder, &s.tone, 100);
        Check(Follows(down, 0x2A0, 0x300), @"%@: after the restart the level hold is off, a queue of 3 moves level 3 to 2", cases[c].name);
    }
}

static void TestMTU(void) {
    printf("media MTU\n");
    NSString *error = nil;
    id<A2DPEncoder> hq = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 400, nil, &error);
    Check(hq == nil && [error containsString:@"MTU 400"], @"MTU 400 refuses high quality: %@", error);
    error = nil;
    id<A2DPEncoder> ll = MakeEncoder(Px7Caps(), 48000, kLowLatency, NO, 400, nil, &error);
    Check(ll != nil, @"MTU 400 opens low latency%@", error ? [@": " stringByAppendingString:error] : @"");
    error = nil;
    ll = MakeEncoder(Px7Caps(), 48000, kLowLatency, NO, 300, nil, &error);
    Check(ll == nil && [error containsString:@"MTU 300"], @"MTU 300 refuses low latency: %@", error);

    id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, nil, &error);
    Check([encoder applyOutMTU:675], @"895 → 675 applies in place (656-byte packets still fit)");
    Check(![encoder applyOutMTU:500], @"675 → 500 asks for a new encoder (the packet would shrink)");
    Tone tone = { 48000, 0 };
    Run run = Encode(encoder, &tone, 100, NULL, nil);
    Check(run.error == nil && run.length == 668, @"the encoder keeps streaming 668-byte packets");
}

#pragma mark - Allocation counter

static malloc_zone_t gOriginal[16];
static malloc_zone_t *gZones[16];
static unsigned gZoneCount;
static _Atomic(long) gAllocations;
static _Atomic(int) gCounting;
static pthread_t gCountedThread;

static const malloc_zone_t *Original(malloc_zone_t *zone) {
    for (unsigned i = 0; i < gZoneCount; i++) {
        if (gZones[i] == zone) return &gOriginal[i];
    }
    return &gOriginal[0];
}

static void Note(void) {
    if (atomic_load(&gCounting) && pthread_equal(pthread_self(), gCountedThread)) atomic_fetch_add(&gAllocations, 1);
}

static void *CountMalloc(malloc_zone_t *z, size_t s) { Note(); return Original(z)->malloc(z, s); }
static void *CountCalloc(malloc_zone_t *z, size_t n, size_t s) { Note(); return Original(z)->calloc(z, n, s); }
static void *CountValloc(malloc_zone_t *z, size_t s) { Note(); return Original(z)->valloc(z, s); }
static void *CountRealloc(malloc_zone_t *z, void *p, size_t s) { Note(); return Original(z)->realloc(z, p, s); }
static void *CountMemalign(malloc_zone_t *z, size_t a, size_t s) { Note(); return Original(z)->memalign(z, a, s); }
static void *CountWithOptions(malloc_zone_t *z, size_t a, size_t s, uint64_t o) { Note(); return Original(z)->malloc_with_options(z, a, s, o); }
static void *CountTypedMalloc(malloc_zone_t *z, size_t s, malloc_type_id_t t) { Note(); return Original(z)->malloc_type_malloc(z, s, t); }
static void *CountTypedCalloc(malloc_zone_t *z, size_t n, size_t s, malloc_type_id_t t) { Note(); return Original(z)->malloc_type_calloc(z, n, s, t); }
static void *CountTypedRealloc(malloc_zone_t *z, void *p, size_t s, malloc_type_id_t t) { Note(); return Original(z)->malloc_type_realloc(z, p, s, t); }
static void *CountTypedMemalign(malloc_zone_t *z, size_t a, size_t s, malloc_type_id_t t) { Note(); return Original(z)->malloc_type_memalign(z, a, s, t); }
static void *CountTypedWithOptions(malloc_zone_t *z, size_t a, size_t s, uint64_t o, malloc_type_id_t t) {
    Note();
    return Original(z)->malloc_type_malloc_with_options(z, a, s, o, t);
}

// Every registered zone's allocation entries (plain and typed) go through the counters. Zone structs are read-only, so their
// pages are made writable first
static BOOL InstallCounters(void) {
    vm_address_t *addresses = NULL;
    unsigned count = 0;
    if (malloc_get_all_zones(mach_task_self(), NULL, &addresses, &count) != KERN_SUCCESS || count == 0) return NO;
    gZoneCount = MIN(count, 16u);
    for (unsigned i = 0; i < gZoneCount; i++) {
        malloc_zone_t *zone = (malloc_zone_t *)addresses[i];
        gZones[i] = zone;
        gOriginal[i] = *zone;
        vm_address_t page = (vm_address_t)zone & ~(vm_address_t)(vm_page_size - 1);
        if (vm_protect(mach_task_self(), page, vm_page_size * 2, 0, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) return NO;
        zone->malloc = CountMalloc;
        zone->calloc = CountCalloc;
        zone->valloc = CountValloc;
        zone->realloc = CountRealloc;
        if (zone->version >= 5 && zone->memalign) zone->memalign = CountMemalign;
        if (zone->version >= 15 && zone->malloc_with_options) zone->malloc_with_options = CountWithOptions;
        if (zone->version >= 16) {
            if (zone->malloc_type_malloc) zone->malloc_type_malloc = CountTypedMalloc;
            if (zone->malloc_type_calloc) zone->malloc_type_calloc = CountTypedCalloc;
            if (zone->malloc_type_realloc) zone->malloc_type_realloc = CountTypedRealloc;
            if (zone->malloc_type_memalign) zone->malloc_type_memalign = CountTypedMemalign;
            if (zone->malloc_type_malloc_with_options) zone->malloc_type_malloc_with_options = CountTypedWithOptions;
        }
    }
    gCountedThread = pthread_self();
    return YES;
}

static long CountAllocations(void (^work)(void)) {
    atomic_store(&gAllocations, 0);
    atomic_store(&gCounting, 1);
    work();
    atomic_store(&gCounting, 0);
    return atomic_load(&gAllocations);
}

// High quality to low latency and back, each switch counted from the first call after applyConfiguration: (which allocates
// on the caller's thread) to the end of its fade-in, with the tick before every call
static void TestNoAllocationAcrossSwitch(void) {
    NSString *address = @"00:00:00:00:05:02";
    Session s = OpenSession(kAdaptive, address);
    aptx_stream_free(s.model.stream);
    size_t frames = s.encoder.framesPerCall, blocks = 500, calls = (2 * kFade + 43200) / frames + 50;
    NSMutableData *pcm = [NSMutableData dataWithLength:blocks * frames * kPCMBytesPerSample];
    int32_t *values = calloc(blocks * frames * 2, sizeof(int32_t));
    ToneFill(&s.tone, blocks * frames, pcm.mutableBytes, values);
    free(values);
    const uint8_t *bytes = pcm.bytes;
    __block size_t packets = 0, call = 0;
    __block BOOL failed = NO;
    __block uint32_t ssrcs = 0;
    __block uint64_t maxTicks = 0;
    id<A2DPEncoder> encoder = s.encoder;
    void (^step)(void) = ^{
        @autoreleasepool {
            [encoder tickAdaptiveBitrate:0.0005 queueDepth:0];
            NSString *encodeError = nil;
            uint64_t begin = mach_absolute_time();
            NSArray<NSData *> *output = [encoder encode:bytes + (call++ % blocks) * frames * kPCMBytesPerSample error:&encodeError];
            maxTicks = MAX(maxTicks, mach_absolute_time() - begin);
            if (!output) failed = YES;
            packets += output.count;
            for (NSData *packet in output) ssrcs |= 1u << (((const uint8_t *)packet.bytes)[11] & 0x0F);
        }
    };
    for (size_t i = 0; i < 200; i++) step();
    maxTicks = 0;
    packets = 0;
    ssrcs = 0;
    long counted = 0;
    for (CodecConfiguration *target in @[s.ll, s.hq]) {
        BOOL applied = [encoder applyConfiguration:target];
        counted += CountAllocations(^{
            for (size_t i = 0; i < calls; i++) step();
        });
        failed = failed || !applied;
    }
    Check(!failed && counted == 0 && ssrcs == ((1u << 0x3) | (1u << 0x1)), @"a whole switch to low latency and back: %ld allocation calls over "
          @"2 x %zu encode and tickAdaptiveBitrate calls (%zu packets, SSRC 0xA1 and 0xA3 seen)", counted, calls, packets);
    printf("    encode time per call across the switch: max %.1f us\n", BBTicksToSeconds(maxTicks) * 1e6);
}

static void TestNoAllocation(void) {
    printf("no allocation on the encode path\n");
    if (!InstallCounters()) {
        Check(NO, @"allocation counters installed");
        return;
    }
    struct { NSString *name; NSInteger preset; } cases[] = { { @"high quality", kAdaptive }, { @"low latency", kLowLatency } };
    for (size_t c = 0; c < 2; c++) {
        NSString *error = nil;
        id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, cases[c].preset, NO, 895, @"00:00:00:00:00:05", &error);
        size_t frames = encoder.framesPerCall, blocks = 500;
        NSMutableData *pcm = [NSMutableData dataWithLength:blocks * frames * kPCMBytesPerSample];
        int32_t *values = calloc(blocks * frames * 2, sizeof(int32_t));
        Tone tone = { 48000, 0 };
        ToneFill(&tone, blocks * frames, pcm.mutableBytes, values);
        free(values);
        const uint8_t *bytes = pcm.bytes;
        __block size_t packets = 0;
        __block BOOL failed = NO;
        __block uint64_t ticks = 0, maxTicks = 0;
        void (^step)(size_t) = ^(size_t i) {
            @autoreleasepool {
                [encoder tickAdaptiveBitrate:0.0005 queueDepth:0];
                NSString *encodeError = nil;
                uint64_t begin = mach_absolute_time();
                NSArray<NSData *> *output = [encoder encode:bytes + (i % blocks) * frames * kPCMBytesPerSample error:&encodeError];
                uint64_t spent = mach_absolute_time() - begin;
                ticks += spent;
                maxTicks = MAX(maxTicks, spent);
                if (!output) failed = YES;
                packets += output.count;
            }
        };
        for (size_t i = 0; i < 200; i++) step(i);
        packets = 0;
        ticks = maxTicks = 0;
        long counted = CountAllocations(^{
            for (size_t i = 0; i < 10000; i++) step(i);
        });
        Check(!failed && packets > 1000 && counted == 0, @"%@: %ld allocation calls over 10 000 encode and tickAdaptiveBitrate calls "
              @"(%zu packets, 5 s of ticks, no tier change)", cases[c].name, counted, packets);
        printf("    encode time per call (%zu frames, %.1f ms of audio): mean %.1f us, max %.1f us\n", frames, frames * 1000.0 / 48000,
               BBTicksToSeconds(ticks) / 10000 * 1e6, BBTicksToSeconds(maxTicks) * 1e6);
    }
    TestNoAllocationAcrossSwitch();
    long control = CountAllocations(^{
        @autoreleasepool {
            NSMutableData *data = [NSMutableData dataWithLength:16];
            ((uint8_t *)data.mutableBytes)[0] = 1;
        }
    });
    Check(control >= 1, @"control: one [NSMutableData dataWithLength:] in the window counts %ld", control);
}

#pragma mark - Main

// A2DPSlowRecoveryCached() reads the slow-abr experiment, the 2.4 GHz Wi-Fi cache and the Bluetooth LE pointer cache. This test
// never fills the two caches, and sets the experiment off for the run
static void SetSlowRecoveryOff(void) {
    [BBExperiments shared].slowABR = NO;
    BOOL wifi = A2DPWiFiOn24GHzCached(), pointer = A2DPBLEHIDCoexActiveCached(), slow = A2DPSlowRecoveryCached();
    Check(!wifi && !pointer && !slow, @"test environment: slow recovery off (2.4 GHz Wi-Fi cache %s, Bluetooth LE pointer cache %s)",
          wifi ? "YES" : "NO", pointer ? "YES" : "NO");
}

int main(void) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        gLog = [NSMutableArray array];
        gLogLock = [NSLock new];
        BOOL verbose = getenv("APTX_TEST_VERBOSE") != NULL;
        BBLogSetSink(^(NSString *line) {
            [gLogLock lock];
            [gLog addObject:line];
            [gLogLock unlock];
            if (verbose) fprintf(stderr, "    | %s\n", line.UTF8String);
        });
        NSDictionary<NSString *, id> *stored = [[NSUserDefaults standardUserDefaults] dictionaryWithValuesForKeys:@[BBExperimentSlowABRKey]];
        printf("environment\n");
        SetSlowRecoveryOff();
        TestRegistration();
        if (Codec()) {
            TestR1Configuration();
            TestR2Configuration();
            TestPackets();
            TestStreamWillStart();
            TestAdaptiveBitrate();
            TestApplyConfiguration();
            TestSwitch();
            TestReversal();
            TestLevelHold();
            TestStreamWillStartDuringSwitch();
            TestMTU();
            TestNoAllocation();
        }
        id slow = stored[BBExperimentSlowABRKey];
        if ([slow isKindOfClass:NSNull.class]) [[NSUserDefaults standardUserDefaults] removeObjectForKey:BBExperimentSlowABRKey];
        else [[NSUserDefaults standardUserDefaults] setObject:slow forKey:BBExperimentSlowABRKey];
        printf("%s: %d failure%s\n", gFailures ? "FAILED" : "ALL PASSED", gFailures, gFailures == 1 ? "" : "s");
        BBLogSetSink(nil);
    }
    return gFailures ? 1 : 0;
}
