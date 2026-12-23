// aptX Adaptive offline test (Engine/CodecAptXAdaptive.m through the codec registry, no headphones): configuration bytes for
// the Px7 S2e (R1) and for R2 headsets, the sample rates offered, RTP header, packet sizes and timestamps for R1 and R2 at 48 and
// 96 kHz, payload bytes equal to the vendored encoder's own stream fed the same PCM, a fresh stream after streamWillStart,
// BitrateAdapter moving the level ladder (with slow recovery pinned off) and braceFor:, the start level following a saved
// lockout, applyConfiguration: in place for the same rate and R level, the HQ and LL switch in place (fade-out, silence, reset
// at a packet boundary, fade-in, reversal, level hold, a restart during a switch), SUSPEND and START through MediaStreamer on a
// socket that holds a packet back (after START the headset gets the restarted stream first, except the rest of a packet already
// partly written, while classic aptX carries its held-back packet across), MTU refusals, and no allocation on the encode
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
#include <sys/socket.h>
#include <unistd.h>

#import "A2DPCodec.h"
#import "BBExperiments.h"
#import "BBLog.h"
#import "ClassicXPC.h"
#import "Coexistence.h"
#import "MediaStreamer.h"
#import "PCMSource.h"
#import "TestSources.h"
// The vendored header mixes _Nullable with unannotated pointers, and objc_library passes its include path as -I, not -isystem
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#include "aptx_clean.h"
#pragma clang diagnostic pop

static CodecID const kAptxAdaptive = @"aptx-adaptive";
static const NSInteger kAdaptive = 0;
static const NSInteger kLowLatency = 1;
static const uint32_t kFade = 480;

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

// Also observed byte for byte on a Focal Bathys MG (SEID 9). See docs/bathys-mg.md.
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

static double FadeGain(uint64_t j) {
    return 0.5 * (1.0 - cos(M_PI * (double)(j + 1) / (double)(kFade + 1)));
}

static double SwitchGain(uint64_t f, uint64_t at, uint64_t reset) {
    if (f < at) return 1;
    if (f < at + kFade) return FadeGain(kFade - 1 - (f - at));
    if (f < reset + 960) return 0;
    return f < reset + 960 + kFade ? FadeGain(f - reset - 960) : 1;
}

typedef struct {
    uint64_t frame;
    struct aptx_config config;
    uint8_t level;
} ModelReset;

typedef struct {
    struct aptx_stream *stream;
    size_t budget;
    double (^gain)(uint64_t frame);
    uint64_t frame;
    BOOL boundary;
    ModelReset resets[2];
    size_t resetCount, nextReset;
} Model;

static Model ModelOpen(struct aptx_config config, uint16_t mtu, uint8_t level) {
    size_t budget = aptx_packet_budget(mtu - 4);
    Model model = { aptx_stream_new(config, budget), budget, nil, 0, YES };
    if (model.stream && level && aptx_stream_request_level(model.stream, level)) aptx_stream_apply_level_now(model.stream);
    return model;
}

static void ModelAddReset(Model *model, uint64_t frame, struct aptx_config config, uint8_t level) {
    model->resets[model->resetCount++] = (ModelReset){ frame, config, level };
}

static NSData *ModelPush(Model *model, const int32_t *pcm, size_t frames) {
    if (model->nextReset < model->resetCount && model->frame >= model->resets[model->nextReset].frame && model->boundary) {
        ModelReset reset = model->resets[model->nextReset++];
        struct aptx_row row;
        aptx_table_row_for(reset.config, model->budget, &row);
        aptx_stream_reset(model->stream, reset.config, row);
        if (reset.level && aptx_stream_request_level(model->stream, reset.level)) aptx_stream_apply_level_now(model->stream);
    }
    int32_t block[2 * 192];
    for (size_t f = 0; f < frames; f++) {
        double g = model->gain ? model->gain(model->frame + f) : 1;
        for (int c = 0; c < 2; c++) block[f * 2 + c] = g == 1 ? pcm[f * 2 + c] : (int32_t)((double)pcm[f * 2 + c] * g);
    }
    model->frame += frames;
    uint8_t out[APTX_CLEAN_MAX_PACKET];
    size_t written = 0;
    if (aptx_stream_push(model->stream, block, frames * 2, out, sizeof out, &written) != APTX_OK) return nil;
    model->boundary = written > 0;
    return written ? [NSData dataWithBytes:out length:written] : nil;
}

#pragma mark - Encoding

static uint32_t ReadBE32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static NSData *Payload(NSData *packet) {
    return packet.length > 12 ? [packet subdataWithRange:NSMakeRange(12, packet.length - 12)] : nil;
}

typedef struct {
    size_t call;
    uint16_t sequence;
    uint32_t timestamp, ssrc;
    size_t length;
} Packet;

typedef struct {
    NSMutableData *storage;
    Packet *packets;
    size_t count;
    size_t mismatches;          // packets whose payload differs from the model, or calls where only one of the two emitted
    size_t badHeaders;          // V=2, no marker, payload type 96 (bytes 80 60) not seen
    size_t longestGap;          // most encode calls in a row without a packet
    BOOL sequenceContinuous;
    NSData *first;
    NSString *error;
} Trace;

// Encode calls of the tone, comparing each packet with the model when given. before runs ahead of each call (configuration
// changes, ticks)
static Trace Drive(id<A2DPEncoder> encoder, Tone *tone, size_t calls, Model *model, void (^before)(size_t call)) {
    Trace trace = { [NSMutableData dataWithLength:calls * sizeof(Packet)] };
    trace.packets = trace.storage.mutableBytes;
    trace.sequenceContinuous = YES;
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
        NSData *expected = model ? ModelPush(model, values, frames) : nil;
        if (model && packets.count != (expected ? 1 : 0)) trace.mismatches++;
        gap = packets.count ? 0 : gap + 1;
        trace.longestGap = MAX(trace.longestGap, gap);
        for (NSData *packet in packets) {
            const uint8_t *p = packet.bytes;
            Packet record = { i, (uint16_t)(p[2] << 8 | p[3]), ReadBE32(p + 4), ReadBE32(p + 8), packet.length };
            if (trace.count && record.sequence != (uint16_t)(trace.packets[trace.count - 1].sequence + 1)) trace.sequenceContinuous = NO;
            if (trace.count == 0) trace.first = [packet copy];
            if (p[0] != 0x80 || p[1] != 0x60) trace.badHeaders++;
            if (expected && ![Payload(packet) isEqualToData:expected]) trace.mismatches++;
            trace.packets[trace.count++] = record;
        }
    }
    free(values);
    return trace;
}

