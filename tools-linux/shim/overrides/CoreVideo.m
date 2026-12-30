// CoreVideo CVDisplayLink bridge: macOS apps pace rendering with CVDisplayLink, which does
// not exist on iOS - the native iOS mechanism is CADisplayLink. The engine links
// @rpath/libShim_CoreVideo.dylib and imports exactly three entry points
// (CVDisplayLinkCreateWithCGDisplay, CVDisplayLinkGetNominalOutputVideoRefreshPeriod,
// CVDisplayLinkRelease); this hand-written override keeps those and bridges the full
// CVDisplayLink C API surface onto CADisplayLink so any macOS app that creates display
// links, asks for their refresh period, and/or sets an output callback gets native
// display-cadence behaviour on both ProMotion and 60 Hz screens. Logging is CF-free (see
// the logging section below): every line is gated on the same Documents/shim_debug.txt
// file the other shims use and is silent when that file is absent.
//
// Design (signatures follow the published macOS CVDisplayLink.h; the iOS SDK ships no
// CVDisplayLink.h, so the type and callback typedef are declared here - pointer-compatible
// with the macOS struct __CVDisplayLink * handle the app was compiled against):
//   [doc] CVDisplayLinkCreateWithCGDisplay(CGDirectDisplayID, CVDisplayLinkRef *) -> CVReturn
//   [doc] CVDisplayLinkCreateWithActiveCGDisplays(CVDisplayLinkRef *) -> CVReturn
//   [doc] CVDisplayLinkCreateWithCGDisplays(const CGDirectDisplayID *, size_t, CVDisplayLinkRef *) -> CVReturn
//   [doc] CVDisplayLinkSetOutputCallback(CVDisplayLinkRef, CVDisplayLinkOutputCallback, void *) -> CVReturn
//   [doc] CVDisplayLinkStart / CVDisplayLinkStop(CVDisplayLinkRef) -> CVReturn
//   [doc] CVDisplayLinkIsRunning(CVDisplayLinkRef) -> Boolean
//   [doc] CVDisplayLinkGetNominalOutputVideoRefreshPeriod(CVDisplayLinkRef) -> CVTime
//   [doc] CVDisplayLinkGetActualOutputVideoRefreshPeriod(CVDisplayLinkRef) -> double
//   [doc] CVDisplayLinkGetCurrentTime(CVDisplayLinkRef, CVTimeStamp *) -> CVReturn
//   [doc] CVDisplayLinkRelease(CVDisplayLinkRef) -> void
//
// Lifecycle: a bounded handle table (SHIM_CV_MAX_HANDLES slots, NSLock-guarded, backed by
// an NSMutableArray - Foundation, already linked, so no new dylib dependency appears) holds
// the reference every live handle owns. Create registers the handle and
// hands out the raw pointer; Release unregisters it (idempotent: a second release finds no
// slot and only re-runs the destroy), stops the CADisplayLink on the main thread, and drops
// the table reference - so repeated create/release cycles neither leak run-loop timers nor
// leave wild pointers (the link retains its target, so the handle outlives any pending
// main-thread invalidate). The handle is an opaque pointer; every C entry point treats it as
// such and never dereferences caller memory it cannot verify. Use-after-release is undefined,
// same contract as macOS.
//
// Time base: ticks fill a CVTimeStamp (version 0) with videoTimeScale = the screen rate,
// videoRefreshPeriod = 1 (one timeScale unit per frame), videoTime counting frames from
// link start, hostTime = mach_absolute_time(), rateScalar = 1.0 - the layout macOS apps
// read. GetNominal returns CVTime{1, rate, 0} so apps that compute a frame budget as
// timeScale/timeValue get the screen rate (120 on ProMotion, 60 elsewhere); 60 Hz devices
// are unaffected. GetActual returns the same period as a double (seconds per frame).
//
// Threading: CADisplayLink must be added to / removed from / invalidated on the run loop
// thread, so every run-loop operation is marshalled to the main thread (directly when the
// caller is already there). State flags (running, live count) are atomic and update
// synchronously; IsRunning reports the requested state. Start/Stop are repeatable;
// Stop pauses the link (cheap resume), Release is the only path that invalidates it.
//
// Relationship to AppKit.m ShimRequestHighRefreshRate: that code adds one global
// CADisplayLink when a window scene connects so iPadOS raises the screen above 60 Hz;
// this bridge adds one CADisplayLink per CVDisplayLink handle on Start. Multiple display
// links coexist; each sets preferredFrameRateRange 60..maximumFramesPerSecond, which
// reinforces (never conflicts with) the scene-level request. On a 60 Hz screen neither
// raises anything and both stay at the vsync rate.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <stdarg.h>
#import <objc/message.h>  // objc_msgSend / sel_registerName (runtime.h comes with it)
#import <UIKit/UIKit.h>
#import <QuartzCore/CADisplayLink.h>
#import <CoreVideo/CoreVideo.h>
#import <mach/mach_time.h>
#import <stdatomic.h>
#import <string.h>
#import <pthread.h>

