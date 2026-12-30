// ForceFeedback on iOS: the macOS ForceFeedback C API (DirectInput-derived) is bridged
// to UIKit native haptics. The engine links @rpath/libShim_ForceFeedback.dylib and the
// generated stub layer returned 0/NULL for all ten FF* entry points; this hand-written
// override keeps those entry points but routes the effect lifecycle to a small haptics
// helper and logs every call through SHIMLog (off unless Documents/shim_debug.txt exists).
//
// Design notes (signatures marked [doc] follow the published ForceFeedback.h API; [recon]
// are defensive reconstructions — the exact prototypes are not shipped with the iOS SDK,
// so every function treats its arguments as opaque and never dereferences caller memory
// it cannot verify):
//   [doc] FFCreateDevice(io_service_t, FFDeviceObjectReference *) -> HRESULT
//   [doc] FFIsForceFeedback(io_service_t) -> HRESULT
//   [doc] FFReleaseDevice(FFDeviceObjectReference) -> HRESULT
//   [doc] FFDeviceReleaseEffect(FFDeviceObjectReference, FFEffectObjectReference) -> HRESULT
//   [doc] FFEffectStart(FFEffectObjectReference, UInt32, FFEffectStartFlag) -> HRESULT
//   [doc] FFCAPABILITIES is the out struct of FFDeviceGetForceFeedbackCapabilities
//   [recon] FFDeviceCreateEffect / FFEffectSetParameters / FFDeviceSendForceFeedbackCommand /
//           FFDeviceGetForceFeedbackProperty prototypes: arguments are read as raw values
//           and, for the two functions whose out-parameter position is uncertain, nothing
//           is written back (the previous stub behaviour — return 0, no write — is what
//           the app has always run against).
//
// Haptics path: UIFeedbackGenerator (UIKit, always linked) is the implemented player;
// CoreHaptics is probed at runtime (dlopen + class/method presence, plus the guarded
// +supportsHaptics class call when present) and logged, but pattern playback is not
// wired in this build — the build tool's framework list is out of scope for this card,
// and on iPad hardware (no Taptic Engine) CHHapticEngine would report no haptics support
// anyway. Devices with a Taptic Engine are the follow-up target for real pattern playback.
//
// Debug channel (AppKit.m shim_input routes here via dlsym):
//   rumble [low] [high] [ms]   fire one rumble (intensities 0..1, default 0.7/0.7/300ms)
//   rumble stop                stop a running pattern
// The same helper is used by IOKit.m's IOHIDDeviceSetReport bridge (SDL HIDAPI rumble).
#import "shimlog.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

// --- HRESULT-ish result and opaque handle types (see design notes) ---
typedef int32_t ShimFFResult;      // HRESULT (SInt32)
typedef uint32_t ShimFFService;    // io_service_t (mach_port_t)

#define SHIM_FF_MAX_DEVICES 8
#define SHIM_FF_MAX_EFFECTS 16

struct _ShimFFDeviceState { int used; uint32_t service; };
struct _ShimFFEffectState { int used; void *device; float intensity; float sharpness; double durationMs; int playing; };
typedef struct _ShimFFDeviceState *FFDeviceObjectReference;
typedef struct _ShimFFEffectState *FFEffectObjectReference;

static struct _ShimFFDeviceState gFFDevices[SHIM_FF_MAX_DEVICES];
static struct _ShimFFEffectState gFFEffects[SHIM_FF_MAX_EFFECTS];
static NSLock *gFFLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

// Bounded slot allocation: reuse slot 0 when full (never grows, never leaks).
static int ShimFFDeviceSlot(int *full) {
    for (int i = 0; i < SHIM_FF_MAX_DEVICES; i++)
        if (!gFFDevices[i].used) { *full = 0; return i; }
    *full = 1;
    return 0;
}
static int ShimFFEffectSlot(int *full) {
    for (int i = 0; i < SHIM_FF_MAX_EFFECTS; i++)
        if (!gFFEffects[i].used) { *full = 0; return i; }
    *full = 1;
    return 0;
}

// --- Native haptics helper (shared by the FF bridge, the IOHID SetReport bridge and the
// shim_input debug channel). Returns the path code that actually fired.
//   0 = nothing fired, 1 = UIImpactFeedbackGenerator, 2 = CoreHaptics (probe only in this
//   build; reserved for future pattern playback).
enum { kShimHapticsNone = 0, kShimHapticsImpact = 1, kShimHapticsCore = 2 };