// Index of the first packet from index from on with this SSRC, or count when there is none
static size_t FirstWithSSRC(Trace trace, size_t from, uint32_t ssrc) {
    size_t i = from;
    while (i < trace.count && trace.packets[i].ssrc != ssrc) i++;
    return i;
}

// Packets from up to to all have this length, timestamp and SSRC, and there is at least one
static BOOL AllPackets(Trace trace, size_t from, size_t to, size_t length, uint32_t timestamp, uint32_t ssrc) {
    for (size_t i = from; i < to; i++) {
        Packet p = trace.packets[i];
        if (p.length != length || p.timestamp != timestamp || p.ssrc != ssrc) return NO;
    }
    return from < to;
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
    Check([[codec sampleRatesInCapability:px7] isEqualToArray:@[@48000]], @"Px7 S2e and Focal Bathys MG: 48 kHz only (%@)",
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

// Only exercise the source's admission checks. The captured Bathys MG capability is the first
// case. Other cases vary one or both fields in memory and never reach a Bluetooth transport.
static void TestAdaptiveRateAndRevision(void) {
    printf("Bathys MG rate and revision combinations\n");
    A2DPCodec *codec = Codec();
    CodecOptions *options = Options(kAdaptive, YES, nil);
    for (uint8_t revision = 0; revision <= 1; revision++) {
        for (NSNumber *extra in @[@0, @0x20, @0x80, @0xA0]) {
            NSMutableData *caps = [Px7Caps() mutableCopy];
            uint8_t *vendor = (uint8_t *)caps.mutableBytes + 2;
            vendor[6] |= extra.unsignedCharValue;
            vendor[15] = revision;
            BOOL expected = revision == 1 && extra.unsignedCharValue != 0;
            NSArray *expectedRates = expected ? @[@48000, @96000] : @[@48000];
            NSArray *rates = [codec sampleRatesInCapability:caps];
            BOOL config96 = [codec configurationForCapability:caps sampleRate:96000 options:options] != nil;
            BOOL config48 = [codec configurationForCapability:caps sampleRate:48000 options:options] != nil;
            Check([rates isEqualToArray:expectedRates] && config96 == expected && config48,
                  @"Bathys MG fixture, R%u, rate byte 0x%02X: source offers 96 kHz = %@",
                  revision + 1, vendor[6], config96 ? @"yes" : @"no");
        }
    }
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
    Tone tone = { rate, 17 };
    Model reference = ModelOpen(config, mtu, 0);
    Trace run = Drive(encoder, &tone, (size_t)(rate * 2 / framesPerCall), &reference, nil);
    aptx_stream_free(reference.stream);
    Packet first = run.packets[0];
    Check(run.error == nil && encoder.framesPerCall == framesPerCall && run.count > 50 && run.badHeaders == 0 &&
          AllPackets(run, 0, run.count, length, timestamp, ssrc) && run.sequenceContinuous && first.sequence == 0xFFF0,
          @"%@ at MTU %u: framesPerCall %zu, %zu packets of %zu bytes, header %@, timestamp 0x%08X, SSRC 0x%02X, sequence from 0xFFF0 %@%@",
          name, mtu, encoder.framesPerCall, run.count, first.length, run.first ? Hex([run.first subdataWithRange:NSMakeRange(0, 2)]) : @"-",
          first.timestamp, first.ssrc, run.sequenceContinuous ? @"continuous" : @"broken", run.error ? [@", error: " stringByAppendingString:run.error] : @"");
    Check(run.mismatches == 0 && run.count > 0, @"%@ at MTU %u: original PCM from frame zero (%zu of %zu packets differ)",
          name, mtu, run.mismatches, run.count);
    [encoder streamWillStart];
    reference = ModelOpen(config, mtu, 0);
    Trace resumed = Drive(encoder, &tone, 200, &reference, nil);
    aptx_stream_free(reference.stream);
    Check(!resumed.error && resumed.count > 0 && resumed.mismatches == 0, @"%@ at MTU %u: fresh stream with original PCM after START "
          @"(%zu of %zu packets differ)", name, mtu, resumed.mismatches, resumed.count);
}

static NSData *FirstPayload(size_t toneFrames) {
    NSString *error = nil;
    id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, nil, &error);
    if (encoder.framesPerCall != 96 || toneFrames > 672) return nil;
    [encoder streamWillStart];
    Tone tone = { 48000, 17 };
    NSMutableData *pcm = [NSMutableData dataWithLength:672 * kPCMBytesPerSample];
    int32_t values[2 * 672];
    ToneFill(&tone, toneFrames, pcm.mutableBytes, values);
    const uint8_t *bytes = pcm.bytes;
    for (size_t frame = 0; frame < 672; frame += encoder.framesPerCall) {
        NSArray<NSData *> *packets = [encoder encode:bytes + frame * kPCMBytesPerSample error:&error];
        if (!packets || packets.count) return Payload(packets.firstObject);
    }
    return nil;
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

    NSData *tone = FirstPayload(672), *silence = FirstPayload(0), *impulse = FirstPayload(1);
    Check(tone && silence && ![tone isEqualToData:silence], @"the first tone payload differs from silence");
    Check(impulse && silence && ![impulse isEqualToData:silence], @"frame zero alone changes the first payload");
}

static void TestStreamWillStart(void) {
    printf("streamWillStart\n");
    NSString *error = nil;
    id<A2DPEncoder> encoder = MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, @"00:00:00:00:00:01", &error);
    Tone tone = { 48000, 0 };
    Trace before = Drive(encoder, &tone, 500, NULL, nil);
    [encoder tickAdaptiveBitrate:0.6 queueDepth:3];
    Trace lowered = Drive(encoder, &tone, 37, NULL, nil);
    uint16_t next = encoder.rtpSequence;
    Check(before.count > 0 && lowered.count > 0 && next == (uint16_t)(before.count + lowered.count),
          @"%zu packets before the restart, the last ones at level 2", before.count + lowered.count);
    [encoder streamWillStart];
    struct aptx_config r1hq = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R1 };
    Model fresh = ModelOpen(r1hq, 895, 2);
    Trace after = Drive(encoder, &tone, 500, &fresh, nil);
    aptx_stream_free(fresh.stream);
    Check(!after.error && after.count > 0 && after.mismatches == 0, @"after streamWillStart the payload equals a new stream at level 2 fed only the "
          @"new PCM at full gain (%zu of %zu packets differ)", after.mismatches, after.count);
    Check(after.packets[0].sequence == next && after.sequenceContinuous, @"sequence continues: first packet %u, expected %u",
          after.packets[0].sequence, next);
    Check(AllPackets(after, 0, after.count, 668, 0x300, 0xA3), @"the new stream starts at the adapter's level 2 (timestamp 0x%X)",
          after.packets[0].timestamp);
    [encoder streamWillStart];
    [encoder streamWillStart];
    fresh = ModelOpen(r1hq, 895, 2);
    Trace again = Drive(encoder, &tone, 50, &fresh, nil);
    aptx_stream_free(fresh.stream);
    Check(!again.error && again.count > 0 && again.mismatches == 0 && again.packets[0].sequence == (uint16_t)(next + after.count),
          @"a second restart also keeps the sequence counting and starts at full gain");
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
    Trace trace = Drive(encoder, tone, calls, NULL, nil);
    for (size_t i = 0; i < trace.count; i++) [timestamps addObject:@(trace.packets[i].timestamp)];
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
    uint8_t fromLevel;
} SwitchCase;

