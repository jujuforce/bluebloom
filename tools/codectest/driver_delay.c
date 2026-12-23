#include "VirtualDeviceProtocol.h"
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

extern void *BlueBloom_Create(CFAllocatorRef, CFUUIDRef);
static AudioServerPlugInDriverRef driver;
static const AudioObjectID plugin = kAudioObjectPlugInObject;
static AudioObjectID device;
static const AudioObjectPropertyAddress delay = { 'aptl', kAudioObjectPropertyScopeGlobal, 0 };
static const AudioObjectPropertyAddress beat = { kBBPropertyClientAlive, kAudioObjectPropertyScopeGlobal, 0 };
static const AudioObjectPropertyAddress rate = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0 };
static const AudioObjectPropertyAddress latency = { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, 0 };
static _Atomic uint64_t ticks = 1;
static UInt64 lastAction;
static unsigned requests;
static dispatch_semaphore_t forwarded;
static enum { Hold, Reject, Immediate, RejectOnce, RegisterDuringReset } response;

#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "line %d: %s\n", __LINE__, #condition); exit(1); } } while (0)

uint64_t TestClock(void) {
    return atomic_load(&ticks);
}

static void Advance(unsigned seconds) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    atomic_fetch_add(&ticks, (uint64_t)seconds * 1000000000 * timebase.denom / timebase.numer);
}

static UInt32 Read(AudioObjectID id, const AudioObjectPropertyAddress *property, UInt32 size, void *data) {
    UInt32 actual = 0;
    CHECK((*driver)->GetPropertyData(driver, id, 42, property, 0, NULL, size, &actual, data) == noErr);
    return actual;
}

static void Expect(UInt32 frames, int ms) {
    UInt32 value;
    CHECK(Read(device, &latency, sizeof(value), &value) == sizeof(value) && value == frames);
    AudioObjectPropertyAddress input = { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput, 0 };
    CHECK(Read(device, &input, sizeof(value), &value) == sizeof(value) && value == 0);
    CFNumberRef number;
    CHECK(Read(plugin, &delay, sizeof(number), &number) == sizeof(number));
    int actual;
    CHECK(CFNumberGetValue(number, kCFNumberIntType, &actual) && actual == ms);
    CFRelease(number);
}

static OSStatus Write(pid_t pid, const AudioObjectPropertyAddress *property, double value) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberDoubleType, &value);
    OSStatus status = (*driver)->SetPropertyData(driver, plugin, pid, property, 0, NULL, sizeof(number), &number);
    CFRelease(number);
    return status;
}

static void Perform(UInt64 action) {
    CHECK((*driver)->PerformDeviceConfigurationChange(driver, device, action, NULL) == noErr);
}

static OSStatus Request(AudioServerPlugInHostRef host, AudioObjectID id, UInt64 action, void *info) {
    CHECK(id == device);
    lastAction = action;
    requests++;
    UInt32 value;
    Read(device, &latency, sizeof(value), &value);
    if (response == RejectOnce) {
        response = Hold;
        return kAudioHardwareUnspecifiedError;
    }
    if (response == RegisterDuringReset) {
        response = Hold;
        CHECK(Write(45, &beat, 1) == noErr);
    }
    if (response == Reject) return kAudioHardwareUnspecifiedError;
    if (response == Immediate) Perform(action);
    if (forwarded) dispatch_semaphore_signal(forwarded);
    return noErr;
}

static OSStatus Changed(AudioServerPlugInHostRef host, AudioObjectID id, UInt32 count, const AudioObjectPropertyAddress *addresses) {
    CHECK(id == plugin);
    return noErr;
}

