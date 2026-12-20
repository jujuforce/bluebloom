// Idle suspend decision (Engine/A2DPSource.m A2DPIdleStepFor, run by the 200 ms idle tick): with each "Pause Bluetooth when
// silent" choice the stream suspends only once it has been silent for longer than the chosen time (4 s by default, 30 s, 5 min),
// never with Never (0), and a suspended stream resumes on sound the same way whatever the choice.
// bazel test //tools/codectest:idle_suspend (or bazel run). Exit code is 0 when everything passes.

#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>
#include <stdatomic.h>

#import "A2DPProtocol.h"
#import "A2DPSource.h"
#import "BBLog.h"
#import "SystemAudio.h"

static int gFailures;

static void Check(BOOL ok, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
static void Check(BOOL ok, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    printf("  [%s] %s\n", ok ? "PASS" : "FAIL", text.UTF8String);
    if (!ok) gFailures++;
}

static A2DPIdleStep Streaming(double quiet, double idleSuspend) {
    return A2DPIdleStepFor(YES, NO, quiet, 0, idleSuspend);
}

static void TestSuspendAfterChoice(void) {
    printf("suspend after the chosen silence\n");
    Check(A2DPDefaultIdleSuspendSeconds == 4, @"the default is 4 s (%g)", A2DPDefaultIdleSuspendSeconds);
    const double choices[] = { 4, 30, 300 };
    for (size_t i = 0; i < sizeof choices / sizeof choices[0]; i++) {
        double limit = choices[i];
        Check(Streaming(limit - 0.2, limit) == A2DPIdleStepNone && Streaming(0, limit) == A2DPIdleStepNone,
              @"%g s: still streaming after %g s of silence", limit, limit - 0.2);
        Check(Streaming(limit + 0.2, limit) == A2DPIdleStepSuspend, @"%g s: suspends after %g s of silence", limit, limit + 0.2);
    }
    Check(Streaming(4.2, 30) == A2DPIdleStepNone && Streaming(29.8, 300) == A2DPIdleStepNone,
          @"30 s waits past 4 s, 5 min waits past 30 s");
}

static void TestNever(void) {
    printf("never\n");
    const double quiet[] = { 4.2, 30.2, 300.2, 86400 };
    BOOL suspended = NO;
    for (size_t i = 0; i < sizeof quiet / sizeof quiet[0]; i++) suspended = suspended || Streaming(quiet[i], 0) != A2DPIdleStepNone;
    Check(!suspended, @"Never (0) keeps streaming through any silence, up to a day");
}

static void TestResume(void) {
    printf("resume on sound\n");
    const double choices[] = { 4, 30, 300, 0 };
    for (size_t i = 0; i < sizeof choices / sizeof choices[0]; i++) {
        double limit = choices[i];
        Check(A2DPIdleStepFor(NO, YES, 0.2, 1.2, limit) == A2DPIdleStepResume, @"%g s: a suspended stream resumes on sound", limit);
        Check(A2DPIdleStepFor(NO, YES, 0.2, 0.8, limit) == A2DPIdleStepNone, @"%g s: not within 1 s of the SUSPEND", limit);
        Check(A2DPIdleStepFor(NO, YES, 0.6, 10, limit) == A2DPIdleStepNone, @"%g s: not while it stays silent", limit);
        Check(A2DPIdleStepFor(NO, NO, 0.2, 10, limit) == A2DPIdleStepNone,
              @"%g s: not when the stream is not resumable", limit);
    }
}

@interface SystemAudioSource (IdleTest)
- (void)receiveChunk:(const float *)samples frames:(UInt32)frames rate:(double)rate;
@end

@interface A2DPSource (IdleTest)
- (void)idleTick;
@end

@interface OfflineSession : A2DPSource
@property (nonatomic) SystemAudioSource *capture;
@property (nonatomic) int starts;
@end

@implementation OfflineSession
- (void)write:(NSData *)packet {
    const uint8_t *bytes = packet.bytes;
    if (!NSThread.isMainThread || packet.length != 3 || bytes[1] != kSigStart) {
        Check(NO, @"expected only a START on the main queue");
        return;
    }
    self.starts++;
    [self setValue:nil forKey:@"pendingReply"];
}
@end

static void SetSuspendedFor(OfflineSession *session, double seconds) {
    [session setValue:@(mach_absolute_time() - BBSecondsToTicks(seconds)) forKey:@"suspendedTicks"];
}

static void *CaptureField(SystemAudioSource *capture, const char *name) {
    Ivar field = class_getInstanceVariable(SystemAudioSource.class, name);
    if (!field) exit(2);
    return (uint8_t *)(__bridge void *)capture + ivar_getOffset(field);
}

static void AgeSound(SystemAudioSource *capture) {
    atomic_store((_Atomic uint64_t *)CaptureField(capture, "_lastSoundTicks"), mach_absolute_time() - BBSecondsToTicks(2));
}

static OfflineSession *SuspendedSession(BOOL remote, double seconds) {
    OfflineSession *session = [OfflineSession new];
    SystemAudioSource *capture = [SystemAudioSource new];
    AudioStreamBasicDescription format = { .mSampleRate = 48000 };
    [capture setValue:[NSValue valueWithBytes:&format objCType:@encode(AudioStreamBasicDescription)] forKey:@"format"];
    [capture setValue:@YES forKey:@"pollMode"];
    [capture setValue:@96000 forKey:@"capacity"];
    *(float **)CaptureField(capture, "_ring") = calloc(96000 * 2, sizeof(float));
    AgeSound(capture);
    session.capture = capture;
    session.useVirtualDevice = YES;
    [session setValue:capture forKey:@"systemAudio"];
    const NSInteger mediaReady = 7;
    [session setValue:@(mediaReady) forKey:@"state"];
    [session setValue:@YES forKey:remote ? @"remoteSuspended" : @"idleSuspended"];
    SetSuspendedFor(session, seconds);
    return session;
}

static void Fetch(OfflineSession *session, BOOL sound) {
    float samples[4800 * 2] = {0};
    if (sound) samples[4800 * 2 - 1] = 0.25f;
    [session.capture receiveChunk:samples frames:4800 rate:48000];
}

static void DrainMainQueue(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ CFRunLoopStop(CFRunLoopGetMain()); });
    if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 2, false) != kCFRunLoopRunStopped) exit(2);
}