static void CheckSwitch(SwitchCase c, size_t startCall, NSString *address) {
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
    size_t frames = encoder.framesPerCall;
    uint64_t at = startCall * frames, earliest = at + kFade + MAX(672u, c.fromTimestamp);
    uint64_t resetFrame = (earliest + c.fromTimestamp - 1) / c.fromTimestamp * c.fromTimestamp;
    if (c.fromLevel == 2) [encoder tickAdaptiveBitrate:0.6 queueDepth:3];
    Model model = ModelOpen(fromConfig, 895, c.fromLevel);
    model.gain = ^double(uint64_t f) { return SwitchGain(f, at, resetFrame); };
    ModelAddReset(&model, resetFrame, toConfig, c.toLevel);
    __block BOOL applied = NO;
    Tone tone = { c.rate, 0 };
    size_t calls = startCall + (size_t)(c.rate * 1.5 / frames);
    Trace trace = Drive(encoder, &tone, calls, &model, ^(size_t call) {
        if (call == startCall) applied = [encoder applyConfiguration:target];
    });
    aptx_stream_free(model.stream);
    size_t first = FirstWithSSRC(trace, 0, c.toSSRC);
    uint64_t boundary = first ? (trace.packets[first - 1].call + 1) * frames : 0;
    Check(applied && !trace.error && trace.mismatches == 0 && trace.count > 0,
          @"%@: 10 ms fade-out, a silent old packet, 20 ms of silence after reset and 10 ms fade-in (%zu mismatches, %zu packets)%@",
          c.name, trace.mismatches, trace.count,
          trace.error ? [@", error: " stringByAppendingString:trace.error] : @"");
    Check(first >= 2 && first < trace.count && boundary == resetFrame &&
          (trace.packets[first - 2].call + 1) * frames >= at + kFade &&
          AllPackets(trace, 0, first, c.fromLength, c.fromTimestamp, c.fromSSRC) &&
          AllPackets(trace, first, trace.count, c.toLength, c.toTimestamp, c.toSSRC),
          @"%@: call %zu, reset at call %llu (expected %llu)", c.name, startCall, boundary / frames, resetFrame / frames);
    if (boundary == resetFrame && !trace.mismatches) {
        printf("    %.1f ms silent before reset, %.1f ms including both fades\n",
               (boundary - at - kFade) / 48.0, (boundary - at + 960 + kFade) / 48.0);
    }
    size_t period = (MAX(c.fromTimestamp, c.toTimestamp) + frames - 1) / frames;
    Check(trace.sequenceContinuous && trace.packets[0].sequence == 0xFF00 && trace.longestGap <= period,
          @"%@: sequence numbers count on through the switch with no gap, and packets keep flowing (at most %zu calls without one, "
          @"one packet period is %zu calls)", c.name, trace.longestGap, period);

    uint32_t elapsed = 0;
    for (size_t i = 0; i < trace.count; i++) elapsed += trace.packets[i].timestamp;
    Check(encoder.rtpTimestamp == elapsed, @"%@: RTP clock advances by the packet durations (%u frames)", c.name, elapsed);
}

static void TestSwitch(void) {
    printf("HQ and LL switch\n");
    CheckSwitch((SwitchCase){ @"R1 high quality to low latency", Px7Caps(), 48000, NO, kAdaptive, 668, 0x2A0, 0xA3, 360, 0x1E0, 0xA1, 0 },
                200, @"00:00:00:00:01:01");
    CheckSwitch((SwitchCase){ @"R1 low latency to high quality", Px7Caps(), 48000, NO, kLowLatency, 360, 0x1E0, 0xA1, 668, 0x2A0, 0xA3, 3 },
                200, @"00:00:00:00:01:02");
    CheckSwitch((SwitchCase){ @"R2 48 kHz high quality to low latency", R2Caps(0xD1), 48000, YES, kAdaptive, 668, 0x390, 0xA3, 360, 0x1E0, 0xA1, 0 },
                200, @"00:00:00:00:01:03");
    CheckSwitch((SwitchCase){ @"R2 48 kHz low latency to high quality", R2Caps(0xD1), 48000, YES, kLowLatency, 360, 0x1E0, 0xA1, 668, 0x390, 0xA3, 3 },
                200, @"00:00:00:00:01:04");
    CheckSwitch((SwitchCase){ @"R1 early high quality to low latency", Px7Caps(), 48000, NO, kAdaptive, 668, 0x2A0, 0xA3, 360, 0x1E0, 0xA1, 0 },
                5, @"00:00:00:00:01:05");
    CheckSwitch((SwitchCase){ @"R1 aligned high quality to low latency", Px7Caps(), 48000, NO, kAdaptive, 668, 0x2A0, 0xA3, 360, 0x1E0, 0xA1, 0 },
                198, @"00:00:00:00:01:06");
    CheckSwitch((SwitchCase){ @"R2 aligned high quality to low latency", R2Caps(0xD1), 48000, YES, kAdaptive, 668, 0x390, 0xA3, 360, 0x1E0, 0xA1, 0 },
                199, @"00:00:00:00:01:07");
    CheckSwitch((SwitchCase){ @"R1 level 2 to low latency", Px7Caps(), 48000, NO, kAdaptive, 668, 768, 0xA3, 360, 0x1E0, 0xA1, 0, 2 },
                200, @"00:00:00:00:01:08");
    CheckSwitch((SwitchCase){ @"R2 level 2 to low latency", R2Caps(0xD1), 48000, YES, kAdaptive, 668, 1200, 0xA3, 360, 0x1E0, 0xA1, 0, 2 },
                200, @"00:00:00:00:01:09");
}

