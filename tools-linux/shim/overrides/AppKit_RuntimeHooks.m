// Process-level fixes for Mac binaries on iOS, installed before main() runs.
// - Bundle path: Info.plist SHIMMacRoot = "Mac" means the Mac app tree lives in
//   <app>/Mac/Contents; -[NSBundle bundlePath]/executablePath/resourcePath on the main bundle
//   report <app>/Mac, <app>/Mac/Contents/MacOS/<exe> and <app>/Mac/Contents/Resources as on macOS.
//   Small packages omit Mac/Contents/Resources; once the first-launch migration has copied the
//   tree to ~/Documents/Resources, resource lookups fall back to that copy.
// - Mono: iOS forbids JIT, so the moment libmonobdwgc loads we switch it to
//   interpreter-only (MONO_AOT_MODE_INTERP_ONLY). Override with SHIM_MONO_AOT_MODE.
#import "shimlog.h"
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

enum { MONO_AOT_MODE_INTERP_ONLY = 8 };

static void ImageAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info info;
    if (!dladdr(mh, &info) || !strstr(info.dli_fname, "libmonobdwgc")) return;
    void *h = dlopen(info.dli_fname, RTLD_NOLOAD | RTLD_LAZY);
    void (*setMode)(int) = h ? dlsym(h, "mono_jit_set_aot_mode") : NULL;
    const char *env = getenv("SHIM_MONO_AOT_MODE");
    int mode = env ? atoi(env) : MONO_AOT_MODE_INTERP_ONLY;
    SHIMLog(@"SHIM mono loaded (%s), aot mode -> %d (%s)", info.dli_fname, mode, setMode ? "set" : "NOT FOUND");
    if (setMode) setMode(mode);
}

static NSString *gMacRoot;
static IMP gBundlePath, gExecutablePath, gResourcePath;

// Small IPA packages deliberately omit Mac/Contents/Resources; the first launch migrates the
// tree into the app container at ~/Documents/Resources. The libSystem shim's stat interception
// makes the Mac path look present even when it is not, so check the migrated copy FIRST, then
// the Mac tree's Resources; the Mac path stays the fallback return value.
static NSString *ShimResourcesDirectory(void) {
    if (!gMacRoot) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    NSString *migrated = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Resources"];
    if ([fm fileExistsAtPath:migrated isDirectory:&isDir] && isDir) return migrated;
    NSString *mac = [gMacRoot stringByAppendingPathComponent:@"Contents/Resources"];
    if ([fm fileExistsAtPath:mac isDirectory:&isDir] && isDir) return mac;
    return mac;
}

static NSString *ShimResourcePath(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? ShimResourcesDirectory()
                                                   : ((NSString *(*)(id, SEL))gResourcePath)(self, _cmd);
}

static NSString *ShimBundlePath(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? gMacRoot : ((NSString *(*)(id, SEL))gBundlePath)(self, _cmd);
}

static NSString *ShimExecutablePath(NSBundle *self, SEL _cmd) {
    NSString *real = ((NSString *(*)(id, SEL))gExecutablePath)(self, _cmd);
    if (self != NSBundle.mainBundle || !gMacRoot) return real;
    return [gMacRoot stringByAppendingFormat:@"/Contents/MacOS/%@", real.lastPathComponent];
}

// UE's loader asks the main bundle for the framework/plugin/support directories. Those
// NSBundle accessors are macOS-only (iOS lacks them), so install an implementation either
// way -- swizzle when the selector exists, add it when it does not -- reporting the Mac tree
// for the main bundle; any other bundle falls through to the original (nil when added).
static IMP gPrivateFrameworksPath, gBuiltInPlugInsPath, gSharedFrameworksPath, gSharedSupportPath;
static NSString *ShimMacTreePath(NSBundle *self, SEL _cmd, IMP orig, NSString *dir) {
    if (self != NSBundle.mainBundle || !gMacRoot) return orig ? ((NSString *(*)(id, SEL))orig)(self, _cmd) : nil;
    return [gMacRoot stringByAppendingPathComponent:dir];
}
static NSString *ShimPrivateFrameworksPath(NSBundle *self, SEL _cmd) {
    return ShimMacTreePath(self, _cmd, gPrivateFrameworksPath, @"Contents/Frameworks");
}
static NSString *ShimBuiltInPlugInsPath(NSBundle *self, SEL _cmd) {
    return ShimMacTreePath(self, _cmd, gBuiltInPlugInsPath, @"Contents/PlugIns");
}
static NSString *ShimSharedFrameworksPath(NSBundle *self, SEL _cmd) {
    return ShimMacTreePath(self, _cmd, gSharedFrameworksPath, @"Contents/SharedFrameworks");
}
static NSString *ShimSharedSupportPath(NSBundle *self, SEL _cmd) {
    return ShimMacTreePath(self, _cmd, gSharedSupportPath, @"Contents/SharedSupport");
}
static IMP ShimInstallBundlePathMethod(SEL sel, IMP imp) {
    Method m = class_getInstanceMethod(NSBundle.class, sel);
    if (m) return method_setImplementation(m, imp);
    class_addMethod(NSBundle.class, sel, imp, "@@:");
    return NULL;
}

// URL variants report the same Mac paths (No Man's Sky: resourceURL.path + "/GAMEDATA").
static IMP gBundleURL, gExecutableURL, gResourceURL;
static NSURL *ShimBundleURL(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? [NSURL fileURLWithPath:ShimBundlePath(self, @selector(bundlePath)) isDirectory:YES]
                                                   : ((NSURL *(*)(id, SEL))gBundleURL)(self, _cmd);
}
static NSURL *ShimResourceURL(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? [NSURL fileURLWithPath:ShimResourcePath(self, @selector(resourcePath)) isDirectory:YES]
                                                   : ((NSURL *(*)(id, SEL))gResourceURL)(self, _cmd);
}
static NSURL *ShimExecutableURL(NSBundle *self, SEL _cmd) {
    return self == NSBundle.mainBundle && gMacRoot ? [NSURL fileURLWithPath:ShimExecutablePath(self, @selector(executablePath))]
                                                   : ((NSURL *(*)(id, SEL))gExecutableURL)(self, _cmd);
}