static void TestTimerPhases(void) {
    const int suspendedMs[] = {20578, 5391, 5594, 6189, 2783};
    const int phases[] = {1, 50, 100, 150, 199};
    for (size_t i = 0; i < sizeof suspendedMs / sizeof suspendedMs[0]; i++) {
        int wait = 0;
        int starts = 0;
        for (size_t j = 0; j < sizeof phases / sizeof phases[0]; j++) {
            OfflineSession *session = SuspendedSession(NO, (suspendedMs[i] - 200) / 1000.0);
            [session idleTick];
            SetSuspendedFor(session, (suspendedMs[i] - 200 + phases[j]) / 1000.0);
            Fetch(session, YES);
            DrainMainQueue();
            if (!session.starts) wait += 200 - phases[j];
            SetSuspendedFor(session, suspendedMs[i] / 1000.0);
            [session idleTick];
            starts += session.starts;
        }
        Check(starts == 5 && wait == 0, @"simulation, %d ms suspended to timer: %d STARTs, %d ms total timer wait across five phases",
              suspendedMs[i], starts, wait);
    }
}

static void TestNotifications(void) {
    OfflineSession *session = SuspendedSession(NO, 3);
    SystemAudioSource *capture = session.capture;
    __block int events = 0;
    capture.suspendedSoundHandler = ^{ events++; };
    Fetch(session, YES);
    DrainMainQueue();
    Check(events == 0, @"streaming fetches skip sound notifications");
    capture.lowPower = YES;
    Fetch(session, NO);
    DrainMainQueue();
    Check(events == 0, @"a silent fetch after recent sound sends no notification");
    float frame[] = {0.25f, 0};
    [capture receiveChunk:frame frames:1 rate:48000];
    DrainMainQueue();
    Check(events == 1, @"one audible frame sends one notification");
    events = 0;
    for (int i = 0; i < 32; i++) Fetch(session, YES);
    DrainMainQueue();
    Check(events == 1, @"32 audible fetches of 4800 frames coalesce into one notification");
    events = 0;
    Fetch(session, YES);
    DrainMainQueue();
    Check(events == 1, @"sound still signals with a full ring");
    events = 0;
    Fetch(session, YES);
    capture.lowPower = NO;
    DrainMainQueue();
    Check(events == 0, @"leaving low power cancels outstanding notifications");
}