// An R1 48 kHz encoder and a model of its stream, with both presets' configurations
typedef struct {
    id<A2DPEncoder> encoder;
    CodecConfiguration *hq, *ll;
    Model model;
    Tone tone;
} Session;

static const struct aptx_config kR1HQ = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R1 };
static const struct aptx_config kR1LL = { APTX_PROFILE_LL, 48000, 2, APTX_LEVEL_R1 };

static Session OpenSession(NSInteger preset, NSString *address) {
    NSString *error = nil;
    Session s = { MakeEncoder(Px7Caps(), 48000, preset, NO, 895, address, &error),
                  [Codec() configurationForCapability:Px7Caps() sampleRate:48000 options:Options(kAdaptive, NO, address)],
                  [Codec() configurationForCapability:Px7Caps() sampleRate:48000 options:Options(kLowLatency, NO, address)],
                  ModelOpen(preset == kAdaptive ? kR1HQ : kR1LL, 895, 0),
                  { 48000, 0 } };
    return s;
}

static BOOL ThreeRuns(Trace trace, size_t back, size_t *second) {
    size_t ll = FirstWithSSRC(trace, 0, 0xA1);
    *second = FirstWithSSRC(trace, ll, 0xA3);
    return AllPackets(trace, 0, ll, 668, 0x2A0, 0xA3) && AllPackets(trace, ll, *second, 360, 0x1E0, 0xA1) &&
           AllPackets(trace, *second, trace.count, 668, 0x2A0, 0xA3) && trace.packets[*second].call >= back;
}

static void TestReversal(void) {
    printf("switch reversal\n");
    uint64_t at = 200 * 96;

    Session s = OpenSession(kAdaptive, @"00:00:00:00:02:01");
    uint64_t back = at + 2 * 96;
    s.model.gain = ^double(uint64_t f) {
        if (f < at || f > back + 192) return 1;
        if (f < back) return FadeGain(kFade - 1 - (f - at));
        return FadeGain(kFade - 1 - 192 + (f - back));
    };
    __block BOOL applied = YES;
    Trace trace = Drive(s.encoder, &s.tone, 400, &s.model, ^(size_t call) {
        if (call == 200) applied = applied && [s.encoder applyConfiguration:s.ll];
        if (call == 202) applied = applied && [s.encoder applyConfiguration:s.hq];
    });
    aptx_stream_free(s.model.stream);
    Check(applied && !trace.error && trace.mismatches == 0 && AllPackets(trace, 0, trace.count, 668, 0x2A0, 0xA3) && trace.sequenceContinuous,
          @"back to high quality 192 frames into the fade-out: fades in from the mirrored point to full gain with no reset (%zu of %zu packets "
          @"differ, all 668 bytes, SSRC 0xA3)", trace.mismatches, trace.count);

    s = OpenSession(kAdaptive, @"00:00:00:00:02:02");
    back = 211 * 96;
    s.model.gain = ^double(uint64_t f) {
        if (f < at + kFade) return f < at ? 1 : FadeGain(kFade - 1 - (f - at));
        if (f < back) return 0;
        return f < back + kFade ? FadeGain(f - back) : 1;
    };
    applied = YES;
    trace = Drive(s.encoder, &s.tone, 500, &s.model, ^(size_t call) {
        if (call == 200) applied = applied && [s.encoder applyConfiguration:s.ll];
        if (call == 211) applied = applied && [s.encoder applyConfiguration:s.hq];
    });
    aptx_stream_free(s.model.stream);
    Check(applied && !trace.error && trace.mismatches == 0 && AllPackets(trace, 0, trace.count, 668, 0x2A0, 0xA3) && trace.sequenceContinuous,
          @"back to high quality before reset: fades in on high quality right away (%zu of %zu packets differ)",
          trace.mismatches, trace.count);

    s = OpenSession(kAdaptive, @"00:00:00:00:02:03");
    s.model.gain = ^double(uint64_t f) { return SwitchGain(f, at, 227 * 96); };
    ModelAddReset(&s.model, 217 * 96, kR1LL, 0);
    ModelAddReset(&s.model, 227 * 96, kR1HQ, 3);
    applied = YES;
    trace = Drive(s.encoder, &s.tone, 850, &s.model, ^(size_t call) {
        if (call == 200) applied = applied && [s.encoder applyConfiguration:s.ll];
        if (call == 220) applied = applied && [s.encoder applyConfiguration:s.hq];
    });
    aptx_stream_free(s.model.stream);
    size_t second = 0;
    BOOL runs = ThreeRuns(trace, 227, &second);
    Check(applied && !trace.error && trace.mismatches == 0 && runs && trace.sequenceContinuous,
          @"back during low latency silence: silence through both resets, high quality again from call %zu (%zu of %zu packets differ)",
          runs ? trace.packets[second].call : 0, trace.mismatches, trace.count);

    s = OpenSession(kAdaptive, @"00:00:00:00:02:04");
    uint64_t turn = 229 * 96, silence = turn + 193;
    s.model.gain = ^double(uint64_t f) {
        if (f < turn) return SwitchGain(f, at, 217 * 96);
        if (f < silence) return FadeGain(192 - (f - turn));
        return SwitchGain(f, silence - kFade, 242 * 96);
    };
    ModelAddReset(&s.model, 217 * 96, kR1LL, 0);
    ModelAddReset(&s.model, 242 * 96, kR1HQ, 3);
    applied = YES;
    trace = Drive(s.encoder, &s.tone, 1300, &s.model, ^(size_t call) {
        if (call == 200) applied = applied && [s.encoder applyConfiguration:s.ll];
        if (call == 229) applied = applied && [s.encoder applyConfiguration:s.hq];
    });
    aptx_stream_free(s.model.stream);
    runs = ThreeRuns(trace, 242, &second);
    Check(applied && !trace.error && trace.mismatches == 0 && runs && trace.sequenceContinuous,
          @"back to high quality 192 frames into the fade-in: fades out from the mirrored point, high quality again "
          @"from call %zu, fade-in (%zu of %zu packets differ)", runs ? trace.packets[second].call : 0, trace.mismatches, trace.count);

    s = OpenSession(kAdaptive, nil);
    applied = YES;
    trace = Drive(s.encoder, &s.tone, 300, &s.model, ^(size_t call) {
        if (call == 200) applied = [s.encoder applyConfiguration:s.ll] && [s.encoder applyConfiguration:s.hq];
    });
    aptx_stream_free(s.model.stream);
    Check(applied && !trace.error && !trace.mismatches && AllPackets(trace, 0, trace.count, 668, 0x2A0, 0xA3) && trace.sequenceContinuous,
          @"cancelling at the tone's zero crossing produces the same high quality packets as uninterrupted playback");

    s = OpenSession(kAdaptive, nil);
    s.model.gain = ^double(uint64_t f) { return SwitchGain(f, at, 217 * 96); };
    ModelAddReset(&s.model, 217 * 96, kR1LL, 0);
    applied = YES;
    trace = Drive(s.encoder, &s.tone, 400, &s.model, ^(size_t call) {
        if (call == 200 || call == 221) applied = applied && [s.encoder applyConfiguration:s.ll];
        if (call == 220) applied = applied && [s.encoder applyConfiguration:s.hq];
    });
    aptx_stream_free(s.model.stream);
    Check(applied && !trace.error && !trace.mismatches && trace.count && trace.sequenceContinuous,
          @"cancelling the return during priming keeps the full 20 ms of silence on low latency");
}

