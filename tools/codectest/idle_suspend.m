// Idle suspend decision (Engine/A2DPSource.m A2DPIdleStepFor, run by the 200 ms idle tick): with each "Pause Bluetooth when
// silent" choice the stream suspends only once it has been silent for longer than the chosen time (4 s by default, 30 s, 5 min),
// never with Never (0), and a suspended stream resumes on sound the same way whatever the choice.
// bazel test //tools/codectest:idle_suspend (or bazel run). Exit code is 0 when everything passes.

#import <Foundation/Foundation.h>

#import "A2DPSource.h"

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
              @"%g s: not after a SUSPEND from the headphones that saw no silence", limit);
    }
}

int main(void) {
    @autoreleasepool {
        TestSuspendAfterChoice();
        TestNever();
        TestResume();
        printf("%s: %d failure%s\n", gFailures ? "FAILED" : "ALL PASSED", gFailures, gFailures == 1 ? "" : "s");
    }
    return gFailures ? 1 : 0;
}