// Main-bundle resource lookups fall back to the Mac tree's Contents/Resources, then to the
// migrated copy in ~/Documents/Resources (small IPA packages).
static IMP gPathForResource, gURLForResource;
static NSString *ShimMacResource(NSString *name, NSString *ext) {
    NSString *file = ext.length ? [name stringByAppendingPathExtension:ext] : name;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *p = [gMacRoot stringByAppendingFormat:@"/Contents/Resources/%@", file];
    if ([fm fileExistsAtPath:p]) return p;
    p = [[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Resources"] stringByAppendingPathComponent:file];
    return [fm fileExistsAtPath:p] ? p : nil;
}
static NSString *ShimPathForResource(NSBundle *self, SEL _cmd, NSString *name, NSString *ext) {
    NSString *r = ((NSString *(*)(id, SEL, id, id))gPathForResource)(self, _cmd, name, ext);
    if (r || self != NSBundle.mainBundle || !name) return r;
    return ShimMacResource(name, ext);
}
static NSURL *ShimURLForResource(NSBundle *self, SEL _cmd, NSString *name, NSString *ext) {
    NSURL *r = ((NSURL *(*)(id, SEL, id, id))gURLForResource)(self, _cmd, name, ext);
    if (r || self != NSBundle.mainBundle || !name) return r;
    NSString *p = ShimMacResource(name, ext);
    return p ? [NSURL fileURLWithPath:p] : nil;
}

// MARK: NSProcessInfo arguments: the engine locates the executable/project from argv[0], and the
// real iOS argv[0] has no Contents/MacOS layout. Report the same Mac fake path as
// -[NSBundle executablePath] (<gMacRoot>/Contents/MacOS/<exe name>) for index 0 and keep the rest
// of the array untouched. Returns a NEW array; the original arguments object is never mutated.
static IMP gProcessInfoArguments;
static NSArray<NSString *> *ShimArguments(id self, SEL _cmd) {
    NSArray<NSString *> *args = ((NSArray *(*)(id, SEL))gProcessInfoArguments)(self, _cmd);
    if (!gMacRoot || args.count < 1) return args;
    NSString *exeName = args[0].length ? args[0].lastPathComponent : NSProcessInfo.processInfo.processName;
    NSMutableArray<NSString *> *out = [args mutableCopy];
    out[0] = [gMacRoot stringByAppendingFormat:@"/Contents/MacOS/%@", exeName];
    return out;
}

__attribute__((constructor)) static void ShimRuntimeInit(void) {
    _dyld_register_func_for_add_image(ImageAdded);
    NSBundle *main = NSBundle.mainBundle;
    NSString *root = main.infoDictionary[@"SHIMMacRoot"];
    if (root) {
        Method bp = class_getInstanceMethod(NSBundle.class, @selector(bundlePath));
        Method ep = class_getInstanceMethod(NSBundle.class, @selector(executablePath));
        gMacRoot = [main.bundlePath stringByAppendingPathComponent:root];
        gBundlePath = method_setImplementation(bp, (IMP)ShimBundlePath);
        gExecutablePath = method_setImplementation(ep, (IMP)ShimExecutablePath);
        gResourcePath = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(resourcePath)), (IMP)ShimResourcePath);
        gBundleURL = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(bundleURL)), (IMP)ShimBundleURL);
        gResourceURL = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(resourceURL)), (IMP)ShimResourceURL);
        gExecutableURL = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(executableURL)), (IMP)ShimExecutableURL);
        gPathForResource = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(pathForResource:ofType:)), (IMP)ShimPathForResource);
        gURLForResource = method_setImplementation(class_getInstanceMethod(NSBundle.class, @selector(URLForResource:withExtension:)), (IMP)ShimURLForResource);
        gPrivateFrameworksPath = ShimInstallBundlePathMethod(@selector(privateFrameworksPath), (IMP)ShimPrivateFrameworksPath);
        gBuiltInPlugInsPath = ShimInstallBundlePathMethod(@selector(builtInPlugInsPath), (IMP)ShimBuiltInPlugInsPath);
        gSharedFrameworksPath = ShimInstallBundlePathMethod(@selector(sharedFrameworksPath), (IMP)ShimSharedFrameworksPath);
        gSharedSupportPath = ShimInstallBundlePathMethod(@selector(sharedSupportPath), (IMP)ShimSharedSupportPath);
        // argv[0] must report the Mac-layout executable path like -[NSBundle executablePath] does.
        gProcessInfoArguments = method_setImplementation(class_getInstanceMethod(NSProcessInfo.class, @selector(arguments)), (IMP)ShimArguments);
        SHIMLog(@"SHIM bundle path -> %@", gMacRoot);
        // Diagnostic: games often dlopen their own libraries and hide the loader error.
        NSString *fw = [gMacRoot stringByAppendingPathComponent:@"Contents/Frameworks"];
        for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:fw error:nil]) {
            if (![f.pathExtension isEqualToString:@"dylib"]) continue;
            void *h = dlopen([fw stringByAppendingPathComponent:f].fileSystemRepresentation, RTLD_LAZY);
            SHIMLog(@"SHIM preload %@: %s", f, h ? "ok" : dlerror());
        }
    }
}

// MARK: Network block (Info.plist SHIMBlockNetwork) — test builds must not phone home
// (crash reporters like Sentry, telemetry). Fails every URL-loading request.

@interface ShimBlockProtocol : NSURLProtocol
@end
@implementation ShimBlockProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)r { SHIMLog(@"SHIM blocked %@", r.URL.host); return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r { return r; }
- (void)startLoading {
    [self.client URLProtocol:self didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]];
}
- (void)stopLoading {}
@end

static IMP gProtocolClasses;
static NSArray *ShimProtocolClasses(NSURLSessionConfiguration *self, SEL _cmd) {
    NSArray *real = ((NSArray *(*)(id, SEL))gProtocolClasses)(self, _cmd);
    return [@[ShimBlockProtocol.class] arrayByAddingObjectsFromArray:real ?: @[]];
}

__attribute__((constructor)) static void ShimNetworkInit(void) {
    if (![NSBundle.mainBundle.infoDictionary[@"SHIMBlockNetwork"] boolValue]) return;
    [NSURLProtocol registerClass:ShimBlockProtocol.class];
    Method m = class_getInstanceMethod(NSURLSessionConfiguration.class, @selector(protocolClasses));
    gProtocolClasses = method_setImplementation(m, (IMP)ShimProtocolClasses);
    SHIMLog(@"SHIM network blocked");
}

// MARK: Mac-only methods on real iOS objects (e.g. -[MTLDevice setShouldMaximizeConcurrentCompilation:])
// Unknown messages to these classes are forwarded to a sink that logs them once and returns 0.
// respondsToSelector: is unaffected, so a game's own availability checks stay truthful.

@interface ShimSink : NSProxy
@end
@implementation ShimSink
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSUInteger args = [[NSStringFromSelector(sel) componentsSeparatedByString:@":"] count] - 1;
    return [NSMethodSignature signatureWithObjCTypes:[@"Q@:" stringByPaddingToLength:3 + args withString:@"Q" startingAtIndex:0].UTF8String];
}
- (void)forwardInvocation:(NSInvocation *)inv {
    static NSMutableSet *seen;
    @synchronized (ShimSink.class) {
        if (!seen) seen = [NSMutableSet new];
        NSString *name = NSStringFromSelector(inv.selector);
        if (![seen containsObject:name]) { [seen addObject:name]; SHIMLog(@"SHIM absorbed Mac-only -%@", name); }
    }
    uint64_t zero = 0;
    [inv setReturnValue:&zero];
}
@end

static id ShimForwardToSink(id self, SEL _cmd, SEL sel) {
    static ShimSink *sink;
    if (!sink) sink = [ShimSink alloc];
    return sink;
}

static void ShimAbsorbMissing(Class c) {
    if (c) class_addMethod(c, @selector(forwardingTargetForSelector:), (IMP)ShimForwardToSink, "@@::");
}

// MARK: Metal default library lives in the Mac tree (Mac/Contents/Resources/default.metallib),
// falling back to the migrated ~/Documents/Resources copy for small packages.

static __attribute__((ns_returns_retained)) id<MTLLibrary> ShimMacDefaultLibrary(id<MTLDevice> device) {
    NSString *path = [ShimResourcesDirectory() stringByAppendingPathComponent:@"default.metallib"];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        // Not in the resource directory: keep the old behavior and try the Mac tree path anyway.
        path = [gMacRoot stringByAppendingPathComponent:@"Contents/Resources/default.metallib"];
    }
    NSError *err = nil;
    id<MTLLibrary> lib = [device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&err];
    SHIMLog(@"SHIM Metal default library %@ -> %@ %@", path.lastPathComponent, lib ? @"loaded" : @"FAILED", err ?: @"");
    return lib;
}
static __attribute__((ns_returns_retained)) id ShimNewDefaultLibrary(id self, SEL _cmd) { return ShimMacDefaultLibrary(self); }
static __attribute__((ns_returns_retained)) id ShimNewDefaultLibraryWithBundle(id self, SEL _cmd, NSBundle *bundle, NSError **error) { return ShimMacDefaultLibrary(self); }