static void TestLevelHold(void) {
    printf("level hold during a switch\n");
    uint64_t at = 200 * 96;

    // A drop to level 2 requested just before the switch to low latency waits, and the reset drops it
    Session s = OpenSession(kAdaptive, @"00:00:00:00:03:01");
    s.model.gain = ^double(uint64_t f) { return SwitchGain(f, at, 217 * 96); };
    ModelAddReset(&s.model, 217 * 96, kR1LL, 0);
    Trace trace = Drive(s.encoder, &s.tone, 800, &s.model, ^(size_t call) {
        if (call != 200) return;
        [s.encoder tickAdaptiveBitrate:0.6 queueDepth:3];
        [s.encoder applyConfiguration:s.ll];
    });
    aptx_stream_free(s.model.stream);
    size_t first = FirstWithSSRC(trace, 0, 0xA1);
    Check(!trace.error && trace.mismatches == 0 && AllPackets(trace, 0, first, 668, 0x2A0, 0xA3) && AllPackets(trace, first, trace.count, 360, 0x1E0, 0xA1),
          @"high quality to low latency: a level request from just before the switch is held, level 3 to the reset (%zu of %zu packets differ)",
          trace.mismatches, trace.count);

    // The adapter made for high quality drops a tier during the switch: the low-latency stream is held, the reset takes the tier
    s = OpenSession(kLowLatency, @"00:00:00:00:03:02");
    s.model.gain = ^double(uint64_t f) { return SwitchGain(f, at, 215 * 96); };
    ModelAddReset(&s.model, 215 * 96, kR1HQ, 2);
    trace = Drive(s.encoder, &s.tone, 800, &s.model, ^(size_t call) {
        if (call == 200) [s.encoder applyConfiguration:s.hq];
        if (call == 203) [s.encoder tickAdaptiveBitrate:0.6 queueDepth:3];
        if (call > 200) [s.encoder tickAdaptiveBitrate:0.002 queueDepth:0];
    });
    aptx_stream_free(s.model.stream);
    first = FirstWithSSRC(trace, 0, 0xA3);
    Check(!trace.error && trace.mismatches == 0 && AllPackets(trace, 0, first, 360, 0x1E0, 0xA1) && AllPackets(trace, first, trace.count, 668, 0x300, 0xA3),
          @"low latency to high quality with a tier drop during the switch: low latency unchanged to the reset, then level 2 (timestamp 0x300, "
          @"%zu of %zu packets differ)", trace.mismatches, trace.count);
}

static void TestStreamWillStartDuringSwitch(void) {
    printf("streamWillStart during a switch\n");
    struct { NSString *name; NSInteger from; NSString *address; struct aptx_config to; uint8_t level; size_t length; uint32_t timestamp, ssrc; } cases[] = {
        { @"high quality to low latency", kAdaptive, @"00:00:00:00:04:01", kR1LL, 0, 360, 0x1E0, 0xA1 },
        { @"low latency to high quality", kLowLatency, @"00:00:00:00:04:02", kR1HQ, 3, 668, 0x2A0, 0xA3 },
    };
    for (size_t c = 0; c < 2; c++) {
        Session s = OpenSession(cases[c].from, cases[c].address);
        CodecConfiguration *target = cases[c].from == kAdaptive ? s.ll : s.hq;
        __block BOOL applied = NO;
        uint64_t reset = cases[c].from == kAdaptive ? 217 * 96 : 215 * 96;
        s.model.gain = ^double(uint64_t f) { return SwitchGain(f, 200 * 96, reset); };
        Trace before = Drive(s.encoder, &s.tone, 211, &s.model, ^(size_t call) {
            if (call == 200) applied = [s.encoder applyConfiguration:target];
        });
        aptx_stream_free(s.model.stream);
        uint16_t next = s.encoder.rtpSequence;
        [s.encoder streamWillStart];
        Model fresh = ModelOpen(cases[c].to, 895, cases[c].level);
        Trace after = Drive(s.encoder, &s.tone, 700, &fresh, nil);
        aptx_stream_free(fresh.stream);
        Check(applied && !before.error && before.count && before.packets[before.count - 1].call < 210 && before.mismatches == 0 &&
              after.error == nil && after.mismatches == 0 && after.count >= 100 &&
              AllPackets(after, 0, after.count, cases[c].length, cases[c].timestamp, cases[c].ssrc) && after.packets[0].sequence == next &&
              after.sequenceContinuous,
              @"%@, restarted mid-packet: a new %zu-byte stream (timestamp 0x%04X, SSRC 0x%02X) at full gain "
              @"over 1.4 s, sequence from %u (%zu of %zu packets differ)", cases[c].name, after.packets[0].length,
              after.packets[0].timestamp, after.packets[0].ssrc, next, after.mismatches, after.count);
        if (cases[c].to.profile == APTX_PROFILE_HQ) {
            for (int i = 0; i < 300; i++) [s.encoder tickAdaptiveBitrate:0.002 queueDepth:0];
            [s.encoder tickAdaptiveBitrate:0.002 queueDepth:3];
            NSArray<NSNumber *> *down = Timestamps(s.encoder, &s.tone, 100);
            Check(Follows(down, 0x2A0, 0x300), @"%@: after the restart the level hold is off, a queue of 3 moves level 3 to 2", cases[c].name);
        }
        next = s.encoder.rtpSequence;
        CodecConfiguration *original = cases[c].from == kAdaptive ? s.hq : s.ll;
        BOOL changed = [s.encoder applyConfiguration:original];
        [s.encoder streamWillStart];
        fresh = ModelOpen(cases[c].from == kAdaptive ? kR1HQ : kR1LL, 895, 0);
        Trace paused = Drive(s.encoder, &s.tone, 100, &fresh, nil);
        aptx_stream_free(fresh.stream);
        Check(changed && !paused.error && paused.count && paused.mismatches == 0 && paused.sequenceContinuous && paused.packets[0].sequence == next,
              @"%@, switched back while paused: START uses the selected profile from frame zero", cases[c].name);
    }
}