// --- macOS CVDisplayLink declarations the iOS SDK does not ship -----------------------
typedef struct __CVDisplayLink *CVDisplayLinkRef;

typedef CVReturn (*CVDisplayLinkOutputCallback)(
        CVDisplayLinkRef displayLink,
        const CVTimeStamp *inNow,
        const CVTimeStamp *inOutputTime,
        CVOptionFlags flagsIn,
        CVOptionFlags *flagsOut,
        void *displayLinkContext);

enum {
    kCVDisplayLinkFlagNone = 0,
    kCVDisplayLinkFlagNominalUpdates = 1 << 0,
    kCVDisplayLinkFlagForcedUpdates = 1 << 1
};

#define SHIM_CV_EXPORT __attribute__((visibility("default")))

// --- logging: CoreFoundation-free, gate-compatible ------------------------------------
// The known-good CoreVideo dylib carries no CoreFoundation load command, and the
// pre-sign gate rejects any dependency diff; SHIMLog (shimlog.h) would add one
// (CFAbsoluteTimeGetCurrent + CFConstantString classrefs). So this override logs
// through NSLog resolved at runtime (Foundation is loaded in every converted app;
// RTLD_DEFAULT finds it), formatting into a C-string buffer with vsnprintf. Every
// symbol touched here - dlsym, dispatch_once, vsnprintf, objc_msgSend,
// sel_registerName, objc_getClass, NSHomeDirectory - resolves through libraries
// the dylib already links, so no load command is added. The debug gate reads the
// same Documents/shim_debug.txt file as the rest of the shims (re-checked at most
// once a second); without that file nothing is logged.
typedef void (*ShimCVNSLogFn)(id format, ...);

static ShimCVNSLogFn ShimCVNSLog(void) {
    static ShimCVNSLogFn fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (ShimCVNSLogFn)dlsym(RTLD_DEFAULT, "NSLog"); });
    return fn;
}

static void ShimCVLogC(const char *fmt, ...) {
    ShimCVNSLogFn log = ShimCVNSLog();
    if (!log) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    Class cls = objc_getClass("NSString");
    if (!cls) return;
    id s = ((id (*)(id, SEL, const char *))objc_msgSend)(cls, sel_registerName("stringWithUTF8String:"), buf);
    if (s) log(s);
}

static BOOL ShimCVDebugLog(void) {
    static uint64_t lastNs;
    static BOOL on;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    uint64_t nowNs = (uint64_t)((double)mach_absolute_time() * (double)tb.numer / (double)tb.denom);
    if (lastNs != 0 && nowNs - lastNs < 1000000000ULL) return on;
    lastNs = nowNs;
    NSString *home = NSHomeDirectory();
    if (!home) return on;
    id sub = ((id (*)(id, SEL, const char *))objc_msgSend)(
        objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), "Documents/shim_debug.txt");
    NSString *path = sub ? ((id (*)(id, SEL, id))objc_msgSend)(home, sel_registerName("stringByAppendingPathComponent:"), sub) : nil;
    if (!path) return on;
    id fm = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("NSFileManager"), sel_registerName("defaultManager"));
    on = ((BOOL (*)(id, SEL, id))objc_msgSend)(fm, sel_registerName("fileExistsAtPath:"), path);
    return on;
}

#define SHIMCVLog(fmt, ...) do { if (ShimCVDebugLog()) ShimCVLogC(fmt, ##__VA_ARGS__); } while (0)

// Live-handle counter: logged on every create/release so leak checks can compare
// counts across repeated enter/exit cycles (debug log only).
static _Atomic int gShimCVLive;

// Bounded handle table: every live handle owns one slot reference. The table is a
// fixed C array guarded by a pthread mutex - Foundation containers (NSMutableArray)
// and the NSRunLoop* mode constants are CoreFoundation exports in this SDK, and the
// pre-sign gate rejects any dependency diff against the known-good dylib, so the
// table must stay link-symbol free. Retention uses objc_retain/objc_release, which
// libobjc exports but this SDK's public headers do not declare (declared below).
#define SHIM_CV_MAX_HANDLES 64
static void *gShimCVSlots[SHIM_CV_MAX_HANDLES];
static pthread_mutex_t gShimCVMutex = PTHREAD_MUTEX_INITIALIZER;