static void Contract(void) {
    CHECK(Write(48, &beat, 1) == kAudioHardwareIllegalOperationError);
    AudioObjectPropertyAddress devices = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0 };
    CHECK(Write(42, &beat, 1) == noErr);
    CHECK(Read(plugin, &devices, sizeof(device), &device) == sizeof(device));
    CHECK((*driver)->HasProperty(driver, plugin, 42, &delay));
    CHECK(!(*driver)->HasProperty(driver, device, 42, &delay));
    Boolean writable = false;
    CHECK((*driver)->IsPropertySettable(driver, plugin, 42, &delay, &writable) == noErr && writable);
    UInt32 size;
    CHECK((*driver)->GetPropertyDataSize(driver, plugin, 42, &delay, 0, NULL, &size) == noErr && size == sizeof(CFNumberRef));
    AudioObjectPropertyAddress list = { kAudioObjectPropertyCustomPropertyInfoList, kAudioObjectPropertyScopeGlobal, 0 };
    AudioServerPlugInCustomPropertyInfo properties[8];
    unsigned count = Read(plugin, &list, sizeof(properties), properties) / sizeof(properties[0]);
    bool found = false;
    for (unsigned i = 0; i < count; i++) {
        if (properties[i].mSelector == delay.mSelector) {
            CHECK(properties[i].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList);
            CHECK(properties[i].mQualifierDataType == kAudioServerPlugInCustomPropertyDataTypeNone);
            found = true;
        }
    }
    CHECK(found);
    Expect(11025, 250);
    CHECK(Write(43, &delay, 87) != noErr);
    // The authenticated device must refuse anonymous clients, including a goodbye.
    CHECK(Write(0, &beat, 1) == kAudioHardwareIllegalOperationError);
    CHECK(Write(0, &delay, 87) != noErr);
    CHECK(Write(0, &beat, 0) == kAudioHardwareIllegalOperationError);
    double invalid[] = { -1, 1, 87.5, 9999, 4294967383., NAN, INFINITY };
    for (unsigned i = 0; i < sizeof(invalid) / sizeof(invalid[0]); i++) CHECK(Write(42, &delay, invalid[i]) != noErr);
    CFStringRef bad = CFSTR("87");
    CHECK((*driver)->SetPropertyData(driver, plugin, 42, &delay, 0, NULL, sizeof(bad), &bad) != noErr);
    CHECK((*driver)->SetPropertyData(driver, plugin, 42, &delay, 0, NULL, 1, &bad) != noErr);
    CHECK(requests == 0);
}

static void HostDecisions(void) {
    response = Reject;
    CHECK(Write(42, &delay, 87) == kAudioHardwareUnspecifiedError);
    Expect(11025, 250);
    response = Hold;
    CHECK(Write(42, &delay, 87) == noErr && requests == 2);
    UInt64 aborted = lastAction;
    CHECK((*driver)->AbortDeviceConfigurationChange(driver, device, aborted, NULL) == noErr);
    Expect(11025, 250);
    CHECK(Write(42, &delay, 87) == noErr && requests == 3);
    UInt64 pending = lastAction;
    CHECK((*driver)->PerformDeviceConfigurationChange(driver, device, aborted, NULL) != noErr);
    Expect(11025, 250);
    Perform(pending);
    Expect(3837, 87);
    CHECK(Write(42, &delay, 87) == noErr && requests == 3);
    Float64 hz = 48000;
    CHECK((*driver)->SetPropertyData(driver, device, 42, &rate, 0, NULL, sizeof(hz), &hz) == noErr);
    UInt64 sampleRate = lastAction;
    CHECK(Write(42, &delay, 220) == noErr && requests == 5);
    Perform(sampleRate);
    Expect(4176, 87);
    Perform(lastAction);
    Expect(10560, 220);
    for (int i = 0; i < 1000; i++) CHECK(Write(42, &delay, i % 2 ? 92 : 101) == noErr);
    CHECK(requests == 6);
    Expect(10560, 220);
    Perform(lastAction);
    Expect(4416, 92);
    response = Immediate;
    CHECK(Write(42, &delay, 0) == noErr && requests == 7);
    Expect(12000, 250);
}

static void Owners(void) {
    CHECK(Write(42, &delay, 87) == noErr);
    CHECK(Write(43, &beat, 1) == noErr);
    CHECK(Write(43, &delay, 87) == noErr && requests == 8);
    CHECK(Write(42, &delay, 0) != noErr);
    CHECK(Write(42, &beat, 0) == noErr);
    Expect(4176, 87);
    CHECK(Write(42, &beat, 1) == noErr);
    CHECK(Write(43, &beat, 0) == noErr);
    Expect(12000, 250);
    CHECK(Write(42, &delay, 220) == noErr);
    Advance(15);
    CHECK(Write(43, &beat, 1) == noErr);
    Advance(6);
    CHECK(Write(42, &delay, 87) != noErr);
    CHECK(Write(43, &beat, 1) == noErr);
    Expect(12000, 250);
    response = Hold;
    CHECK(Write(43, &delay, 87) == noErr);
    UInt64 pending = lastAction;
    CHECK(Write(43, &beat, 0) == noErr);
    CHECK(Write(43, &beat, 1) == noErr);
    Perform(pending);
    Expect(12000, 250);
    CHECK(Write(43, &delay, 87) == noErr);
    Perform(lastAction);
    CHECK(Write(43, &delay, 220) == noErr);
    Advance(21);
    Perform(lastAction);
    Expect(12000, 250);
}