#pragma mark - SUSPEND and START through MediaStreamer

typedef NS_ENUM(int, LinkMode) { LinkTakes, LinkRefuses, LinkTakesHalfOnce };

// The media socket as bluetoothd's end sees it: takes whole sends, refuses them (EAGAIN, the send buffer still full), or takes
// half of the next send and refuses after that. Keeps every byte it took. Nothing reaches the fd, so it always polls writable
@interface HeadsetSocket : L2CAPSocket
@property (nonatomic) LinkMode mode;
@property (nonatomic, readonly) NSUInteger refused;
@property (nonatomic, readonly) NSData *taken;
@end

@implementation HeadsetSocket {
    NSMutableData *_taken;
    LinkMode _mode;
    NSUInteger _refused;
}

- (instancetype)initWithFD:(int)fd outMTU:(uint16_t)outMTU {
    if ((self = [super initWithFD:fd outMTU:outMTU])) _taken = [NSMutableData data];
    return self;
}

- (LinkMode)mode { @synchronized (self) { return _mode; } }
- (void)setMode:(LinkMode)mode { @synchronized (self) { _mode = mode; } }
- (NSUInteger)refused { @synchronized (self) { return _refused; } }
- (NSData *)taken { @synchronized (self) { return [_taken copy]; } }

- (ssize_t)sendBytes:(const void *)bytes length:(size_t)length {
    @synchronized (self) {
        if (_mode == LinkRefuses) {
            _refused++;
            errno = EAGAIN;
            return -1;
        }
        size_t count = _mode == LinkTakesHalfOnce ? length / 2 : length;
        if (_mode == LinkTakesHalfOnce) _mode = LinkRefuses;
        [_taken appendBytes:bytes length:count];
        return (ssize_t)count;
    }
}

@end

// Wraps an encoder and keeps a copy of every packet it put out, and counts the streamWillStart calls. Passes streamWillStart on
// only when the wrapped encoder has it
@interface CopyingEncoder : NSObject <A2DPEncoder>
- (instancetype)initWithEncoder:(id<A2DPEncoder>)inner;
@property (nonatomic, readonly) NSArray<NSData *> *packets;
@property (nonatomic, readonly) NSUInteger startHooks;
@end

@implementation CopyingEncoder {
    id<A2DPEncoder> _inner;
    NSMutableArray<NSData *> *_packets;
    NSUInteger _startHooks;
}

- (instancetype)initWithEncoder:(id<A2DPEncoder>)inner {
    if ((self = [super init])) {
        _inner = inner;
        _packets = [NSMutableArray array];
    }
    return self;
}

- (size_t)framesPerCall { return _inner.framesPerCall; }
- (double)bitrateKbps { return _inner.bitrateKbps; }
- (NSArray<NSData *> *)packets { @synchronized (self) { return [_packets copy]; } }
- (NSUInteger)startHooks { @synchronized (self) { return _startHooks; } }

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    NSArray<NSData *> *packets = [_inner encode:pcm error:error];
    @synchronized (self) {
        for (NSData *packet in packets) [_packets addObject:[packet copy]];
    }
    return packets;
}

- (void)streamWillStart {
    @synchronized (self) { _startHooks++; }
    [_inner streamWillStart];
}

- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(streamWillStart)) return [_inner respondsToSelector:selector];
    return [super respondsToSelector:selector] || [_inner respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector {
    return [_inner respondsToSelector:selector] ? _inner : nil;
}

@end

static BOOL SpinUntil(double seconds, BOOL (^condition)(void)) {
    uint64_t end = mach_absolute_time() + BBSecondsToTicks(seconds);
    while (!condition()) {
        if (mach_absolute_time() >= end) return NO;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
    }
    return YES;
}

typedef struct {
    NSString *error;
    NSData *taken;                 // every byte the headset got, in order
    NSUInteger restartOffset;      // bytes it had got when the stream paused
    NSArray<NSData *> *packets;    // every packet the encoder put out
    NSUInteger firstAfterStart;    // index in packets of the first one encoded after START
    NSUInteger secondStartAt;      // index in packets of the first one encoded after the second start call
    NSUInteger startHooks;         // streamWillStart calls from the restart on
} SuspendRun;

// A tone through MediaStreamer into a HeadsetSocket, as A2DPSource streams it: about 0.3 s taken whole, then the link holds a
// packet back as SUSPEND arrives (refused, or half taken and the rest refused), pause, start (which runs the encoder's start
// hook), about 0.1 s taken whole, start again while streaming (a crossing START), and about 0.1 s more
static SuspendRun RunSuspendAndStart(id<A2DPEncoder> inner, uint16_t mtu, LinkMode heldBack) {
    SuspendRun run = { nil };
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        run.error = [NSString stringWithFormat:@"socketpair failed: errno %d", errno];
        return run;
    }
    HeadsetSocket *socket = [[HeadsetSocket alloc] initWithFD:fds[0] outMTU:mtu];
    CopyingEncoder *encoder = [[CopyingEncoder alloc] initWithEncoder:inner];
    @autoreleasepool {
        ToneSource *source = [[ToneSource alloc] initWithRate:48000 seconds:10];
        MediaStreamer *streamer = [[MediaStreamer alloc] initWithSocket:socket rate:48000 source:source encoder:encoder label:@"suspend"];
        [streamer start];
        BOOL streamed = SpinUntil(2, ^BOOL { return socket.taken.length >= 20 * (NSUInteger)mtu / 2; });
        socket.mode = heldBack;
        BOOL held = SpinUntil(1, ^BOOL { return socket.refused > 0; });
        [streamer pause];
        run.firstAfterStart = encoder.packets.count;
        run.restartOffset = socket.taken.length;
        socket.mode = LinkTakes;
        NSUInteger hooksBefore = encoder.startHooks;
        [streamer start];
        BOOL resumed = SpinUntil(2, ^BOOL { return encoder.packets.count >= run.firstAfterStart + 8; });
        run.secondStartAt = encoder.packets.count;
        [streamer start];
        BOOL continued = SpinUntil(2, ^BOOL { return encoder.packets.count >= run.secondStartAt + 8; });
        [streamer pause];
        run.startHooks = encoder.startHooks - hooksBefore;
        if (!streamed || !held || !resumed || !continued) {
            run.error = [NSString stringWithFormat:@"stream did not get going (streamed %d, packet held back %d, resumed %d, continued %d)",
                         streamed, held, resumed, continued];
        }
    }
    run.taken = socket.taken;
    run.packets = encoder.packets;
    [socket close];
    close(fds[1]);
    return run;
}