static IMP gNewFunction;
static __attribute__((ns_returns_retained)) id ShimNewFunctionWithName(id self, SEL _cmd, NSString *name) {
    id f = ((id (*)(id, SEL, id))gNewFunction)(self, _cmd, name);
    if (!f) SHIMLog(@"SHIM Metal function not found: %@ in %@", name, [self label] ?: self);
    return f;
}

// Log Metal shader-library and function creation failures (Mac-built shaders on iOS).
static IMP gLibData, gLibURL, gFnConst, gFnDesc;
static __attribute__((ns_returns_retained)) id ShimLibData(id self, SEL _cmd, dispatch_data_t data, NSError **error) {
    NSError *e = nil;
    id lib = ((id (*)(id, SEL, id, NSError **))gLibData)(self, _cmd, data, &e);
    // Older Mac metallibs (format v4, e.g. No Man's Sky) are refused on iOS while newer ones load.
    // Header byte 5 bit 0x80 marks macOS; retry once with it cleared.
    NSData *bytes = (NSData *)data;
    if (!lib && bytes.length > 8 && !memcmp(bytes.bytes, "MTLB", 4) && (((uint8_t *)bytes.bytes)[5] & 0x80)) {
        NSMutableData *ios = [bytes mutableCopy];
        ((uint8_t *)ios.mutableBytes)[5] &= 0x7f;
        dispatch_data_t d = dispatch_data_create(ios.bytes, ios.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *e2 = nil;
        lib = ((id (*)(id, SEL, id, NSError **))gLibData)(self, _cmd, d, &e2);
        static int retried;
        if (!retried++) SHIMLog(@"SHIM Metal Mac metallib retried as iOS -> %@ %@", lib ? @"ok" : @"FAILED", e2 ?: @"");
        if (lib) e = nil;
    }
    static int ok;
    static int failed;
    if (!lib) {
        SHIMLog(@"SHIM Metal newLibraryWithData (%zu bytes) FAILED: %@", dispatch_data_get_size(data), e);
        if (failed++ < 3) {  // keep a few for inspection: Documents/shimdump/lib<N>.bin
            NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shimdump"];
            [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            [(NSData *)data writeToFile:[dir stringByAppendingFormat:@"/lib%d.bin", failed] atomically:NO];
        }
    }
    else if (!ok++) SHIMLog(@"SHIM Metal newLibraryWithData ok (first), functions: %@", [[lib functionNames] subarrayWithRange:NSMakeRange(0, MIN(3, [lib functionNames].count))]);
    if (error) *error = e;
    return lib;
}
static __attribute__((ns_returns_retained)) id ShimLibURL(id self, SEL _cmd, NSURL *url, NSError **error) {
    NSError *e = nil;
    id lib = ((id (*)(id, SEL, id, NSError **))gLibURL)(self, _cmd, url, &e);
    SHIMLog(@"SHIM Metal newLibraryWithURL %@ -> %@ %@", url.lastPathComponent, lib ? @"ok" : @"FAILED", e ?: @"");
    if (error) *error = e;
    return lib;
}
static __attribute__((ns_returns_retained)) id ShimFnConst(id self, SEL _cmd, NSString *name, id values, NSError **error) {
    NSError *e = nil;
    id f = ((id (*)(id, SEL, id, id, NSError **))gFnConst)(self, _cmd, name, values, &e);
    if (!f) SHIMLog(@"SHIM Metal newFunctionWithName:%@ constantValues FAILED: %@", name, e);
    if (error) *error = e;
    return f;
}
static __attribute__((ns_returns_retained)) id ShimFnDesc(id self, SEL _cmd, id desc, NSError **error) {
    NSError *e = nil;
    id f = ((id (*)(id, SEL, id, NSError **))gFnDesc)(self, _cmd, desc, &e);
    if (!f) SHIMLog(@"SHIM Metal newFunctionWithDescriptor:%@ FAILED: %@", [desc name], e);
    if (error) *error = e;
    return f;
}

// Mac games pick shader sets by Mac GPU family; on iPadOS an Apple-silicon GPU reports only
// Apple/Common/Metal families. Same hardware, so also claim MTLGPUFamilyMac2.
static IMP gSupportsFamily;
static BOOL ShimSupportsFamily(id self, SEL _cmd, MTLGPUFamily family) {
    if (family == MTLGPUFamilyMac2) return YES;
    return ((BOOL (*)(id, SEL, MTLGPUFamily))gSupportsFamily)(self, _cmd, family);
}

// Card m3d03: language-version trace helper (defined with the Metal 3 matrix
// below); forward-declared so the newLibraryWithSource:options:error: hook can
// report the MTLLanguageVersion the caller requested.
static void ShimMetal3LogLanguageVersion(id opts);

static IMP gLibFile, gLibSource, gC4Lib;
static __attribute__((ns_returns_retained)) id ShimLibFile(id self, SEL _cmd, NSString *path, NSError **error) {
    NSError *e = nil;
    id lib = ((id (*)(id, SEL, id, NSError **))gLibFile)(self, _cmd, path, &e);
    SHIMLog(@"SHIM Metal newLibraryWithFile %@ -> %@ %@", path, lib ? @"ok" : @"FAILED", e ?: @"");
    if (error) *error = e;
    return lib;
}
static __attribute__((ns_returns_retained)) id ShimLibSource(id self, SEL _cmd, NSString *src, id opts, NSError **error) {
    ShimMetal3LogLanguageVersion(opts);
    NSError *e = nil;
    id lib = ((id (*)(id, SEL, id, id, NSError **))gLibSource)(self, _cmd, src, opts, &e);
    SHIMLog(@"SHIM Metal newLibraryWithSource (%lu chars) -> %@ %@", (unsigned long)src.length, lib ? @"ok" : @"FAILED", e ?: @"");
    if (error) *error = e;
    return lib;
}
static __attribute__((ns_returns_retained)) id ShimC4Lib(id self, SEL _cmd, id desc, NSError **error) {
    NSError *e = nil;
    id lib = ((id (*)(id, SEL, id, NSError **))gC4Lib)(self, _cmd, desc, &e);
    SHIMLog(@"SHIM Metal MTL4Compiler newLibraryWithDescriptor %@ -> %@ %@", [desc name], lib ? @"ok" : @"FAILED", e ?: @"");
    if (error) *error = e;
    return lib;
}

// MTLStorageModeManaged (macOS-only, value 1) is invalid on iOS; on Apple silicon it behaves
// like Shared, so convert it wherever resources are described.
static const NSUInteger kManagedOption = 1 << MTLResourceStorageModeShift;  // MTLResourceStorageModeManaged
static NSUInteger ShimFixOptions(NSUInteger options, const char *where) {
    if ((options & MTLResourceStorageModeMask) != kManagedOption) return options;
    static int n;
    if (!n++) SHIMLog(@"SHIM Metal managed storage -> shared (first at %s)", where);
    return (options & ~MTLResourceStorageModeMask) | MTLResourceStorageModeShared;
}
static IMP gBufLen, gBufBytes, gBufNoCopy, gTexSetMode, gTexSetOpts, gHeapSetMode, gHeapSetOpts;
static __attribute__((ns_returns_retained)) id ShimBufLen(id self, SEL _cmd, NSUInteger len, NSUInteger opts) {
    return ((id (*)(id, SEL, NSUInteger, NSUInteger))gBufLen)(self, _cmd, len, ShimFixOptions(opts, "newBufferWithLength"));
}
static __attribute__((ns_returns_retained)) id ShimBufBytes(id self, SEL _cmd, const void *p, NSUInteger len, NSUInteger opts) {
    return ((id (*)(id, SEL, const void *, NSUInteger, NSUInteger))gBufBytes)(self, _cmd, p, len, ShimFixOptions(opts, "newBufferWithBytes"));
}
static __attribute__((ns_returns_retained)) id ShimBufNoCopy(id self, SEL _cmd, void *p, NSUInteger len, NSUInteger opts, id dealloc) {
    return ((id (*)(id, SEL, void *, NSUInteger, NSUInteger, id))gBufNoCopy)(self, _cmd, p, len, ShimFixOptions(opts, "newBufferWithBytesNoCopy"), dealloc);
}
// -[MTLBuffer didModifyRange:] is macOS-only (the iOS SDK headers do not declare it): Mac engine
// code paths call it to flush managed-buffer writes, but on iOS Apple's IOGPUMetalBuffer aborts
// with "didModifyRange: is not supported on this platform." Managed storage has already been
// rewritten to Shared (immediately GPU-visible), so swallowing the call is safe. The selector is
// not in the iOS headers, so it is resolved with NSSelectorFromString and the IMP cast below.
static void ShimDidModifyRange(id self, SEL _cmd, NSRange range) {
    // no-op: shared buffers need no explicit flush.
}
static IMP gDidModifyRange;  // original IMP, kept for reference; the no-op never calls it
static void ShimTexSetMode(id self, SEL _cmd, NSUInteger mode) {
    if (mode == 1) { ShimFixOptions(kManagedOption, "texture storageMode"); mode = MTLStorageModeShared; }
    ((void (*)(id, SEL, NSUInteger))gTexSetMode)(self, _cmd, mode);
}
static void ShimTexSetOpts(id self, SEL _cmd, NSUInteger opts) {
    ((void (*)(id, SEL, NSUInteger))gTexSetOpts)(self, _cmd, ShimFixOptions(opts, "texture resourceOptions"));
}
static void ShimHeapSetMode(id self, SEL _cmd, NSUInteger mode) {
    if (mode == 1) { ShimFixOptions(kManagedOption, "heap storageMode"); mode = MTLStorageModeShared; }
    ((void (*)(id, SEL, NSUInteger))gHeapSetMode)(self, _cmd, mode);
}
static void ShimHeapSetOpts(id self, SEL _cmd, NSUInteger opts) {
    ((void (*)(id, SEL, NSUInteger))gHeapSetOpts)(self, _cmd, ShimFixOptions(opts, "heap resourceOptions"));
}
static IMP Swap(Class c, SEL s, IMP imp) {
    Method m = class_getInstanceMethod(c, s);
    return m ? method_setImplementation(m, imp) : NULL;
}

// MARK: Metal 4 detection matrix (card m4d01): observation-only hooks over the Metal 4
// surface (MTLDevice factory selectors + the concrete MTL4Compiler instance class). Every
// hook calls the original IMP and returns its result untouched; only the first
// SHIM_METAL4_LOG_CAP calls per selector log one line (SHIM Metal4 <selector> call #n ->
// ok|nil). Selectors are resolved from strings at runtime (no SDK constant dependency),
// so a runtime that lacks the method is skipped safely, never added, never crashes.
// The shim's own init probes set gMetal4SelfCall so they are never counted as application
// calls, and the hooks are installed after those probes have run on the real IMPs.
#define SHIM_METAL4_LOG_CAP 3

// YES only while the shim itself calls a hooked selector (its init probes). Constructors
// run single-threaded before main(), so app threads only ever observe NO.
static BOOL gMetal4SelfCall = NO;

typedef struct {
    const char *name;     // selector name: lookup key + log text
    IMP orig;             // original implementation, called unchanged
    atomic_int calls;     // per-symbol call count (atomic: app threads race here)
} ShimMetal4Sym;

static const char *const kShimMetal4DeviceSels[] = {
    "newMTL4CommandQueue",
    "newMTL4CommandQueueWithDescriptor:error:",
    "newCommandBuffer",
    "newCommandAllocator",
    "newCommandAllocatorWithDescriptor:error:",
    "newArgumentTableWithDescriptor:error:",
    "newCounterHeapWithDescriptor:error:",
    "newTextureViewPoolWithDescriptor:error:",
    "newPipelineDataSetSerializerWithDescriptor:",
    "newTensorWithDescriptor:error:",
    "newTensorWithDescriptor:attachments:error:",
    "newCompilerWithDescriptor:error:",
};
static const char *const kShimMetal4CompilerSels[] = {
    "newMachineLearningPipelineStateWithDescriptor:error:",
    "newMachineLearningPipelineStateWithDescriptor:completionHandler:",
};
#define SHIM_METAL4_SEL_COUNT(a) (sizeof(a) / sizeof(*(a)))
static ShimMetal4Sym gShimMetal4Syms[SHIM_METAL4_SEL_COUNT(kShimMetal4DeviceSels) + SHIM_METAL4_SEL_COUNT(kShimMetal4CompilerSels)];
static unsigned gShimMetal4SymCount;

static ShimMetal4Sym *ShimMetal4SymForSEL(SEL _cmd) {
    const char *name = sel_getName(_cmd);
    for (unsigned i = 0; i < gShimMetal4SymCount; i++)
        if (gShimMetal4Syms[i].name && !strcmp(gShimMetal4Syms[i].name, name)) return &gShimMetal4Syms[i];
    return NULL;
}

// Count one call of a hooked selector; log the first SHIM_METAL4_LOG_CAP calls only.
// Calls made by the shim itself are not application calls and are not counted.
static void ShimMetal4Observe(SEL _cmd, id result) {
    if (gMetal4SelfCall) return;
    ShimMetal4Sym *e = ShimMetal4SymForSEL(_cmd);
    if (!e) return;
    int n = atomic_fetch_add(&e->calls, 1) + 1;
    if (n <= SHIM_METAL4_LOG_CAP)
        SHIMLog(@"SHIM Metal4 %s call #%d -> %@", sel_getName(_cmd), n, result ? @"ok" : @"nil");
}

// One hook per argument count; all four forward every argument and the result verbatim.
static __attribute__((ns_returns_retained)) id ShimMetal4Probe0(id self, SEL _cmd) {
    ShimMetal4Sym *e = ShimMetal4SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL))e->orig)(self, _cmd) : nil;
    ShimMetal4Observe(_cmd, r);
    return r;
}
static __attribute__((ns_returns_retained)) id ShimMetal4Probe1(id self, SEL _cmd, id a) {
    ShimMetal4Sym *e = ShimMetal4SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL, id))e->orig)(self, _cmd, a) : nil;
    ShimMetal4Observe(_cmd, r);
    return r;
}
static __attribute__((ns_returns_retained)) id ShimMetal4Probe2(id self, SEL _cmd, id a, id b) {
    ShimMetal4Sym *e = ShimMetal4SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL, id, id))e->orig)(self, _cmd, a, b) : nil;
    ShimMetal4Observe(_cmd, r);
    return r;
}
static __attribute__((ns_returns_retained)) id ShimMetal4Probe3(id self, SEL _cmd, id a, id b, id c) {
    ShimMetal4Sym *e = ShimMetal4SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL, id, id, id))e->orig)(self, _cmd, a, b, c) : nil;
    ShimMetal4Observe(_cmd, r);
    return r;
}