static void TestSoundEvents(void) {
    OfflineSession *session = SuspendedSession(NO, 3);
    [session idleTick];
    Fetch(session, YES);
    [session idleTick];
    DrainMainQueue();
    Check(session.starts == 1, @"a timer racing queued sound sends just one START");

    session = SuspendedSession(NO, 3);
    [session idleTick];
    float samples[4410 * 2] = {0};
    samples[2205 * 2] = 0.25f;
    [session.capture receiveChunk:samples frames:4410 rate:44100];
    DrainMainQueue();
    Check(session.starts == 1, @"sound converted from 44.1 to 48 kHz sends one START before the next tick");

    session = SuspendedSession(NO, 0.1);
    [session idleTick];
    Fetch(session, YES);
    DrainMainQueue();
    Check(!session.starts, @"sound within the one-second guard waits");
    SetSuspendedFor(session, 1.2);
    [session idleTick];
    Check(session.starts == 1, @"the timer still resumes recent sound after the guard");

    session = SuspendedSession(YES, 3);
    Fetch(session, YES);
    [session idleTick];
    Fetch(session, YES);
    DrainMainQueue();
    Check(!session.starts, @"continuous sound respects a remote suspension");
    AgeSound(session.capture);
    [session idleTick];
    Fetch(session, YES);
    Check(!session.starts, @"the fetch does not send START inline");
    DrainMainQueue();
    Check(session.starts == 1, @"new sound after observed silence resumes a remote suspension");
}

static void TestStaleEvents(void) {
    OfflineSession *session;
    for (NSString *flag in @[@"stopping", @"commandInFlight", @"pendingReconfigure", @"pendingStallRecovery", @"testFinished"]) {
        session = SuspendedSession(NO, 3);
        [session idleTick];
        Fetch(session, YES);
        [session setValue:@YES forKey:flag];
        DrainMainQueue();
        Check(!session.starts, @"queued sound respects %@", flag);
    }

    session = SuspendedSession(NO, 3);
    [session idleTick];
    Fetch(session, YES);
    [session.capture stop];
    DrainMainQueue();
    Check(!session.starts, @"stopping capture cancels queued sound");

    session = SuspendedSession(NO, 3);
    [session idleTick];
    Fetch(session, YES);
    AgeSound(session.capture);
    DrainMainQueue();
    Check(!session.starts, @"stale sound no longer qualifies at delivery");

    session = SuspendedSession(NO, 3);
    [session idleTick];
    Fetch(session, YES);
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"BBExpTestSuspendAfterSeconds": @1}];
    DrainMainQueue();
    Check(!session.starts, @"queued sound cannot preempt the test schedule");
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"BBExpTestSuspendAfterSeconds": @0}];
}

int main(void) {
    @autoreleasepool {
        TestSuspendAfterChoice();
        TestNever();
        TestResume();
        TestTimerPhases();
        TestNotifications();
        TestSoundEvents();
        TestStaleEvents();
        printf("%s: %d failure%s\n", gFailures ? "FAILED" : "ALL PASSED", gFailures, gFailures == 1 ? "" : "s");
    }
    return gFailures ? 1 : 0;
}