// libobjc exports these (libobjc.A.tbd); the public headers do not declare them.
extern id objc_retain(id obj);
extern void objc_release(id obj);

// Screen rate the bridge works with: the display maximum (ProMotion 120, else 60).
// Never cached at create time - queried per call so the value always matches the
// screen the app is actually on.
static int ShimCVScreenRate(void) {
    NSInteger rate = (NSInteger)UIScreen.mainScreen.maximumFramesPerSecond;
    if (rate <= 0) rate = 60;
    return (int)rate;
}

// Run every block on the main thread (directly when already there).
static void ShimCVOnMain(dispatch_block_t block) {
    if (pthread_main_np()) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

// The NSRunLoop class symbol is not exported by any SDK text stub, and referencing
// it as a classref pulls CoreFoundation into the link (verified by bisection); the
// known-good dylib has no CoreFoundation dependency and the gate rejects diffs, so
// the class is looked up by name at runtime instead. Same reason for the run-loop
// mode below.
static NSRunLoop *ShimCVMainRunLoop(void) {
    Class cls = objc_getClass("NSRunLoop");
    return cls ? ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("mainRunLoop")) : nil;
}

// Run-loop mode without linking the CoreFoundation-exported mode constants (the
// known-good dylib has no CoreFoundation dependency and the gate rejects diffs):
// resolve NSRunLoopCommonModes at runtime with dlsym (libSystem). The symbol's
// storage holds the CFStringRef; fall back to the documented string if dlsym ever
// misses. Resolved once, on first use.
static NSString *ShimCVCommonMode(void) {
    static NSString *mode;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sym = dlsym(RTLD_DEFAULT, "NSRunLoopCommonModes");
        if (sym) mode = (__bridge NSString *)(*(void **)sym);
        if (!mode) mode = [NSString stringWithUTF8String:"kCFRunLoopCommonModes"];
        SHIMCVLog("SHIM CoreVideo common mode dlsym=%d", sym ? 1 : 0);
    });
    return mode;
}

@interface ShimCVDisplayLink : NSObject {
@public  // the C entry points below reach these directly; single TU, private class
    uint32_t _displayID;
    CADisplayLink *_link;
    CVDisplayLinkOutputCallback _callback;
    void *_context;
    _Atomic BOOL _running;
    unsigned long long _frame;
    unsigned long long _ticks;
}
- (instancetype)initWithDisplayID:(uint32_t)displayID;
- (void)shimStart;
- (void)shimStop;
- (void)shimDestroy;
- (CVTimeStamp)shimStampForFrame:(unsigned long long)frame;
@end

@implementation ShimCVDisplayLink

- (instancetype)initWithDisplayID:(uint32_t)displayID {
    if ((self = [super init])) {
        _displayID = displayID;
        _running = false;
    }
    return self;
}

- (void)dealloc {
    // The handle only deallocates after Release dropped the engine reference and any
    // main-thread invalidate finished; log the drop so create/release pairs are visible.
    SHIMCVLog("SHIM CoreVideo dealloc display=%u live=%d", _displayID, atomic_load(&gShimCVLive) - 1);
}

- (CVTimeStamp)shimStampForFrame:(unsigned long long)frame {
    CVTimeStamp t;
    memset(&t, 0, sizeof(t));
    t.version = 0;
    t.videoTimeScale = ShimCVScreenRate();
    t.videoTime = (int64_t)frame;
    t.hostTime = mach_absolute_time();
    t.rateScalar = 1.0;
    t.videoRefreshPeriod = 1;
    t.flags = kCVTimeStampVideoTimeValid | kCVTimeStampHostTimeValid |
              kCVTimeStampVideoRefreshPeriodValid | kCVTimeStampRateScalarValid;
    return t;
}