static IMP ShimMetal4HookForSel(const char *name) {
    unsigned colons = 0;
    for (const char *p = name; *p; p++) if (*p == ':') colons++;
    if (colons == 0) return (IMP)ShimMetal4Probe0;
    if (colons == 1) return (IMP)ShimMetal4Probe1;
    if (colons == 2) return (IMP)ShimMetal4Probe2;
    return (IMP)ShimMetal4Probe3;
}

// Install one hook per selector that exists on cls; record the original IMP so the hook
// can call it. A selector the runtime lacks is skipped, never added via class_addMethod.
static void ShimMetal4Install(Class cls, const char *const *sels, unsigned count) {
    for (unsigned i = 0; i < count; i++) {
        SEL sel = NSSelectorFromString([NSString stringWithUTF8String:sels[i]]);
        Method m = (cls && sel) ? class_getInstanceMethod(cls, sel) : NULL;
        if (!m) continue;
        ShimMetal4Sym *e = &gShimMetal4Syms[gShimMetal4SymCount];
        e->name = sels[i];
        e->orig = method_setImplementation(m, ShimMetal4HookForSel(sels[i]));
        atomic_init(&e->calls, 0);
        gShimMetal4SymCount++;
    }
}

// MARK: Metal 3 detection matrix (card m3d03): observation-only hooks over the
// Metal 3 device/IO surface (MTLDevice factory selectors). Every hook calls the
// original IMP and passes the return value and the error out-parameters through
// untouched; only the first SHIM_METAL3_LOG_CAP calls per selector log one line
// (SHIM Metal3 <selector> call #n -> ok|nil; the void async factory logs call #n
// only). Selectors are resolved from strings at runtime (no SDK constant
// dependency), so a runtime that lacks the method is skipped safely, never
// added, never crashes. The generic selectors all take object arguments and
// return objects; the four dedicated signatures (NSUInteger / NSError** / void)
// get their own hooks so an integer argument never travels as an id.
// gMetal3SelfCall mirrors the Metal 4 guard: the observe path checks it before
// any counter (the shim's own init does not call these factories). The hooks
// are installed inside ShimAbsorbInit after every existing probe and after the
// whole Metal 4 matrix. Known gaps, left for later cards: drawMesh call-level,
// acceleration-structure build/refit encoder-level, MTLIO load/commit/status-
// level and residency commit-level observation are NOT covered here.
#define SHIM_METAL3_LOG_CAP 3