static float ShimClamp01(float v) {
    if (v < 0.0f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

// One-time safe probe of CoreHaptics availability. Never calls an unverified API: the
// framework is dlopen'd, the class and its method lists are inspected, and +supportsHaptics
// is called only when the class actually responds to it (guarded class-method call).
static void ShimHapticsProbeCoreHaptics(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/CoreHaptics.framework/CoreHaptics", RTLD_LAZY);
        Class cls = NSClassFromString(@"CHHapticEngine");
        BOOL instSel = NO, classSel = NO;
        if (cls) {
            unsigned int n = 0;
            Method *ms = class_copyMethodList(cls, &n);
            for (unsigned int i = 0; i < n; i++)
                if (sel_isEqual(method_getName(ms[i]), @selector(supportsHaptics))) instSel = YES;
            free(ms);
            ms = class_copyMethodList(object_getClass(cls), &n);
            for (unsigned int i = 0; i < n; i++)
                if (sel_isEqual(method_getName(ms[i]), @selector(supportsHaptics))) classSel = YES;
            free(ms);
        }
        SHIMLog(@"SHIM haptics probe: CoreHaptics dlopen=%@ CHHapticEngine=%@ supportsHaptics(instance)=%@ supportsHaptics(class)=%@",
                h ? @"yes" : @"no", cls ? @"yes" : @"no", instSel ? @"present" : @"absent", classSel ? @"present" : @"absent");
        if (cls && [cls respondsToSelector:@selector(supportsHaptics)]) {
            BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
            BOOL v = fn(cls, @selector(supportsHaptics));
            SHIMLog(@"SHIM haptics probe: CHHapticEngine +supportsHaptics = %@", v ? @"YES" : @"NO");
        }
        SHIMLog(@"SHIM haptics probe: UIImpactFeedbackGenerator=%@ UISelectionFeedbackGenerator=%@ UINotificationFeedbackGenerator=%@",
                NSClassFromString(@"UIImpactFeedbackGenerator") ? @"present" : @"absent",
                NSClassFromString(@"UISelectionFeedbackGenerator") ? @"present" : @"absent",
                NSClassFromString(@"UINotificationFeedbackGenerator") ? @"present" : @"absent");
        SHIMLog(@"SHIM haptics probe: note — iPad hardware has no Taptic Engine; physical rumble is a device capability limit, not a bridge failure");
    });
}

__attribute__((visibility("default")))
int ShimHapticsFire(float low, float high, double durationMs) {
    low = ShimClamp01(low);
    high = ShimClamp01(high);
    if (!(durationMs > 0.0)) durationMs = 300.0;
    if (durationMs > 5000.0) durationMs = 5000.0;
    ShimHapticsProbeCoreHaptics();
    // UIFeedbackGenerator path: intensity maps to impact style (light/medium/heavy).
    // durationMs is logged; impact events are transient, so a long "continuous" request
    // degrades to a single pulse on this path (documented in docs/LINUX.md).
    float intensity = (low + high) * 0.5f;
    UIImpactFeedbackStyle style;
    const char *styleName;
    if (intensity >= 0.66f) { style = UIImpactFeedbackStyleHeavy; styleName = "heavy"; }
    else if (intensity >= 0.33f) { style = UIImpactFeedbackStyleMedium; styleName = "medium"; }
    else { style = UIImpactFeedbackStyleLight; styleName = "light"; }
    @autoreleasepool {
        UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
        [gen prepare];
        [gen impactOccurred];
    }
    SHIMLog(@"SHIM haptics fire: low=%.2f high=%.2f ms=%.0f path=%d(UIImpactFeedbackGenerator style=%s)",
            low, high, durationMs, kShimHapticsImpact, styleName);
    return kShimHapticsImpact;
}

__attribute__((visibility("default")))
void ShimHapticsStop(void) {
    // UIFeedbackGenerator events are transient — nothing keeps running. Kept as the single
    // stop point so the debug channel and the FF command bridge share one behaviour, and so
    // a future CoreHaptics engine stop slots in here.
    SHIMLog(@"SHIM haptics stop: no running pattern on the UIFeedbackGenerator path (transient events)");
}