- (void)shimTick:(CADisplayLink *)link {
    (void)link;
    _ticks++;
    if (_ticks <= 2 || _ticks % 300 == 0)
        SHIMCVLog("SHIM CoreVideo tick display=%u n=%llu frame=%llu rate=%d",
              _displayID, _ticks, _frame, ShimCVScreenRate());
    CVDisplayLinkOutputCallback callback;
    void *context;
    @synchronized (self) { callback = _callback; context = _context; }
    if (!callback) {
        // No callback installed: keep the link state alive (frames still count) so the
        // screen keeps its raised cadence; nothing to render-drive here.
        _frame++;
        return;
    }
    CVTimeStamp now = [self shimStampForFrame:_frame];
    CVTimeStamp output = [self shimStampForFrame:_frame + 1];
    CVOptionFlags flagsOut = 0;
    CVReturn r = callback((CVDisplayLinkRef)(__bridge void *)self, &now, &output,
                          kCVDisplayLinkFlagNominalUpdates, &flagsOut, context);
    _frame++;
    if (r != kCVReturnSuccess) {
        // macOS semantics: a callback that returns an error stops the display link.
        SHIMCVLog("SHIM CoreVideo callback returned %d, pausing display=%u", (int)r, _displayID);
        _running = false;
        ShimCVOnMain(^{ if (self->_link) self->_link.paused = true; });
    }
}

- (void)shimStart {
    _running = true;
    ShimCVOnMain(^{
        if (!self->_link) {
            CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(shimTick:)];
            int maxFPS = ShimCVScreenRate();
            int lo = maxFPS < 60 ? maxFPS : 60;  // minimum never above maximum
            link.preferredFrameRateRange = CAFrameRateRangeMake(lo, maxFPS, maxFPS);
            [link addToRunLoop:ShimCVMainRunLoop() forMode:ShimCVCommonMode()];
            self->_link = link;
            SHIMCVLog("SHIM CoreVideo link added display=%u range=60..%d", self->_displayID, maxFPS);
        }
        self->_link.paused = false;
        SHIMCVLog("SHIM CoreVideo start display=%u running=%d", self->_displayID, atomic_load(&self->_running));
    });
}

- (void)shimStop {
    _running = false;
    ShimCVOnMain(^{
        if (self->_link) self->_link.paused = true;
        SHIMCVLog("SHIM CoreVideo stop display=%u paused=%d", self->_displayID,
              self->_link ? self->_link.paused : false);
    });
}

- (void)shimDestroy {
    // Idempotent: repeated destroys (or destroy without start) never double-invalidate.
    _running = false;
    ShimCVOnMain(^{
        if (self->_link) {
            [self->_link invalidate];
            self->_link = nil;
            SHIMCVLog("SHIM CoreVideo invalidate display=%u", self->_displayID);
        }
    });
}

@end

// The handle is an NSObject; CVDisplayLinkRef is an opaque struct pointer to it.
static ShimCVDisplayLink *ShimCVHandle(CVDisplayLinkRef link) {
    return link ? (__bridge ShimCVDisplayLink *)(void *)link : nil;
}

// Register the table reference for a live handle; returns 0 on success, -1 when the
// bounded table is full (a leak loop cannot grow it without limit).
static int ShimCVTableAdd(ShimCVDisplayLink *obj) {
    pthread_mutex_lock(&gShimCVMutex);
    int slot = -1;
    for (int i = 0; i < SHIM_CV_MAX_HANDLES; i++) {
        if (!gShimCVSlots[i]) { slot = i; break; }
    }
    if (slot >= 0) {
        objc_retain((id)obj);
        gShimCVSlots[slot] = (__bridge void *)obj;
    }
    pthread_mutex_unlock(&gShimCVMutex);
    return slot >= 0 ? 0 : -1;
}

// Drop the table reference for one handle; returns whether it was registered (a second
// release of an already-released handle finds none and is a no-op beyond destroy).
static int ShimCVTableRemove(ShimCVDisplayLink *obj) {
    pthread_mutex_lock(&gShimCVMutex);
    int found = 0;
    for (int i = 0; i < SHIM_CV_MAX_HANDLES; i++) {
        if (gShimCVSlots[i] == (__bridge void *)obj) { gShimCVSlots[i] = nil; found = 1; break; }
    }
    pthread_mutex_unlock(&gShimCVMutex);
    return found;
}

SHIM_CV_EXPORT CVReturn CVDisplayLinkCreateWithCGDisplay(uint32_t displayID, CVDisplayLinkRef *outLink) {
    if (!outLink) return kCVReturnInvalidArgument;
    ShimCVDisplayLink *obj = [[ShimCVDisplayLink alloc] initWithDisplayID:displayID];
    // The table takes the caller's +1 reference (released through CVDisplayLinkRelease).
    if (ShimCVTableAdd(obj) < 0) {
        SHIMCVLog("SHIM CoreVideo create FAILED: handle table full (%d)", SHIM_CV_MAX_HANDLES);
        return kCVReturnAllocationFailed;
    }
    atomic_fetch_add(&gShimCVLive, 1);
    SHIMCVLog("SHIM CoreVideo create display=%u live=%d", displayID, atomic_load(&gShimCVLive));
    *outLink = (CVDisplayLinkRef)(__bridge void *)obj;
    return kCVReturnSuccess;
}