// YES only while the shim itself calls a hooked selector. The shim currently
// calls none of these factories; the flag stays NO and the observe path still
// checks it first, exactly like the Metal 4 matrix.
static BOOL gMetal3SelfCall = NO;

typedef struct {
    const char *name;     // selector name: lookup key + log text
    IMP orig;             // original implementation, called unchanged
    atomic_int calls;     // per-symbol call count (atomic: app threads race here)
    BOOL voidAsync;       // YES: void-returning async factory; logs call #n only
} ShimMetal3Sym;

// Generic selectors: object arguments, object result (resolved from strings at
// runtime; a runtime lacking one skips its hook).
static const char *const kShimMetal3DeviceSels[] = {
    "newIOCommandQueueWithDescriptor:error:",
    "newIOFileHandleWithURL:error:",
    "newAccelerationStructureWithDescriptor:",
    "newIntersectionFunctionTableWithDescriptor:",
    "newBinaryArchiveWithDescriptor:error:",
    "newDynamicLibraryWithURL:error:",
    "newDynamicLibrary:error:",
    "newResidencySetWithDescriptor:error:",
    "newRasterizationRateMapWithDescriptor:",
};
// Dedicated-signature selectors: integer / void / four-argument forms the
// generic probes must not carry (an NSUInteger must never travel as an id).
static const char *const kShimMetal3SpecialSels[] = {
    "newIOFileHandleWithURL:compressionMethod:error:",
    "newAccelerationStructureWithSize:",
    "newRenderPipelineStateWithMeshDescriptor:options:reflection:error:",
    "newRenderPipelineStateWithMeshDescriptor:completionHandler:",
};
static ShimMetal3Sym gShimMetal3Syms[SHIM_METAL4_SEL_COUNT(kShimMetal3DeviceSels) + SHIM_METAL4_SEL_COUNT(kShimMetal3SpecialSels)];
static unsigned gShimMetal3SymCount;

static ShimMetal3Sym *ShimMetal3SymForSEL(SEL _cmd) {
    const char *name = sel_getName(_cmd);
    for (unsigned i = 0; i < gShimMetal3SymCount; i++)
        if (gShimMetal3Syms[i].name && !strcmp(gShimMetal3Syms[i].name, name)) return &gShimMetal3Syms[i];
    return NULL;
}

// Count one call of a hooked selector; log the first SHIM_METAL3_LOG_CAP calls
// only. Calls made by the shim itself are not application calls and are not
// counted (the self-call check runs before any counter is touched).
static void ShimMetal3Observe(SEL _cmd, id result) {
    if (gMetal3SelfCall) return;
    ShimMetal3Sym *e = ShimMetal3SymForSEL(_cmd);
    if (!e) return;
    int n = atomic_fetch_add(&e->calls, 1) + 1;
    if (n <= SHIM_METAL3_LOG_CAP) {
        if (e->voidAsync) SHIMLog(@"SHIM Metal3 %s call #%d", sel_getName(_cmd), n);
        else SHIMLog(@"SHIM Metal3 %s call #%d -> %@", sel_getName(_cmd), n, result ? @"ok" : @"nil");
    }
}

// Generic hooks: one per argument count; every argument and the result travel
// verbatim (an error out-parameter is only forwarded, never dereferenced).
static __attribute__((ns_returns_retained)) id ShimMetal3Probe1(id self, SEL _cmd, id a) {
    ShimMetal3Sym *e = ShimMetal3SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL, id))e->orig)(self, _cmd, a) : nil;
    ShimMetal3Observe(_cmd, r);
    return r;
}
static __attribute__((ns_returns_retained)) id ShimMetal3Probe2(id self, SEL _cmd, id a, id b) {
    ShimMetal3Sym *e = ShimMetal3SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL, id, id))e->orig)(self, _cmd, a, b) : nil;
    ShimMetal3Observe(_cmd, r);
    return r;
}

// Dedicated-signature hooks: exact argument types, original result returned
// (or void forwarded) untouched, error out-parameters forwarded only.
// -[MTLDevice newIOFileHandleWithURL:compressionMethod:error:]
static __attribute__((ns_returns_retained)) id ShimMetal3IOFileHandleCompression(id self, SEL _cmd, id url, NSUInteger method, NSError **error) {
    ShimMetal3Sym *e = ShimMetal3SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL, id, NSUInteger, NSError **))e->orig)(self, _cmd, url, method, error) : nil;
    ShimMetal3Observe(_cmd, r);
    return r;
}
// -[MTLDevice newAccelerationStructureWithSize:]
static __attribute__((ns_returns_retained)) id ShimMetal3ASWithSize(id self, SEL _cmd, NSUInteger size) {
    ShimMetal3Sym *e = ShimMetal3SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL, NSUInteger))e->orig)(self, _cmd, size) : nil;
    ShimMetal3Observe(_cmd, r);
    return r;
}
// -[MTLDevice newRenderPipelineStateWithMeshDescriptor:options:reflection:error:]
static __attribute__((ns_returns_retained)) id ShimMetal3MeshRPState(id self, SEL _cmd, id descriptor, NSUInteger options, id *reflection, NSError **error) {
    ShimMetal3Sym *e = ShimMetal3SymForSEL(_cmd);
    id r = e ? ((id (*)(id, SEL, id, NSUInteger, id *, NSError **))e->orig)(self, _cmd, descriptor, options, reflection, error) : nil;
    ShimMetal3Observe(_cmd, r);
    return r;
}
// -[MTLDevice newRenderPipelineStateWithMeshDescriptor:completionHandler:] is
// void: forward it, then count (no result to report; the observe path logs
// call #n only for voidAsync selectors).
static void ShimMetal3MeshRPStateAsync(id self, SEL _cmd, id descriptor, id handler) {
    ShimMetal3Sym *e = ShimMetal3SymForSEL(_cmd);
    if (e) ((void (*)(id, SEL, id, id))e->orig)(self, _cmd, descriptor, handler);
    ShimMetal3Observe(_cmd, nil);
}