static void WaitForRequest(void) {
    CHECK(dispatch_semaphore_wait(forwarded, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    dispatch_release(forwarded);
    forwarded = NULL;
}

static void Superseded(void) {
    CHECK(Write(44, &beat, 1) == noErr);
    CHECK(Write(44, &delay, 220) == noErr);
    UInt64 action = lastAction;
    CHECK(Write(44, &delay, 87) == noErr && lastAction == action);
    forwarded = dispatch_semaphore_create(0);
    CHECK((*driver)->AbortDeviceConfigurationChange(driver, device, action, NULL) == noErr);
    WaitForRequest();
    CHECK(lastAction != action);
    Expect(12000, 250);
    Perform(lastAction);
    Expect(4176, 87);
    CHECK(Write(44, &delay, 220) == noErr);
    Advance(21);
    CHECK(Write(44, &beat, 1) == noErr);
    Perform(lastAction);
    Expect(12000, 250);
}

static void PublishDuringReset(void) {
    response = Immediate;
    CHECK(Write(44, &delay, 87) == noErr);
    response = RegisterDuringReset;
    CHECK(Write(44, &beat, 0) == noErr);
    AudioObjectPropertyAddress devices = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectID published;
    CHECK(Read(plugin, &devices, sizeof(published), &published) == sizeof(published) && published == device);
    Perform(lastAction);
    Expect(12000, 250);
}

static void DeniedReplacement(void) {
    response = Immediate;
    CHECK(Write(45, &delay, 87) == noErr);
    response = RejectOnce;
    unsigned before = requests;
    forwarded = dispatch_semaphore_create(0);
    CHECK(Write(45, &delay, 220) == kAudioHardwareUnspecifiedError);
    WaitForRequest();
    CHECK(requests == before + 2);
    Expect(4176, 87);
    Perform(lastAction);
    Expect(12000, 250);

    CHECK(Write(45, &delay, 220) == noErr);
    Perform(lastAction);
    CHECK(Write(45, &delay, 87) == noErr);
    forwarded = dispatch_semaphore_create(0);
    CHECK((*driver)->AbortDeviceConfigurationChange(driver, device, lastAction, NULL) == noErr);
    WaitForRequest();
    Expect(10560, 220);
    UInt64 reset = lastAction;
    CHECK(Write(46, &beat, 1) == noErr);
    CHECK(Write(46, &delay, 120) == noErr && lastAction == reset);
    Perform(reset);
    Expect(5760, 120);

    CHECK(Write(46, &delay, 0) == noErr);
    forwarded = dispatch_semaphore_create(0);
    CHECK((*driver)->AbortDeviceConfigurationChange(driver, device, lastAction, NULL) == noErr);
    WaitForRequest();
    Expect(5760, 120);
    UInt64 release = lastAction;
    CHECK(Write(46, &beat, 1) == noErr && lastAction == release);
    Perform(release);
    Expect(12000, 250);

    CHECK(Write(46, &delay, 87) == noErr);
    Perform(lastAction);
    CHECK(Write(46, &delay, 220) == noErr);
    forwarded = dispatch_semaphore_create(0);
    CHECK((*driver)->AbortDeviceConfigurationChange(driver, device, lastAction, NULL) == noErr);
    WaitForRequest();
    CHECK((*driver)->AbortDeviceConfigurationChange(driver, device, lastAction, NULL) == noErr);
    before = requests;
    for (int i = 0; i < 100; i++) CHECK(Write(46, &beat, 1) == noErr);
    CHECK(requests == before);
    Expect(4176, 87);
    CHECK(Write(47, &beat, 1) == noErr && requests == before + 1);
    Perform(lastAction);
    Expect(12000, 250);
}

int main(void) {
    AudioServerPlugInHostInterface host = { .PropertiesChanged = Changed, .RequestDeviceConfigurationChange = Request };
    driver = BlueBloom_Create(NULL, kAudioServerPlugInTypeUUID);
    CHECK((*driver)->Initialize(driver, &host) == noErr);
    Contract();
    HostDecisions();
    Owners();
    Superseded();
    PublishDuringReset();
    DeniedReplacement();
    printf("driver delay checks passed, %u requests\n", requests);
    return 0;
}