// Debug-channel entry (AppKit.m shim_input "rumble ..." routes here via dlsym).
__attribute__((visibility("default")))
void ShimHapticsDebugOp(NSString *cmd, NSString *body) {
    if (![cmd isEqualToString:@"rumble"]) {
        SHIMLog(@"SHIM haptics debug: unknown command %@", cmd);
        return;
    }
    NSString *s = body ?: @"";
    if ([s isEqualToString:@"stop"]) { ShimHapticsStop(); return; }
    NSArray<NSString *> *tok = [s componentsSeparatedByString:@" "];
    float low = 0.7f, high = 0.7f;
    double ms = 300.0;
    if (tok.count >= 1 && tok[0].length) low = ShimClamp01([tok[0] floatValue]);
    if (tok.count >= 2 && tok[1].length) high = ShimClamp01([tok[1] floatValue]);
    if (tok.count >= 3 && tok[2].length) ms = [tok[2] doubleValue];
    int path = ShimHapticsFire(low, high, ms);
    SHIMLog(@"SHIM rumble debug: low=%.2f high=%.2f ms=%.0f path=%d", low, high, ms, path);
}

// --- ForceFeedback API surface (ten entry points; see design notes for provenance) ---

__attribute__((visibility("default")))
ShimFFResult FFCreateDevice(ShimFFService service, FFDeviceObjectReference *outDevice) {
    SHIMLog(@"SHIM FF FFCreateDevice service=%u", service);
    if (outDevice) {
        [gFFLock() lock];
        int full = 0;
        int slot = ShimFFDeviceSlot(&full);
        gFFDevices[slot].used = 1;
        gFFDevices[slot].service = service;
        *outDevice = &gFFDevices[slot];
        [gFFLock() unlock];
        SHIMLog(@"SHIM FF FFCreateDevice -> device slot %d%s", slot, full ? " (table full, reused)" : "");
    } else {
        SHIMLog(@"SHIM FF FFCreateDevice: out device pointer NULL, not handing out a handle");
    }
    return 0;
}

__attribute__((visibility("default")))
ShimFFResult FFIsForceFeedback(ShimFFService service) {
    // Returns 0 (not a force-feedback device) — identical to the previous stub, so the
    // app's own capability gate keeps behaving exactly as it did against the stub build.
    // The lifecycle functions below stay fully implemented for any caller that does
    // proceed (and for the debug channel); every probe is logged.
    SHIMLog(@"SHIM FF FFIsForceFeedback service=%u -> 0 (bridge keeps stub-visible behaviour; haptics via debug channel / IOHID SetReport)", service);
    return 0;
}

__attribute__((visibility("default")))
ShimFFResult FFReleaseDevice(FFDeviceObjectReference device) {
    SHIMLog(@"SHIM FF FFReleaseDevice device=%p", device);
    if (device) {
        [gFFLock() lock];
        for (int i = 0; i < SHIM_FF_MAX_DEVICES; i++) {
            if (&gFFDevices[i] == device) { gFFDevices[i].used = 0; break; }
        }
        [gFFLock() unlock];
    }
    return 0;
}

// [recon] Out-parameter position uncertain: nothing is written back (stub behaviour the
// app already runs against); the effect is admitted anonymously on the first
// SetParameters/Start that carries its handle.
__attribute__((visibility("default")))
ShimFFResult FFDeviceCreateEffect(FFDeviceObjectReference device, const void *effectDesc,
                                  const void *arg3, const void *arg4) {
    SHIMLog(@"SHIM FF FFDeviceCreateEffect device=%p desc=%p a3=%p a4=%p (no out written; stub-compatible)",
            device, effectDesc, arg3, arg4);
    return 0;
}

__attribute__((visibility("default")))
ShimFFResult FFDeviceGetForceFeedbackCapabilities(FFDeviceObjectReference device, void *capsOut) {
    // Failure result and no write: the FFCAPABILITIES layout/size is not verifiable here,
    // so writing into the caller's buffer is refused (a stub returning 0 with an untouched
    // buffer is what the app has always seen; an explicit failure steers capability-gated
    // callers away instead of letting them read an uninitialised struct).
    SHIMLog(@"SHIM FF FFDeviceGetForceFeedbackCapabilities device=%p caps=%p -> -1 (layout unverifiable, buffer not written)", device, capsOut);
    return -1;
}

__attribute__((visibility("default")))
ShimFFResult FFDeviceGetForceFeedbackProperty(FFDeviceObjectReference device, uint32_t prop, void *valueOut) {
    SHIMLog(@"SHIM FF FFDeviceGetForceFeedbackProperty device=%p prop=%u value=%p -> -1 (no write)", device, prop, valueOut);
    return -1;
}