static IMP ShimMetal3HookForSel(const char *name) {
    if (!strcmp(name, "newIOFileHandleWithURL:compressionMethod:error:")) return (IMP)ShimMetal3IOFileHandleCompression;
    if (!strcmp(name, "newAccelerationStructureWithSize:")) return (IMP)ShimMetal3ASWithSize;
    if (!strcmp(name, "newRenderPipelineStateWithMeshDescriptor:options:reflection:error:")) return (IMP)ShimMetal3MeshRPState;
    if (!strcmp(name, "newRenderPipelineStateWithMeshDescriptor:completionHandler:")) return (IMP)ShimMetal3MeshRPStateAsync;
    unsigned colons = 0;
    for (const char *p = name; *p; p++) if (*p == ':') colons++;
    return colons <= 1 ? (IMP)ShimMetal3Probe1 : (IMP)ShimMetal3Probe2;
}

// Local protocol for the requested shader language version (card m3d03): read
// only through a runtime-resolved selector, no SDK symbol dependency.
@protocol ShimMetal3LanguageVersionRequest <NSObject>
@property (nonatomic, readonly) NSInteger languageVersion;
@end

// Log the language version the caller asked newLibraryWithSource for, first
// three requests only (absent when the options object has no languageVersion).
// Observation only: the compile, its result and the error are untouched.
static void ShimMetal3LogLanguageVersion(id opts) {
    static atomic_int logged;
    if (atomic_fetch_add(&logged, 1) >= SHIM_METAL3_LOG_CAP) return;
    SEL lv = NSSelectorFromString(@"languageVersion");
    if (opts && [opts respondsToSelector:lv]) {
        NSInteger v = [(id<ShimMetal3LanguageVersionRequest>)opts languageVersion];
        SHIMLog(@"SHIM Metal3 languageVersion=%ld", (long)v);
    } else {
        SHIMLog(@"SHIM Metal3 languageVersion=absent");
    }
}

// Install one hook per selector that exists on cls; record the original IMP so
// the hook can call it. A selector the runtime lacks is skipped; nothing is
// ever added to the class here.
static void ShimMetal3Install(Class cls, const char *const *sels, unsigned count) {
    for (unsigned i = 0; i < count; i++) {
        SEL sel = NSSelectorFromString([NSString stringWithUTF8String:sels[i]]);
        Method m = (cls && sel) ? class_getInstanceMethod(cls, sel) : NULL;
        if (!m) continue;
        ShimMetal3Sym *e = &gShimMetal3Syms[gShimMetal3SymCount];
        e->name = sels[i];
        e->orig = method_setImplementation(m, ShimMetal3HookForSel(sels[i]));
        e->voidAsync = !strcmp(sels[i], "newRenderPipelineStateWithMeshDescriptor:completionHandler:");
        atomic_init(&e->calls, 0);
        gShimMetal3SymCount++;
    }
}
__attribute__((constructor)) static void ShimAbsorbInit(void) {
    if ([NSBundle.mainBundle.infoDictionary[@"SHIMNoEarlyMetal"] boolValue]) { SHIMLog(@"SHIM early Metal setup skipped"); return; }
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Class dc = object_getClass(device);
    ShimAbsorbMissing(dc);
    ShimAbsorbMissing(CAMetalLayer.class);
    if (gMacRoot) {
        method_setImplementation(class_getInstanceMethod(dc, @selector(newDefaultLibrary)), (IMP)ShimNewDefaultLibrary);
        method_setImplementation(class_getInstanceMethod(dc, @selector(newDefaultLibraryWithBundle:error:)), (IMP)ShimNewDefaultLibraryWithBundle);
    }
    // library class: compile a trivial library to find it
    id<MTLLibrary> probe = [device newLibraryWithSource:@"kernel void k(){}" options:nil error:nil];
    Method nf = class_getInstanceMethod(object_getClass(probe), @selector(newFunctionWithName:));
    if (nf) gNewFunction = method_setImplementation(nf, (IMP)ShimNewFunctionWithName);
    gSupportsFamily = method_setImplementation(class_getInstanceMethod(dc, @selector(supportsFamily:)), (IMP)ShimSupportsFamily);
    gLibFile = method_setImplementation(class_getInstanceMethod(dc, @selector(newLibraryWithFile:error:)), (IMP)ShimLibFile);
    gLibSource = method_setImplementation(class_getInstanceMethod(dc, @selector(newLibraryWithSource:options:error:)), (IMP)ShimLibSource);
    id compiler = nil;
    if (@available(iOS 26.0, *)) {
        // gMetal4SelfCall: the shim's own probe must never be counted as an app call.
        gMetal4SelfCall = YES;
        compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
        gMetal4SelfCall = NO;
        Method cm = compiler ? class_getInstanceMethod(object_getClass(compiler), @selector(newLibraryWithDescriptor:error:)) : NULL;
        if (cm) gC4Lib = method_setImplementation(cm, (IMP)ShimC4Lib);
    }
    gBufLen = Swap(dc, @selector(newBufferWithLength:options:), (IMP)ShimBufLen);
    gBufBytes = Swap(dc, @selector(newBufferWithBytes:length:options:), (IMP)ShimBufBytes);
    gBufNoCopy = Swap(dc, @selector(newBufferWithBytesNoCopy:length:options:deallocator:), (IMP)ShimBufNoCopy);
    // didModifyRange: is macOS-only and asserts on iOS; probe a real buffer for its concrete
    // class and swap the method to a no-op (logged once; a missing method is not fatal).
    id<MTLBuffer> bufProbe = [device newBufferWithLength:16 options:MTLResourceStorageModeShared];
    if (bufProbe) {
        Class bc = object_getClass(bufProbe);
        Method dm = class_getInstanceMethod(bc, NSSelectorFromString(@"didModifyRange:"));
        if (dm) {
            gDidModifyRange = method_setImplementation(dm, (IMP)ShimDidModifyRange);
            SHIMLog(@"SHIM Metal didModifyRange -> noop (class %@)", bc);
        } else {
            SHIMLog(@"SHIM Metal didModifyRange: not found on %@, nothing to noop", bc);
        }
    } else {
        SHIMLog(@"SHIM Metal didModifyRange: probe buffer unavailable, skipped");
    }
    gTexSetMode = Swap(MTLTextureDescriptor.class, @selector(setStorageMode:), (IMP)ShimTexSetMode);
    gTexSetOpts = Swap(MTLTextureDescriptor.class, @selector(setResourceOptions:), (IMP)ShimTexSetOpts);
    gHeapSetMode = Swap(MTLHeapDescriptor.class, @selector(setStorageMode:), (IMP)ShimHeapSetMode);
    gHeapSetOpts = Swap(MTLHeapDescriptor.class, @selector(setResourceOptions:), (IMP)ShimHeapSetOpts);
    Class lc = object_getClass(probe);
    gLibData = method_setImplementation(class_getInstanceMethod(dc, @selector(newLibraryWithData:error:)), (IMP)ShimLibData);
    gLibURL = method_setImplementation(class_getInstanceMethod(dc, @selector(newLibraryWithURL:error:)), (IMP)ShimLibURL);
    gFnConst = method_setImplementation(class_getInstanceMethod(lc, @selector(newFunctionWithName:constantValues:error:)), (IMP)ShimFnConst);
    gFnDesc = method_setImplementation(class_getInstanceMethod(lc, @selector(newFunctionWithDescriptor:error:)), (IMP)ShimFnDesc);
    // Metal 4 detection matrix: installed LAST, after every probe above has run on the
    // real IMPs, so no shim-internal call is counted. SHIMNoEarlyMetal=1 skips this whole
    // constructor, like every other hook here. compiler == nil (older runtime) skips the
    // MTL4Compiler selectors; a selector the runtime lacks is skipped too, never added.
    ShimMetal4Install(dc, kShimMetal4DeviceSels, SHIM_METAL4_SEL_COUNT(kShimMetal4DeviceSels));
    ShimMetal4Install(compiler ? object_getClass(compiler) : NULL, kShimMetal4CompilerSels, SHIM_METAL4_SEL_COUNT(kShimMetal4CompilerSels));
    // Metal 3 detection matrix: installed last, after the Metal 4 matrix and
    // every probe above, so no shim-internal call is counted. The shim itself
    // does not call these factories; gMetal3SelfCall stays NO (the observe path
    // checks it first anyway). A selector the runtime lacks is skipped, never
    // added. MetalFX is deliberately not hooked here (P1/P3/P4 own that surface).
    ShimMetal3Install(dc, kShimMetal3DeviceSels, SHIM_METAL4_SEL_COUNT(kShimMetal3DeviceSels));
    ShimMetal3Install(dc, kShimMetal3SpecialSels, SHIM_METAL4_SEL_COUNT(kShimMetal3SpecialSels));
}