static uint16_t Sequence(NSData *packet) {
    const uint8_t *p = packet.bytes;
    return packet.length >= 4 ? (uint16_t)(p[2] << 8 | p[3]) : 0;
}

// RTP sequence number of the first packet the headset got after the restart
static uint16_t SequenceAfterRestart(SuspendRun run) {
    return run.taken.length >= run.restartOffset + 4 ? Sequence([run.taken subdataWithRange:NSMakeRange(run.restartOffset, 4)]) : 0;
}

// The bytes the headset got from the restart on begin with these, in this order
static BOOL ResumesWith(SuspendRun run, NSArray<NSData *> *expected) {
    NSUInteger at = run.restartOffset;
    for (NSData *part in expected) {
        if (at + part.length > run.taken.length || ![[run.taken subdataWithRange:NSMakeRange(at, part.length)] isEqualToData:part]) return NO;
        at += part.length;
    }
    return YES;
}

static NSString *ResumeSummary(SuspendRun run) {
    if (run.restartOffset >= run.taken.length || run.firstAfterStart == 0) return @"nothing after the restart";
    NSData *leftover = run.packets[run.firstAfterStart - 1];
    NSData *fresh = run.firstAfterStart < run.packets.count ? run.packets[run.firstAfterStart] : nil;
    NSUInteger length = MIN(leftover.length, run.taken.length - run.restartOffset);
    NSData *head = [run.taken subdataWithRange:NSMakeRange(run.restartOffset, length)];
    if ([head isEqualToData:leftover]) return @"the headset got the packet left over from before the pause first";
    if (fresh && head.length >= fresh.length && [[head subdataWithRange:NSMakeRange(0, fresh.length)] isEqualToData:fresh]) {
        return @"the headset got the restarted stream's first packet first";
    }
    return [NSString stringWithFormat:@"the headset got something else first: %@", Hex([head subdataWithRange:NSMakeRange(0, MIN(16, head.length))])];
}