__attribute__((visibility("default")))
ShimFFResult FFDeviceSendForceFeedbackCommand(FFDeviceObjectReference device, uint32_t command) {
    // Any command is treated as stop/reset (the card's semantics: stop/reset the device).
    SHIMLog(@"SHIM FF FFDeviceSendForceFeedbackCommand device=%p command=%u -> stop", device, command);
    [gFFLock() lock];
    for (int i = 0; i < SHIM_FF_MAX_EFFECTS; i++) {
        if (gFFEffects[i].used && (!device || gFFEffects[i].device == (void *)device))
            gFFEffects[i].playing = 0;
    }
    [gFFLock() unlock];
    ShimHapticsStop();
    return 0;
}

__attribute__((visibility("default")))
ShimFFResult FFEffectSetParameters(FFEffectObjectReference effect, const void *params) {
    // The FFEFFECT layout is not verifiable here, so params is logged, never dereferenced.
    // The effect is admitted into the bounded table on first sight (default intensity 0.7);
    // repeated triggers reuse or stop the old entry (no leaks).
    SHIMLog(@"SHIM FF FFEffectSetParameters effect=%p params=%p (params not dereferenced; staged with default intensity)", effect, params);
    if (effect) {
        [gFFLock() lock];
        int found = -1;
        for (int i = 0; i < SHIM_FF_MAX_EFFECTS; i++)
            if (gFFEffects[i].used && gFFEffects[i].device == (void *)effect) { found = i; break; }
        if (found < 0) {
            int full = 0;
            found = ShimFFEffectSlot(&full);
            gFFEffects[found].used = 1;
            gFFEffects[found].device = (void *)effect;
            gFFEffects[found].intensity = 0.7f;
            gFFEffects[found].sharpness = 0.7f;
            gFFEffects[found].durationMs = 300.0;
            gFFEffects[found].playing = 0;
            SHIMLog(@"SHIM FF FFEffectSetParameters: effect admitted slot %d%s", found, full ? " (table full, reused)" : "");
        }
        [gFFLock() unlock];
    }
    return 0;
}

__attribute__((visibility("default")))
ShimFFResult FFEffectStart(FFEffectObjectReference effect, uint32_t loopCount, uint32_t flags) {
    SHIMLog(@"SHIM FF FFEffectStart effect=%p loopCount=%u flags=%u", effect, loopCount, flags);
    float intensity = 0.7f, sharpness = 0.7f;
    [gFFLock() lock];
    int slot = -1;
    for (int i = 0; i < SHIM_FF_MAX_EFFECTS; i++)
        if (gFFEffects[i].used && gFFEffects[i].device == (void *)effect) { slot = i; break; }
    if (slot < 0) {
        int full = 0;
        slot = ShimFFEffectSlot(&full);
        gFFEffects[slot].used = 1;
        gFFEffects[slot].device = (void *)effect;
        SHIMLog(@"SHIM FF FFEffectStart: unknown effect admitted slot %d%s", slot, full ? " (table full, reused)" : "");
    }
    // Reuse rule: stop whatever was playing before starting the new pattern.
    for (int i = 0; i < SHIM_FF_MAX_EFFECTS; i++)
        if (gFFEffects[i].playing && i != slot) { gFFEffects[i].playing = 0; ShimHapticsStop(); }
    intensity = gFFEffects[slot].intensity;
    sharpness = gFFEffects[slot].sharpness;
    gFFEffects[slot].playing = 1;
    [gFFLock() unlock];
    // loopCount semantics [recon]: 0 or "infinite" degrade to one transient pulse — the
    // UIFeedbackGenerator path has no continuous playback; logged for the record.
    double ms = (loopCount == 0 || loopCount == 0xFFFFFFFFu) ? 300.0 : (double)(loopCount > 10 ? 10 : loopCount) * 300.0;
    int path = ShimHapticsFire(intensity, sharpness, ms);
    SHIMLog(@"SHIM FF FFEffectStart: fired via path %d (slot %d)", path, slot);
    return 0;
}

__attribute__((visibility("default")))
ShimFFResult FFDeviceReleaseEffect(FFDeviceObjectReference device, FFEffectObjectReference effect) {
    SHIMLog(@"SHIM FF FFDeviceReleaseEffect device=%p effect=%p", device, effect);
    [gFFLock() lock];
    for (int i = 0; i < SHIM_FF_MAX_EFFECTS; i++) {
        if (gFFEffects[i].used && &gFFEffects[i] == effect) { gFFEffects[i].used = 0; break; }
    }
    [gFFLock() unlock];
    return 0;
}