// MARK: reported RAM for NSProcessInfo (sysctl side is in libSystem.m)
static unsigned long long gReportedMemory;
static unsigned long long ShimPhysicalMemory(id self, SEL _cmd) { return gReportedMemory; }

__attribute__((constructor)) static void ShimMemoryInit(void) {
    NSNumber *gb = NSBundle.mainBundle.infoDictionary[@"SHIMReportedMemoryGB"];
    if (!gb) return;
    gReportedMemory = (unsigned long long)(gb.doubleValue * 1073741824.0);
    method_setImplementation(class_getInstanceMethod(NSProcessInfo.class, @selector(physicalMemory)), (IMP)ShimPhysicalMemory);
    SHIMLog(@"SHIM reporting %.0f GB of RAM override: NSProcessInfo physicalMemory forced via SHIMReportedMemoryGB", gb.doubleValue);
}

// MARK: run-loop modes. On macOS, AppKit's modes (NSEventTrackingRunLoopMode, NSModalPanelRunLoopMode)
// are common modes, so input sources keep firing while a game pumps in them. On iOS they are
// unknown custom modes and UIKit/GameController input never arrives. Any non-default mode a game
// runs gets added to the common modes (logged once per mode).
static IMP gRunModeIMP;
static BOOL ShimRunMode(NSRunLoop *self, SEL _cmd, NSRunLoopMode mode, NSDate *limit) {
    static NSMutableSet *seen;
    if (mode && ![mode isEqualToString:NSDefaultRunLoopMode] && ![mode isEqualToString:NSRunLoopCommonModes]) {
        @synchronized (NSRunLoop.class) {
            if (!seen) seen = [NSMutableSet new];
            if (![seen containsObject:mode]) {
                [seen addObject:mode];
                CFRunLoopAddCommonMode(self.getCFRunLoop, (__bridge CFStringRef)mode);
                SHIMLog(@"SHIM run loop mode %@ added to common modes", mode);
            }
        }
    }
    return ((BOOL (*)(id, SEL, id, id))gRunModeIMP)(self, _cmd, mode, limit);
}

__attribute__((constructor)) static void ShimRunLoopModesInit(void) {
    for (NSString *m in @[@"NSEventTrackingRunLoopMode", @"NSModalPanelRunLoopMode"])
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), (__bridge CFStringRef)m);
    gRunModeIMP = method_setImplementation(class_getInstanceMethod(NSRunLoop.class, @selector(runMode:beforeDate:)), (IMP)ShimRunMode);
}

// MARK: Case-sensitivity probe. Mac engines ask the volume whether the filesystem is
// case-sensitive via -[NSURL getResourceValue:forKey:error:] / -[NSURL resourceValuesForKeys:error:]
// with NSURLVolumeSupportsCaseSensitiveNamesKey, and refuse to run on a case-sensitive volume;
// the iPad app container's APFS is case-sensitive, so the engine aborts with a "case-sensitive
// file systems" alert. The shim already presents a case-insensitive view of the bundle, so
// report NO (case-insensitive) for that key and pass every other key through to the original
// implementation. method_setImplementation keeps the original IMP (no recursion).
static IMP gGetResourceValue, gResourceValuesForKeys;
static BOOL ShimGetResourceValue(id self, SEL _cmd, id __autoreleasing *value, NSURLResourceKey key, NSError **error) {
    if (key == NSURLVolumeSupportsCaseSensitiveNamesKey) {
        if (value) *value = @NO;
        return YES;
    }
    return ((BOOL (*)(id, SEL, id __autoreleasing *, id, id *))gGetResourceValue)(self, _cmd, value, key, error);
}
static NSDictionary *ShimResourceValuesForKeys(id self, SEL _cmd, NSArray<NSURLResourceKey> *keys, NSError **error) {
    NSDictionary *values = ((NSDictionary *(*)(id, SEL, id, id *))gResourceValuesForKeys)(self, _cmd, keys, error);
    if (!values || ![keys containsObject:NSURLVolumeSupportsCaseSensitiveNamesKey]) return values;
    NSMutableDictionary *fixed = [values mutableCopy];
    fixed[NSURLVolumeSupportsCaseSensitiveNamesKey] = @NO;  // report case-insensitive, keep the rest
    return fixed;
}
__attribute__((constructor)) static void ShimCaseSensitivityInit(void) {
    Method m = class_getInstanceMethod(NSURL.class, @selector(getResourceValue:forKey:error:));
    if (m) gGetResourceValue = method_setImplementation(m, (IMP)ShimGetResourceValue);
    // resourceValuesForKeys:error: may be absent on some runtimes; skip rather than add it.
    Method mv = class_getInstanceMethod(NSURL.class, @selector(resourceValuesForKeys:error:));
    if (mv) gResourceValuesForKeys = method_setImplementation(mv, (IMP)ShimResourceValuesForKeys);
    SHIMLog(@"SHIM volume case-sensitivity -> case-insensitive (getResourceValue %p, resourceValuesForKeys %p)",
           (void *)gGetResourceValue, (void *)gResourceValuesForKeys);
}