// After SUSPEND and START with the aptX Adaptive encoder restarted by its hook, the headset's first bytes come from the restarted
// stream, except the rest of a packet already partly written. An encoder without the hook (classic aptX) carries its leftover
// packet across, as its stream continues
static void TestSuspendLeftover(void) {
    printf("SUSPEND and START through MediaStreamer\n");
    NSString *error = nil;
    SuspendRun whole = RunSuspendAndStart(MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, @"00:00:00:00:05:01", &error), 895, LinkRefuses);
    Check(whole.error == nil && whole.firstAfterStart > 0 && whole.firstAfterStart < whole.packets.count &&
          ResumesWith(whole, @[whole.packets[whole.firstAfterStart]]),
          @"a whole packet held back at SUSPEND: after START the headset gets the restarted stream's first packet first (%@%@)",
          ResumeSummary(whole), whole.error ? [@", " stringByAppendingString:whole.error] : @"");
    uint16_t lastSent = whole.firstAfterStart >= 2 ? Sequence(whole.packets[whole.firstAfterStart - 2]) : 0;
    Check(whole.error == nil && whole.firstAfterStart >= 2 && SequenceAfterRestart(whole) == (uint16_t)(lastSent + 1),
          @"the RTP sequence has no gap across the restart: last packet sent before the pause %u, first after START %u", lastSent,
          SequenceAfterRestart(whole));

    BOOL sequenceRuns = whole.error == nil && whole.firstAfterStart > 0;
    NSData *silence = FirstPayload(0);
    BOOL hasTone = silence != nil;
    for (NSUInteger i = whole.firstAfterStart; sequenceRuns && i < whole.packets.count; i++) {
        if (i > whole.firstAfterStart) sequenceRuns = Sequence(whole.packets[i]) == (uint16_t)(Sequence(whole.packets[i - 1]) + 1);
        NSData *payload = Payload(whole.packets[i]);
        hasTone = hasTone && payload && ![payload isEqualToData:silence];
    }
    Check(sequenceRuns && hasTone && whole.startHooks == 1 && whole.secondStartAt > whole.firstAfterStart &&
          whole.packets.count >= whole.secondStartAt + 8,
          @"start while streaming (a crossing START) leaves the stream alone: start hook calls from the restart on %lu, sequence %@, "
          @"%@ silent startup payload, %lu packets after the second start", (unsigned long)whole.startHooks, sequenceRuns ? @"continuous" : @"broken",
          hasTone ? @"no" : @"a", (unsigned long)(whole.packets.count - whole.secondStartAt));

    SuspendRun partial = RunSuspendAndStart(MakeEncoder(Px7Caps(), 48000, kAdaptive, NO, 895, @"00:00:00:00:05:02", &error), 895,
                                            LinkTakesHalfOnce);
    BOOL partialOk = partial.error == nil && partial.firstAfterStart > 0 && partial.firstAfterStart < partial.packets.count;
    NSData *cut = partialOk ? partial.packets[partial.firstAfterStart - 1] : nil;
    NSData *rest = cut ? [cut subdataWithRange:NSMakeRange(cut.length / 2, cut.length - cut.length / 2)] : nil;
    Check(partialOk && ResumesWith(partial, @[rest, partial.packets[partial.firstAfterStart]]),
          @"half a packet written at SUSPEND: after START the headset gets its other %lu bytes, then the restarted stream's first packet%@",
          (unsigned long)rest.length, partial.error ? [@", " stringByAppendingString:partial.error] : @"");

    A2DPCodec *aptx = [A2DPCodec codecWithID:CodecIDAptX];
    CodecOptions *options = [CodecOptions new];
    CodecConfiguration *configuration = [aptx configurationForCapability:aptx.fullCapabilityElement sampleRate:48000 options:options];
    id<A2DPEncoder> classic = configuration ? [aptx encoderForConfiguration:configuration outMTU:895 options:options error:&error] : nil;
    SuspendRun carried = classic ? RunSuspendAndStart(classic, 895, LinkRefuses) : (SuspendRun){ @"no classic aptX encoder" };
    BOOL carriedOk = carried.error == nil && carried.firstAfterStart > 0 && carried.firstAfterStart < carried.packets.count;
    Check(carriedOk && ResumesWith(carried, @[carried.packets[carried.firstAfterStart - 1], carried.packets[carried.firstAfterStart]]),
          @"classic aptX (no start hook): the packet held back at SUSPEND goes out first after START, then the stream continues (%@%@)",
          ResumeSummary(carried), carried.error ? [@", " stringByAppendingString:carried.error] : @"");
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
    Trace run = Drive(encoder, &tone, 100, NULL, nil);
    Check(run.error == nil && run.count > 0 && run.packets[0].length == 668, @"the encoder keeps streaming 668-byte packets");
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
// on the caller's thread), with the tick before every call
static void TestNoAllocationAcrossSwitch(NSData *caps, BOOL r2) {
    NSString *address = r2 ? @"00:00:00:00:05:03" : @"00:00:00:00:05:02";
    NSString *error = nil;
    id<A2DPEncoder> encoder = MakeEncoder(caps, 48000, kAdaptive, r2, 895, address, &error);
    CodecConfiguration *ll = [Codec() configurationForCapability:caps sampleRate:48000 options:Options(kLowLatency, r2, address)];
    CodecConfiguration *hq = [Codec() configurationForCapability:caps sampleRate:48000 options:Options(kAdaptive, r2, address)];
    if (!encoder || !ll || !hq) {
        Check(NO, @"R%d: switch allocation fixture failed (%@)", r2 ? 2 : 1, error);
        return;
    }
    size_t frames = encoder.framesPerCall, blocks = 500, calls = 600;
    NSMutableData *pcm = [NSMutableData dataWithLength:blocks * frames * kPCMBytesPerSample];
    int32_t *values = calloc(blocks * frames * 2, sizeof(int32_t));
    Tone tone = { 48000, 0 };
    ToneFill(&tone, blocks * frames, pcm.mutableBytes, values);
    free(values);
    const uint8_t *bytes = pcm.bytes;
    __block size_t packets = 0, call = 0;
    __block BOOL failed = NO;
    __block uint32_t lastSSRC = 0;
    __block uint64_t maxTicks = 0;
    void (^step)(void) = ^{
        @autoreleasepool {
            [encoder tickAdaptiveBitrate:0.0005 queueDepth:0];
            NSString *encodeError = nil;
            uint64_t begin = mach_absolute_time();
            NSArray<NSData *> *output = [encoder encode:bytes + (call++ % blocks) * frames * kPCMBytesPerSample error:&encodeError];
            maxTicks = MAX(maxTicks, mach_absolute_time() - begin);
            if (!output) failed = YES;
            packets += output.count;
            for (NSData *packet in output) lastSSRC = ReadBE32((const uint8_t *)packet.bytes + 8);
        }
    };
    for (size_t i = 0; i < 200; i++) step();
    for (CodecConfiguration *target in @[ll, hq]) {
        maxTicks = 0;
        packets = 0;
        lastSSRC = 0;
        BOOL applied = [encoder applyConfiguration:target];
        long counted = CountAllocations(^{
            for (size_t i = 0; i < calls; i++) step();
        });
        Check(applied && !failed && frames == (r2 ? 48 : 96) && counted == 0 && lastSSRC == (target == ll ? 0xA1 : 0xA3),
              @"R%d switch to %@: %ld allocation calls over %zu encode and tickAdaptiveBitrate calls (%zu frames, %zu packets, final SSRC 0x%02X)",
              r2 ? 2 : 1, target == ll ? @"low latency" : @"high quality", counted, calls, frames, packets, lastSSRC);
        printf("    encode time per call across the switch: max %.1f us\n", BBTicksToSeconds(maxTicks) * 1e6);
    }
}

static void TestNoAllocationForDecoder(NSData *caps, BOOL r2) {
    struct { NSString *name; NSInteger preset; size_t packetFrames; } cases[] = {
        { @"high quality", kAdaptive, r2 ? 912 : 672 }, { @"low latency", kLowLatency, 480 }
    };
    for (size_t c = 0; c < 2; c++) {
        NSString *error = nil;
        id<A2DPEncoder> encoder = MakeEncoder(caps, 48000, cases[c].preset, r2, 895, @"00:00:00:00:00:05", &error);
        size_t frames = encoder.framesPerCall, blocks = 500, warmup = 200, calls = 10000;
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
        for (size_t i = 0; i < warmup; i++) step(i);
        packets = 0;
        ticks = maxTicks = 0;
        long counted = CountAllocations(^{
            for (size_t i = 0; i < calls; i++) step(i);
        });
        size_t expected = (warmup + calls) * frames / cases[c].packetFrames - warmup * frames / cases[c].packetFrames;
        Check(!failed && frames == (r2 ? 48 : 96) && packets == expected && counted == 0,
              @"R%d %@: %ld allocation calls over %zu encode and tickAdaptiveBitrate calls (%zu packets, expected %zu)",
              r2 ? 2 : 1, cases[c].name, counted, calls, packets, expected);
        printf("    encode time per call (%zu frames, %.1f ms of audio): mean %.1f us, max %.1f us\n", frames, frames * 1000.0 / 48000,
               BBTicksToSeconds(ticks) / calls * 1e6, BBTicksToSeconds(maxTicks) * 1e6);
    }
    TestNoAllocationAcrossSwitch(caps, r2);
}

static void TestNoAllocation(void) {
    printf("no allocation on the encode path\n");
    if (!InstallCounters()) {
        Check(NO, @"allocation counters installed");
        return;
    }
    TestNoAllocationForDecoder(Px7Caps(), NO);
    TestNoAllocationForDecoder(R2Caps(0xD1), YES);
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
            TestAdaptiveRateAndRevision();
            TestR2Configuration();
            TestPackets();
            TestStreamWillStart();
            TestAdaptiveBitrate();
            TestApplyConfiguration();
            TestSwitch();
            TestReversal();
            TestLevelHold();
            TestStreamWillStartDuringSwitch();
            TestSuspendLeftover();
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