SHIM_CV_EXPORT CVReturn CVDisplayLinkCreateWithActiveCGDisplays(CVDisplayLinkRef *outLink) {
    // iOS has one main screen; CGDirectDisplayID has no iOS counterpart, so the
    // "active" display is the main screen (id 0).
    return CVDisplayLinkCreateWithCGDisplay(0, outLink);
}

SHIM_CV_EXPORT CVReturn CVDisplayLinkCreateWithCGDisplays(const uint32_t *displayIDs, size_t count, CVDisplayLinkRef *outLink) {
    uint32_t id = (displayIDs && count > 0) ? displayIDs[0] : 0;
    return CVDisplayLinkCreateWithCGDisplay(id, outLink);
}

SHIM_CV_EXPORT CVReturn CVDisplayLinkSetOutputCallback(CVDisplayLinkRef link, CVDisplayLinkOutputCallback callback, void *context) {
    ShimCVDisplayLink *obj = ShimCVHandle(link);
    if (!obj) return kCVReturnInvalidArgument;
    @synchronized (obj) { obj->_callback = callback; obj->_context = context; }
    SHIMCVLog("SHIM CoreVideo set callback display=%u cb=%p", obj->_displayID, (void *)callback);
    return kCVReturnSuccess;
}

SHIM_CV_EXPORT CVReturn CVDisplayLinkStart(CVDisplayLinkRef link) {
    ShimCVDisplayLink *obj = ShimCVHandle(link);
    if (!obj) return kCVReturnInvalidArgument;
    [obj shimStart];
    return kCVReturnSuccess;
}

SHIM_CV_EXPORT CVReturn CVDisplayLinkStop(CVDisplayLinkRef link) {
    ShimCVDisplayLink *obj = ShimCVHandle(link);
    if (!obj) return kCVReturnInvalidArgument;
    [obj shimStop];
    return kCVReturnSuccess;
}

SHIM_CV_EXPORT Boolean CVDisplayLinkIsRunning(CVDisplayLinkRef link) {
    ShimCVDisplayLink *obj = ShimCVHandle(link);
    return obj ? atomic_load(&obj->_running) : false;
}

SHIM_CV_EXPORT CVTime CVDisplayLinkGetNominalOutputVideoRefreshPeriod(CVDisplayLinkRef link) {
    // CVTime{timeValue=1, timeScale=rate, flags=0}: apps that compute a frame budget
    // as timeScale/timeValue get the screen rate; ProMotion screens report 120, 60 Hz
    // screens report 60 (no behaviour change there).
    (void)link;
    CVTime t = { 1, ShimCVScreenRate(), 0 };
    return t;
}

SHIM_CV_EXPORT double CVDisplayLinkGetActualOutputVideoRefreshPeriod(CVDisplayLinkRef link) {
    // Seconds per frame. While a bridged link runs, its configured preferred rate is
    // the best available answer; otherwise the screen maximum.
    (void)link;
    int rate = ShimCVScreenRate();
    return rate > 0 ? 1.0 / (double)rate : 1.0 / 60.0;
}

SHIM_CV_EXPORT CVReturn CVDisplayLinkGetCurrentTime(CVDisplayLinkRef link, CVTimeStamp *outTime) {
    ShimCVDisplayLink *obj = ShimCVHandle(link);
    if (!obj || !outTime) return kCVReturnInvalidArgument;
    *outTime = [obj shimStampForFrame:obj->_frame];
    return kCVReturnSuccess;
}

SHIM_CV_EXPORT void CVDisplayLinkRelease(CVDisplayLinkRef link) {
    ShimCVDisplayLink *obj = ShimCVHandle(link);
    if (!obj) return;
    int found = ShimCVTableRemove(obj);
    [obj shimDestroy];
    // Drop the table reference; the object deallocates once the link is invalidated
    // (the link retains its target) - no wild pointer, no timer leak. A handle that was
    // never registered (or released twice) simply finds no slot.
    if (found) {
        atomic_fetch_sub(&gShimCVLive, 1);
        SHIMCVLog("SHIM CoreVideo release display=%u live=%d", obj->_displayID, atomic_load(&gShimCVLive));
        objc_release((id)obj);
    }
}