// MARK: method tracing (Info.plist SHIMTrace: ["Class.selector", ...]): logs the first 20 calls of
// each listed method, then calls the original. For void methods with up to 4 pointer-sized args.
static NSMutableDictionary<NSString *, NSValue *> *gTraced;
static void ShimTraceIMP(id self, SEL _cmd, void *a, void *b, void *c, void *d) {
    IMP orig = NULL; NSString *key = nil;
    for (Class k = object_getClass(self); k && !orig; k = class_getSuperclass(k)) {
        key = [NSString stringWithFormat:@"%s %s", class_getName(k), sel_getName(_cmd)];
        orig = gTraced[key].pointerValue;
    }
    static NSMutableDictionary *counts;
    @synchronized (NSNull.null) {
        if (!counts) counts = [NSMutableDictionary new];
        int n = [counts[key] intValue] + 1; counts[key] = @(n);
        if (n <= 20) SHIMLog(@"SHIM trace -[%@] #%d arg=%p", key, n, a);
    }
    if (orig) ((void (*)(id, SEL, void *, void *, void *, void *))orig)(self, _cmd, a, b, c, d);
}

static void ShimInstallTraces(void) {
    gTraced = [NSMutableDictionary new];
    for (NSString *entry in NSBundle.mainBundle.infoDictionary[@"SHIMTrace"]) {
        NSArray *p = [entry componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" ."]];
        Class c = NSClassFromString(p.firstObject);
        Method m = c ? class_getInstanceMethod(c, NSSelectorFromString(p.lastObject)) : NULL;
        if (!m) { SHIMLog(@"SHIM trace: %@ not found", entry); continue; }
        NSString *key = [NSString stringWithFormat:@"%@ %@", p.firstObject, p.lastObject];
        gTraced[key] = [NSValue valueWithPointer:method_setImplementation(m, (IMP)ShimTraceIMP)];
        SHIMLog(@"SHIM trace on %@", entry);
    }
}

__attribute__((constructor)) static void ShimTraceInit(void) {
    if (!NSBundle.mainBundle.infoDictionary[@"SHIMTrace"]) return;
    // game classes come from the main executable, which is initialized after this library
    dispatch_async(dispatch_get_main_queue(), ^{ ShimInstallTraces(); });
}

// MARK: frame pacing log: what the game asks the display for (logged when the value changes)
static IMP gSetRange, gPresentMin, gDrawablePresentMin;
static void ShimLogPacing(NSString *what, double a, double b, double c) {
    static NSMutableDictionary *last;
    @synchronized (NSNull.null) {
        if (!last) last = [NSMutableDictionary new];
        NSString *v = [NSString stringWithFormat:@"%.4f %.4f %.4f", a, b, c];
        if ([last[what] isEqualToString:v]) return;
        last[what] = v;
    }
    SHIMLog(@"SHIM pacing %@: %.4f %.4f %.4f", what, a, b, c);
}
static void ShimSetRange(id self, SEL _cmd, CAFrameRateRange r) {
    ShimLogPacing(@"displayLink preferredFrameRateRange min/max/preferred", r.minimum, r.maximum, r.preferred);
    ((void (*)(id, SEL, CAFrameRateRange))gSetRange)(self, _cmd, r);
}
static void ShimPresentMin(id self, SEL _cmd, id drawable, CFTimeInterval d) {
    ShimLogPacing(@"commandBuffer presentDrawable afterMinimumDuration (ms)", d * 1000, 0, 0);
    ((void (*)(id, SEL, id, CFTimeInterval))gPresentMin)(self, _cmd, drawable, d);
}
static void ShimDrawablePresentMin(id self, SEL _cmd, CFTimeInterval d) {
    ShimLogPacing(@"drawable presentAfterMinimumDuration (ms)", d * 1000, 0, 0);
    ((void (*)(id, SEL, CFTimeInterval))gDrawablePresentMin)(self, _cmd, d);
}

__attribute__((constructor)) static void ShimPacingLogInit(void) {
    if (@available(iOS 17.0, *)) {
        Method m = class_getInstanceMethod(CAMetalDisplayLink.class, @selector(setPreferredFrameRateRange:));
        if (m) gSetRange = method_setImplementation(m, (IMP)ShimSetRange);
    }
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    Method pm = cb ? class_getInstanceMethod(object_getClass(cb), @selector(presentDrawable:afterMinimumDuration:)) : NULL;
    if (pm) gPresentMin = method_setImplementation(pm, (IMP)ShimPresentMin);
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev; layer.drawableSize = CGSizeMake(16, 16);
    id<CAMetalDrawable> d = [layer nextDrawable];
    Method dm = d ? class_getInstanceMethod(object_getClass(d), @selector(presentAfterMinimumDuration:)) : NULL;
    if (dm) gDrawablePresentMin = method_setImplementation(dm, (IMP)ShimDrawablePresentMin);
}

// MARK: GameController diagnostics: does the game install input handlers, and do they fire?
#import <GameController/GameController.h>
static IMP gSetButtonHandler, gSetDpadHandler, gSetPadHandler;
static _Atomic int gGCHandlersSet, gGCFired;
static void ShimSetButtonHandler(id self, SEL _cmd, GCControllerButtonValueChangedHandler h) {
    if (atomic_fetch_add(&gGCHandlersSet, 1) < 3) SHIMLog(@"SHIM GC game set button handler on %@", [self localizedName] ?: NSStringFromClass([self class]));
    GCControllerButtonValueChangedHandler w = h ? ^(GCControllerButtonInput *b, float v, BOOL p) {
        if (atomic_fetch_add(&gGCFired, 1) < 5) SHIMLog(@"SHIM GC button handler fired %@ %.2f", b.localizedName, v);
        h(b, v, p);
    } : nil;
    ((void (*)(id, SEL, id))gSetButtonHandler)(self, _cmd, w);
}
static void ShimSetDpadHandler(id self, SEL _cmd, GCControllerDirectionPadValueChangedHandler h) {
    if (atomic_fetch_add(&gGCHandlersSet, 1) < 3) SHIMLog(@"SHIM GC game set dpad handler");
    GCControllerDirectionPadValueChangedHandler w = h ? ^(GCControllerDirectionPad *d, float x, float y) {
        if (atomic_fetch_add(&gGCFired, 1) < 5) SHIMLog(@"SHIM GC dpad handler fired %.2f %.2f", x, y);
        h(d, x, y);
    } : nil;
    ((void (*)(id, SEL, id))gSetDpadHandler)(self, _cmd, w);
}
static void ShimSetPadHandler(id self, SEL _cmd, GCExtendedGamepadValueChangedHandler h) {
    SHIMLog(@"SHIM GC game set extendedGamepad handler");
    GCExtendedGamepadValueChangedHandler w = h ? ^(GCExtendedGamepad *g, GCControllerElement *e) {
        if (atomic_fetch_add(&gGCFired, 1) < 5) SHIMLog(@"SHIM GC gamepad handler fired");
        h(g, e);
    } : nil;
    ((void (*)(id, SEL, id))gSetPadHandler)(self, _cmd, w);
}
__attribute__((constructor)) static void HookGCHandlers(void) {
    gSetButtonHandler = method_setImplementation(class_getInstanceMethod(GCControllerButtonInput.class, @selector(setValueChangedHandler:)), (IMP)ShimSetButtonHandler);
    gSetDpadHandler = method_setImplementation(class_getInstanceMethod(GCControllerDirectionPad.class, @selector(setValueChangedHandler:)), (IMP)ShimSetDpadHandler);
    gSetPadHandler = method_setImplementation(class_getInstanceMethod(GCExtendedGamepad.class, @selector(setValueChangedHandler:)), (IMP)ShimSetPadHandler);
}
