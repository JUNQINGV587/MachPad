// Metal on iOS: macOS's GPU enumeration with hot-plug observers. An iPad has one GPU and no
// eGPU/hot-plug, so report the system default device and a do-nothing observer.
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import "shimlog.h"

__attribute__((visibility("default")))
NSArray<id<MTLDevice>> *MTLCopyAllDevicesWithObserver(id *observer, void (^handler)(id<MTLDevice>, NSString *)) {
    if (observer) *observer = [NSObject new];
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    return d ? @[d] : @[];
}

__attribute__((visibility("default"))) void MTLRemoveDeviceObserver(id observer) {}

__attribute__((visibility("default"))) NSArray<id<MTLDevice>> *MTLCopyAllDevices(void) {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    return d ? @[d] : @[];
}

// MARK: capability probes (card 21a: logs must match what is actually returned).
// The macOS-family feature sets (>= 10000) do not exist on iOS; the engine asks for them during
// device-capability detection. The shim forces YES for that family so the app treats the GPU as
// macOS-class. Every probe logs the value the CALLER receives, and a forced answer is labelled
// "override:" explicitly instead of quoting the underlying query. The overrides themselves are
// unchanged: behaviour is identical to the pre-hook variant, only the log lines become truthful.
static BOOL (*shim_orig_supportsFeatureSet)(id, SEL, NSUInteger);
static BOOL (*shim_orig_supportsFamily)(id, SEL, NSInteger);
static BOOL (*shim_orig_supportsTextureSampleCount)(id, SEL, NSUInteger);

static BOOL shim_supportsFeatureSet(id self, SEL _cmd, NSUInteger fs) {
    BOOL r = shim_orig_supportsFeatureSet(self, _cmd, fs);
    if (fs >= 10000) {
        if (!r) SHIMLog(@"SHIM Metal supportsFeatureSet(%lu) -> 1 override: force YES (macOS family; iOS GPU lacks it natively)", (unsigned long)fs);
        else SHIMLog(@"SHIM Metal supportsFeatureSet(%lu) -> %d", (unsigned long)fs, (int)r);
        return YES;
    }
    SHIMLog(@"SHIM Metal supportsFeatureSet(%lu) -> %d", (unsigned long)fs, (int)r);
    return r;
}

static BOOL shim_supportsFamily(id self, SEL _cmd, NSInteger fam) {
    BOOL r = shim_orig_supportsFamily(self, _cmd, fam);
    SHIMLog(@"SHIM Metal supportsFamily(%ld) -> %d", (long)fam, (int)r);
    return r;
}

static BOOL shim_supportsTextureSampleCount(id self, SEL _cmd, NSUInteger n) {
    BOOL r = shim_orig_supportsTextureSampleCount(self, _cmd, n);
    SHIMLog(@"SHIM Metal supportsTextureSampleCount(%lu) -> %d", (unsigned long)n, (int)r);
    return r;
}

// One-line summary of the supported macOS-family feature sets, logged once at startup. The
// loop runs AFTER the hooks are installed, so it reports the same values callers see.
__attribute__((constructor))
static void shim_metal_probe(void) {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    SHIMLog(@"SHIM Metal default device %@ name=%@ unified=%d", d, [d name], (int)[d hasUnifiedMemory]);
    if (!d) return;
    Class cls = object_getClass(d);
    Method m = class_getInstanceMethod(cls, @selector(supportsFeatureSet:));
    if (m) shim_orig_supportsFeatureSet = (void *)method_setImplementation(m, (IMP)shim_supportsFeatureSet);
    Method m2 = class_getInstanceMethod(cls, @selector(supportsFamily:));
    if (m2) shim_orig_supportsFamily = (void *)method_setImplementation(m2, (IMP)shim_supportsFamily);
    Method m3 = class_getInstanceMethod(cls, @selector(supportsTextureSampleCount:));
    if (m3) shim_orig_supportsTextureSampleCount = (void *)method_setImplementation(m3, (IMP)shim_supportsTextureSampleCount);
    // Card m3d03: explicit Metal 3 family capability line. Runs after the hooks
    // are installed, so the value logged is exactly what callers receive through
    // shim_supportsFamily; the query result and the override behaviour are
    // unchanged.
    BOOL m3Family = [d supportsFamily:MTLGPUFamilyMetal3];
    SHIMLog(@"SHIM Metal3 supportsFamily(MTLGPUFamilyMetal3=%ld) -> %d", (long)MTLGPUFamilyMetal3, (int)m3Family);
    NSMutableString *s = [NSMutableString stringWithString:@"SHIM Metal featureSet yes:"];
    for (NSUInteger fs = 0; fs <= 10; fs++) if ([d supportsFeatureSet:(MTLFeatureSet)fs]) [s appendFormat:@" %lu", (unsigned long)fs];
    for (NSUInteger fs = 10000; fs <= 10003; fs++) if ([d supportsFeatureSet:(MTLFeatureSet)fs]) [s appendFormat:@" %lu", (unsigned long)fs];
    for (NSUInteger fs = 30000; fs <= 30002; fs++) if ([d supportsFeatureSet:(MTLFeatureSet)fs]) [s appendFormat:@" %lu", (unsigned long)fs];
    SHIMLog(@"%@", s);
}
