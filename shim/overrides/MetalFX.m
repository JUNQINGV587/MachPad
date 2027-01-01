// MetalFX.m — generic MetalFX frame-interpolation prototype (game-agnostic).
//
// One compiled version, five jobs:
//   P1  probe the game's MTLFXTemporalScaler inputs (SHIM-MFX-P1 every 60 encodes)
//   P2  count the game's own MetalFX Frame-Interpolator probing   (SHIM-MFX-P2)
//   P3  observe the Metal 3 spatial scaler factory and encode (SHIM-MFX-P3,
//       first 3 calls, with the descriptor creation-time configuration)
//   P4  probe the Metal 4 MetalFX variant factories (device+compiler) and the
//       encode calls of the MTL4 FX objects they return (SHIM-MFX- P4, first 3)
//   FI  when the switch file says ON, interpolate between the game's upscaled
//       frames and present them ~half a frame after each real present
//       (SHIM-MFX-stats every 2 s)
//
// Design notes (read before changing anything):
//   * No compile-time MetalFX symbols. Every MetalFX class/selector is resolved
//     at runtime (NSClassFromString + local protocols + objc_msgSend), so this
//     dylib never fails to bind on an OS without MetalFX. The real framework is
//     pulled in for the GAME's imports via -Wl,-reexport_framework MetalFX
//     (the convert_app.py shim pattern); the app binary's MetalFX load command
//     is rewritten to @rpath/libShim_MetalFX.dylib by the converter's IPA surgery.
//   * Color source = the game's temporal scaler outputTexture. Motion/depth come
//     from the same scaler. The descriptor first gets the game's scaler handed
//     to it (descriptor.scaler); if creation returns nil we retry without the
//     scaler and feed motion/depth per frame instead. The path taken is logged.
//   * FI work is encoded into the GAME's command buffer right after the scaler's
//     own encode (same buffer = ordered GPU execution = no cross-queue tearing of
//     the color input). The interpolated frame is presented between real frames:
//     on each real present we blit the previous frame's FI output into a fresh
//     pooled drawable and present it with afterMinimumDuration ~= half the
//     measured frame interval.
//   * Every failure path degrades to "no interpolated frames": skips are counted
//     and reported in SHIM-MFX-stats, never retried in a loop, never block the
//     game beyond one bounded blit wait.
//   * Switch files (1/on/true/yes = ON; anything else or missing = OFF;
//     hot-reloaded every 2 s, so pushing a file toggles behavior without a
//     reinstall):
//       mfxfi.txt    FI on/off (default OFF; P1/P2 probes still log while off)
//       mfxblit.txt  wait/0/sync/legacy = legacy blocking blit; anything else
//                    (incl. missing) = async present (default)
//     Searched in the app's Documents/ and in every subdirectory of the data
//     container's Library/Application Support/ (enumerated at runtime with
//     NSFileManager; no game directory name is hardcoded).
//   * All logging via os_log %{public} (iOS redacts dynamic NSLog strings).

#import "shimlog.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <stdatomic.h>

// ---------------------------------------------------------------------------
// Local protocol mirrors of the MetalFX API we touch. Deliberately minimal and
// resolved at runtime; signatures copied from the iOS 27.3 SDK headers
// (MTLFXFrameInterpolator.h / MTLFXTemporalScaler.h).
// ---------------------------------------------------------------------------
@protocol MfxDrawable <NSObject>
- (id<MTLTexture>)texture;
@end

@protocol MfxScaler <NSObject>
- (id<MTLTexture>)colorTexture;
- (id<MTLTexture>)depthTexture;
- (id<MTLTexture>)motionTexture;
- (id<MTLTexture>)outputTexture;
- (id<MTLTexture>)reactiveMaskTexture;  // may be absent; guard with respondsToSelector
- (MTLPixelFormat)outputTextureFormat;
- (MTLPixelFormat)depthTextureFormat;
- (MTLPixelFormat)motionTextureFormat;
- (NSUInteger)inputWidth;
- (NSUInteger)inputHeight;
- (NSUInteger)outputWidth;
- (NSUInteger)outputHeight;
- (float)motionVectorScaleX;
- (float)motionVectorScaleY;
- (BOOL)isDepthReversed;
- (void)setReset:(BOOL)reset;           // game resets its history on scene cuts
- (void)encodeToCommandBuffer:(id<MTLCommandBuffer>)cb;
@end

@protocol MfxFIDescriptor <NSObject>
- (void)setColorTextureFormat:(MTLPixelFormat)f;
- (void)setOutputTextureFormat:(MTLPixelFormat)f;
- (void)setDepthTextureFormat:(MTLPixelFormat)f;
- (void)setMotionTextureFormat:(MTLPixelFormat)f;
- (void)setInputWidth:(NSUInteger)w;
- (void)setInputHeight:(NSUInteger)h;
- (void)setOutputWidth:(NSUInteger)w;
- (void)setOutputHeight:(NSUInteger)h;
- (void)setRequiresPrevColorTexture:(BOOL)b;
- (void)setScaler:(id)scaler;           // id<MTLFXFrameInterpolatableScaler>, handed the game's scaler
- (id)newFrameInterpolatorWithDevice:(id<MTLDevice>)device;
@end

@protocol MfxFI <NSObject>
- (void)setColorTexture:(id<MTLTexture>)t;
- (void)setPrevColorTexture:(id<MTLTexture>)t;
- (void)setDepthTexture:(id<MTLTexture>)t;
- (void)setMotionTexture:(id<MTLTexture>)t;
- (void)setOutputTexture:(id<MTLTexture>)t;
- (void)setMotionVectorScaleX:(float)f;
- (void)setMotionVectorScaleY:(float)f;
- (void)setDeltaTime:(float)f;
- (void)setAspectRatio:(float)f;
- (void)setShouldResetHistory:(BOOL)b;
- (void)encodeToCommandBuffer:(id<MTLCommandBuffer>)cb;
- (NSUInteger)outputTextureUsage;       // optional; guarded
@end

// ---------------------------------------------------------------------------
// Logging
// ---------------------------------------------------------------------------
static void MfxLog(NSString *fmt, ...) {
    if (!ShimDebugLog()) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    // OS_LOG_TYPE_INFO (not DEFAULT): the iOS syslog stream does not forward
    // OS_LOG_TYPE_DEFAULT messages (0 <DEFAULT> lines in a 60s / 2.2M-line
    // capture), so default-level shim logs never reach `syslog live`. INFO is
    // proven to stream; %{public} keeps dynamic values un-redacted.
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_INFO, "SHIM-MFX- %{public}@", s);
}

static NSString *MfxTexInfo(id t) {
    if (![t isKindOfClass:[NSObject class]]) return @"nil";
    id<MTLTexture> tex = t;
    @try {
        return [NSString stringWithFormat:@"%lulx%lu fmt=%ld",
                (unsigned long)tex.width, (unsigned long)tex.height, (long)tex.pixelFormat];
    } @catch (__unused NSException *e) {
        return @"<unreadable>";
    }
}

// ---------------------------------------------------------------------------
// Descriptor property probes (P1 creation-time completion + P3 config log)
//
// Every property is read at runtime: NSSelectorFromString, a
// respondsToSelector: guard, then objc_msgSend cast to a pointer type
// matching the getter's return class. A property the target OS does not
// expose yields "skipped" instead of crashing. Integer-class getters
// (NSUInteger sizes, MTLPixelFormat / enum formats, BOOL flags) return in
// x0 on arm64; float scales return in d0 and need their own cast. No
// compile-time MetalFX symbol is involved - the selectors only ever exist
// as strings.
// ---------------------------------------------------------------------------
static NSString *MfxDescNSUInteger(id desc, NSString *selName) {
    SEL sel = NSSelectorFromString(selName);
    if (!desc || !sel || ![desc respondsToSelector:sel]) return @"skipped";
    return [NSString stringWithFormat:@"%lu",
            (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sel)];
}
static NSString *MfxDescFormat(id desc, NSString *selName) {
    SEL sel = NSSelectorFromString(selName);
    if (!desc || !sel || ![desc respondsToSelector:sel]) return @"skipped";
    return [NSString stringWithFormat:@"%ld",
            (long)((NSInteger (*)(id, SEL))objc_msgSend)(desc, sel)];
}
static NSString *MfxDescFlag(id desc, NSString *selName) {
    SEL sel = NSSelectorFromString(selName);
    if (!desc || !sel || ![desc respondsToSelector:sel]) return @"skipped";
    return ((BOOL (*)(id, SEL))objc_msgSend)(desc, sel) ? @"YES" : @"NO";
}
static NSString *MfxDescFloat(id desc, NSString *selName) {
    SEL sel = NSSelectorFromString(selName);
    if (!desc || !sel || ![desc respondsToSelector:sel]) return @"skipped";
    return [NSString stringWithFormat:@"%.3f",
            ((float (*)(id, SEL))objc_msgSend)(desc, sel)];
}

// P3 factory log: the spatial descriptor's creation-time configuration.
// Every field is guarded; an absent property prints skipped.
static NSString *MfxP3DescriptorConfig(id desc) {
    return [NSString stringWithFormat:
            @"in=%@x%@ out=%@x%@ colorFmt=%@ outFmt=%@ colorProcessingMode=%@",
            MfxDescNSUInteger(desc, @"inputWidth"),
            MfxDescNSUInteger(desc, @"inputHeight"),
            MfxDescNSUInteger(desc, @"outputWidth"),
            MfxDescNSUInteger(desc, @"outputHeight"),
            MfxDescFormat(desc, @"colorTextureFormat"),
            MfxDescFormat(desc, @"outputTextureFormat"),
            MfxDescFormat(desc, @"colorProcessingMode")];
}

// P1 completion: the temporal descriptor's creation-time configuration,
// logged on the first three factory calls. Observation only - nothing on
// the Metal 3 temporal path (encode counting, FI wiring) changes.
static void MfxLogTemporalDescriptor(id desc, unsigned n) {
    MfxLog(@"P1 -[MTLFXTemporalScalerDescriptor newTemporalScalerWithDevice:] cfg #%u "
           @"in=%@x%@ out=%@x%@ colorFmt=%@ outFmt=%@ autoExposure=%@ inputContentProperties=%@ "
           @"contentMinScale=%@ contentMaxScale=%@ reactiveMaskEnabled=%@ reactiveMaskFmt=%@ syncInit=%@",
           n,
           MfxDescNSUInteger(desc, @"inputWidth"),
           MfxDescNSUInteger(desc, @"inputHeight"),
           MfxDescNSUInteger(desc, @"outputWidth"),
           MfxDescNSUInteger(desc, @"outputHeight"),
           MfxDescFormat(desc, @"colorTextureFormat"),
           MfxDescFormat(desc, @"outputTextureFormat"),
           MfxDescFlag(desc, @"isAutoExposureEnabled"),
           MfxDescFlag(desc, @"isInputContentPropertiesEnabled"),
           MfxDescFloat(desc, @"inputContentMinScale"),
           MfxDescFloat(desc, @"inputContentMaxScale"),
           MfxDescFlag(desc, @"isReactiveMaskTextureEnabled"),
           MfxDescFormat(desc, @"reactiveMaskTextureFormat"),
           MfxDescFlag(desc, @"requiresSynchronousInitialization"));
}

// ---------------------------------------------------------------------------
// State (render-thread ownership unless noted; counters are atomic)
// ---------------------------------------------------------------------------
static id              gScaler;        // last-seen game temporal scaler (retained)
static id<MTLDevice>   gDevice;
static id<MTLCommandQueue> gQueue;
static id              gFI;            // MTLFXFrameInterpolator instance
static id<MTLTexture>  gFiTex;         // our private FI output texture
static MTLPixelFormat  gFiTFmt;
static NSUInteger      gFiW, gFiH;     // dimensions gFiTex was created for
static BOOL            gSwitchOn = NO;
static BOOL            gFiDead = NO;   // creation failed; stop trying this session
static BOOL            gWantPrevCopy = NO; // fallback: we keep our own prev-color copies
static id<MTLTexture>  gPrevA, gPrevB;
static BOOL            gPrevTurn = NO;
static BOOL            gPendingReset = NO;
static id<MTLCommandBuffer> gLastGameCb;    // game command buffer that carried the last FI encode
static CFAbsoluteTime  gLastPresentT;
static CFAbsoluteTime  gLastEncT;
static float           gPresentInterval; // most recent real-present interval (s)
static BOOL            gSelfMaking = NO;   // we are inside our own newFrameInterpolator call
static BOOL            gFirstFmtMismatchLogged = NO;

static atomic_uint gEncCalls, gRealPresents, gInterpPresents;
static atomic_uint gP2SupDev, gP2SupM4, gP2NewFI, gP2NewFIRetNil;
static atomic_uint gP2NewTS;            // descriptor newTemporalScalerWithDevice: calls
static atomic_uint gSkipPending, gSkipNoDr, gSkipSize, gSkipNoCb;
static atomic_ullong gBlitUs;
static atomic_uint gCbPresentFired;   // presents observed on the game command buffer's class
static atomic_uint gInPresent;        // re-entrancy guard (layer <-> cb hook chain)
static atomic_uint gInterpPending;    // an interpolated blit+present is in flight (cb completion handler)
static atomic_uint gCbCommitSeen;     // FI-armed game cbs found already committed at encode time
static atomic_uint gBlitN;            // blits that ran to completion (windowed blitAvg denominator)
static atomic_ullong gNdUs;           // cumulative nextDrawable wait µs (drawable-pool probe)
static atomic_uint gNdN;              // nextDrawable calls sampled
static atomic_int gBlitMode;          // 0=legacy sync wait ("wait"), 1=async present (default; the fix)
static dispatch_source_t gStatsTimer; // static retention: ARC releases a local source when the
                                      // constructor returns and GCD keeps no reference of its own,
                                      // so a local timer never fires (observed: zero stats lines
                                      // in every syslog capture, on2/on3/on4)

// Saved original IMPs
static IMP gEncOrig, gResetOrig, gPresentOrig, gPresentMinOrig,
          gSupDevOrig, gSupM4Orig, gNewFIOrig, gNewTSOrig;
static IMP gCbPresentOrig, gCbPresentAtOrig, gCbPresentMinOrig, gNextDrawableOrig;
static BOOL gCbHookDone;              // cmbuffer class hooks already installed
static id gGameLayer;                 // the game's CAMetalLayer (captured via nextDrawable)
static void MfxPresentCommon(id layer, id drawable);  // fwd: cb hooks below call it
static void MfxInterpBlit(id layer, float interval, id<MTLCommandBuffer> cb);  // fwd: called from FIProduce

// P4 (Metal 4 MetalFX variant probes, observation only): per-symbol creation
// counters for the four Metal 4 descriptor factories, the +supportsMetal4FX:
// observation on the descriptor classes beyond FrameInterpolator, and the
// encodeToCommandBuffer: observation hooks on the concrete classes of the
// MTL4 FX objects the app creates. The shim itself creates no MTL4 objects;
// gSelfMaking still guards the counting so a self-made object could never be
// logged as an app call.
static atomic_uint gP4NewFI4, gP4NewTS4, gP4NewTDS4, gP4NewSS4;
static atomic_uint gP4SupM4;   // supportsMetal4FX: on the non-FD descriptor classes
static atomic_uint gP4EncN;    // encodeToCommandBuffer: observations on MTL4 FX classes
static IMP gNewFI4Orig, gNewTS4Orig, gNewTDS4Orig, gNewSS4Orig;
static id   gP4FXLast;         // last-seen Metal 4 FX object (retained, like gScaler)
#define MFX_P4_ENC_HOOK_MAX 8
static Class gP4EncHookCls[MFX_P4_ENC_HOOK_MAX];   // Method owner classes hooked
static IMP   gP4EncHookOrig[MFX_P4_ENC_HOOK_MAX];  // each owner's original IMP
static int   gP4EncHookN;
static BOOL  gP4EncTableFullLogged;
// Per-class +supportsMetal4FX: originals: one slot per hooked owner class.
// A single shared slot would let a later descriptor's original override an
// earlier one's, sending earlier classes to the wrong implementation.
#define MFX_P4_SUP_HOOK_MAX 4
static Class gP4SupHookCls[MFX_P4_SUP_HOOK_MAX];
static IMP   gP4SupHookOrig[MFX_P4_SUP_HOOK_MAX];
static int   gP4SupHookN;

// P3 (Metal 3 spatial scaler observation): the single-colon factory
// -[MTLFXSpatialScalerDescriptor newSpatialScalerWithDevice:] counter, the
// encodeToCommandBuffer: observation counter on the concrete classes of the
// scalers it returns, and the bounded owner table for those encode hooks
// (owner class + that Method's original IMP). gSelfMaking guards the
// factory counting so a shim-internal creation could never be logged as an
// app call (the shim creates no spatial scalers).
static atomic_uint gP3NewSS;   // newSpatialScalerWithDevice: calls
static atomic_uint gP3EncN;    // encodeToCommandBuffer: observations on P3 classes
static IMP gNewSS3Orig;        // stored original of the P3 factory method
#define MFX_P3_ENC_HOOK_MAX 8
static Class gP3EncHookCls[MFX_P3_ENC_HOOK_MAX];   // Method owner classes hooked
static IMP   gP3EncHookOrig[MFX_P3_ENC_HOOK_MAX];  // each owner's original IMP
static int   gP3EncHookN;
static BOOL  gP3EncTableFullLogged;

// ---------------------------------------------------------------------------
// Switch files
// ---------------------------------------------------------------------------
// Candidate paths for one switch file name: the app's Documents/, the data
// container's Library/Application Support/ itself, and every subdirectory of
// it (enumerated at runtime with NSFileManager, so no game directory name is
// ever hardcoded). First candidate readable as a UTF-8 string wins.
static NSArray<NSString *> *MfxSwitchCandidates(NSString *fileName) {
    NSString *home = NSHomeDirectory();
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    [out addObject:[home stringByAppendingPathComponent:[@"Documents/" stringByAppendingPathComponent:fileName]]];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *appSupport = [home stringByAppendingPathComponent:@"Library/Application Support"];
    NSString *rootFile = [appSupport stringByAppendingPathComponent:fileName];
    if ([fm fileExistsAtPath:rootFile]) [out addObject:rootFile];
    for (NSString *e in [fm contentsOfDirectoryAtPath:appSupport error:nil]) {
        if ([e hasPrefix:@"."]) continue;
        NSString *sub = [appSupport stringByAppendingPathComponent:
                         [e stringByAppendingPathComponent:fileName]];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:sub isDirectory:&isDir] && !isDir) [out addObject:sub];
    }
    return out;
}

// Returns 1=ON, 0=OFF, -1=no file. Fills *path with the first existing candidate.
static int MfxReadSwitch(NSString **path) {
    for (NSString *p in MfxSwitchCandidates(@"mfxfi.txt")) {
        NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (!s) continue;
        if (path) *path = p;
        NSString *t = [[s stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
        return ([t isEqualToString:@"1"] || [t isEqualToString:@"on"] ||
                [t isEqualToString:@"true"] || [t isEqualToString:@"yes"]) ? 1 : 0;
    }
    return -1;
}

// Blit-mode switch file mfxblit.txt (same directories as mfxfi.txt, hot-reloaded
// with the stats tick): "wait"/"0"/"sync"/"legacy" -> 0 = legacy blocking path
// (kept for A/B in one session), anything else (incl. no file) -> 1 = async
// present from the blit's own completion handler (the fix). Returns 0/1.
static int MfxReadBlitMode(void) {
    for (NSString *p in MfxSwitchCandidates(@"mfxblit.txt")) {
        NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (!s) continue;
        NSString *t = [[s stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
        return ([t isEqualToString:@"wait"] || [t isEqualToString:@"0"] ||
                [t isEqualToString:@"sync"] || [t isEqualToString:@"legacy"]) ? 0 : 1;
    }
    return 1;  // no file: async (the fix) by default
}

static NSString *MfxStateString(void) {
    if (gSwitchOn) {
        if (gFiDead) return @"on-but-FI-create-failed";
        return gFI ? @"on-armed" : @"on-awaiting-first-present";
    }
    int r = MfxReadSwitch(NULL);
    return r < 0 ? @"off-no-switch-file" : @"off-switch-content";
}

// ---------------------------------------------------------------------------
// P1: periodic input probe of the game's temporal scaler
// ---------------------------------------------------------------------------
static void MfxP1Log(unsigned long n) {
    id s = gScaler;
    if (!s) return;
    id<MfxScaler> sc = s;
    id mask = nil;
    if ([sc respondsToSelector:@selector(reactiveMaskTexture)]) mask = [sc reactiveMaskTexture];
    MfxLog(@"P1 enc#%lu scaler=%@ in=%lulx%lu out=%lulx%lu outTex=[%@] motion=[%@] depth=[%@] mask=[%@] "
            @"depthReversed=%d mvScale=(%.3f,%.3f)",
            n, NSStringFromClass([s class]),
            (unsigned long)sc.inputWidth, (unsigned long)sc.inputHeight,
            (unsigned long)sc.outputWidth, (unsigned long)sc.outputHeight,
            MfxTexInfo([sc respondsToSelector:@selector(outputTexture)] ? [sc outputTexture] : nil),
            MfxTexInfo([sc respondsToSelector:@selector(motionTexture)] ? [sc motionTexture] : nil),
            MfxTexInfo([sc respondsToSelector:@selector(depthTexture)] ? [sc depthTexture] : nil),
            MfxTexInfo(mask),
            [sc respondsToSelector:@selector(isDepthReversed)] ? (int)[sc isDepthReversed] : -1,
            [sc respondsToSelector:@selector(motionVectorScaleX)] ? [sc motionVectorScaleX] : 0.0f,
            [sc respondsToSelector:@selector(motionVectorScaleY)] ? [sc motionVectorScaleY] : 0.0f);
}

// ---------------------------------------------------------------------------
// FI creation (lazy; first real present, so we know the layer's pixel format)
// ---------------------------------------------------------------------------
static void MfxFIteardown(void) {
    gFI = nil;
    gFiTex = nil;
    gLastGameCb = nil;
    gPrevA = gPrevB = nil;
}

static void MfxFIEnsure(id layer) {
    if (gFiDead || gFI) return;
    if (!gSwitchOn) return;
    id s = gScaler;
    if (!s || !gDevice || !gQueue) return;
    id<MfxScaler> sc = s;
    NSUInteger outW = sc.outputWidth, outH = sc.outputHeight;
    if (outW == 0 || outH == 0) return;  // not configured yet

    Class descCls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
    if (!descCls) {
        MfxLog(@"FI create FAILED: MTLFXFrameInterpolatorDescriptor class missing");
        gFiDead = YES;
        return;
    }
    // Presentation format wins for our output texture: the interpolated frame is
    // blitted straight into a pooled drawable, so it must match the layer format.
    MTLPixelFormat outFmt = (MTLPixelFormat)sc.outputTextureFormat;
    @try {
        MTLPixelFormat lf = [(id)layer pixelFormat];
        if (lf != 0) outFmt = lf;  // 0 == MTLPixelFormatInvalid
    } @catch (__unused NSException *e) {}

    id desc = [[descCls alloc] init];
    id<MfxFIDescriptor> d = desc;
    [d setColorTextureFormat:(MTLPixelFormat)sc.outputTextureFormat];  // color in = scaler output
    [d setOutputTextureFormat:outFmt];
    [d setDepthTextureFormat:(MTLPixelFormat)sc.depthTextureFormat];
    [d setMotionTextureFormat:(MTLPixelFormat)sc.motionTextureFormat];
    id<MTLTexture> mt = [sc respondsToSelector:@selector(motionTexture)] ? [sc motionTexture] : nil;
    id<MTLTexture> dt = [sc respondsToSelector:@selector(depthTexture)] ? [sc depthTexture] : nil;
    NSUInteger inW = mt ? (NSUInteger)mt.width : (dt ? (NSUInteger)dt.width : (NSUInteger)sc.inputWidth);
    NSUInteger inH = mt ? (NSUInteger)mt.height : (dt ? (NSUInteger)dt.height : (NSUInteger)sc.inputHeight);
    if (inW == 0 || inH == 0) { inW = outW; inH = outH; }
    [d setInputWidth:inW];
    [d setInputHeight:inH];
    [d setOutputWidth:outW];
    [d setOutputHeight:outH];
    [d setRequiresPrevColorTexture:NO];  // preferred: interpolator keeps its own history

    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    gSelfMaking = YES;
    id fi = nil;
    NSString *path = nil;
    @try {
        [d setScaler:s];  // hand the game's temporal scaler to the interpolator
    } @catch (NSException *e) {
        MfxLog(@"descriptor.scaler assignment raised: %@", e.reason);
    }
    fi = [d newFrameInterpolatorWithDevice:gDevice];
    if (fi) {
        path = @"scaler-handoff";
    } else {
        MfxLog(@"FI attempt 1 (descriptor.scaler=game scaler, requiresPrevColorTexture=NO) returned nil;"
                " retrying without scaler (per-frame motion/depth + own prev-color copies)");
        [d setScaler:nil];
        fi = [d newFrameInterpolatorWithDevice:gDevice];
        if (fi) path = @"no-scaler-fallback";
    }
    gSelfMaking = NO;

    if (!fi) {
        MfxLog(@"FI create FAILED both attempts; interpolated frames stay OFF this session"
                " (P1/P2 and real rendering unaffected)");
        gFiDead = YES;
        return;
    }
    gFI = fi;
    id<MfxFI> fip = fi;

    MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    if ([fip respondsToSelector:@selector(outputTextureUsage)]) {
        @try {
            NSUInteger u = [fip outputTextureUsage];
            if (u & 0x7) usage = u;
        } @catch (__unused NSException *e) {}
    }
    MTLTextureDescriptor *td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:outFmt width:outW height:outH mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    gFiTex = [gDevice newTextureWithDescriptor:td];
    if (!gFiTex) {
        MfxLog(@"FI output texture allocation failed (%lulx%lu fmt=%ld)",
                (unsigned long)outW, (unsigned long)outH, (long)outFmt);
        gFI = nil;
        gFiDead = YES;
        return;
    }
    gFiW = outW;
    gFiH = outH;
    gFiTFmt = outFmt;
    gWantPrevCopy = (path.length > 0 && ![path isEqualToString:@"scaler-handoff"]);
    gPendingReset = YES;
    MfxLog(@"FI ARMED path=%@ in=%lulx%lu out=%lulx%lu colorFmt=%ld outFmt=%ld prevCopy=%@ "
            @"camera=unset(motion-vector-driven) compileMs=%.1f",
            path, (unsigned long)inW, (unsigned long)inH, (unsigned long)outW, (unsigned long)outH,
            (long)(MTLPixelFormat)sc.outputTextureFormat, (long)outFmt,
            gWantPrevCopy ? @"YES" : @"NO", (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
}

// ---------------------------------------------------------------------------
// FI per-frame production: encoded into the GAME's command buffer, right after
// the scaler's own encode, so GPU ordering vs the color input is guaranteed.
// ---------------------------------------------------------------------------
static void MfxFIProduce(id<MTLCommandBuffer> gameCb) {
    if (!gSwitchOn || gFiDead || !gFI || !gFiTex || !gQueue || !gameCb) return;
    id s = gScaler;
    if (!s) return;
    id<MfxScaler> sc = s;
    id<MTLTexture> color = [sc respondsToSelector:@selector(outputTexture)] ? [sc outputTexture] : nil;
    if (!color) return;

    id<MfxFI> fi = gFI;
    [fi setColorTexture:color];
    if (gWantPrevCopy) {
        // Fallback path: keep our own previous-color ping-pong copies.
        if (!gPrevA) {
            MTLTextureDescriptor *pd =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(MTLPixelFormat)color.pixelFormat
                                                                  width:(NSUInteger)color.width
                                                                 height:(NSUInteger)color.height
                                                              mipmapped:NO];
            pd.storageMode = MTLStorageModePrivate;
            pd.usage = MTLTextureUsageShaderRead;
            gPrevA = [gDevice newTextureWithDescriptor:pd];
            gPrevB = [gDevice newTextureWithDescriptor:pd];
        }
        if (gPrevA && gPrevB) {
            id<MTLTexture> prev = gPrevTurn ? gPrevB : gPrevA;
            [fi setPrevColorTexture:prev];
        }
    }
    id<MTLTexture> mt = [sc respondsToSelector:@selector(motionTexture)] ? [sc motionTexture] : nil;
    id<MTLTexture> dt = [sc respondsToSelector:@selector(depthTexture)] ? [sc depthTexture] : nil;
    if (mt) [fi setMotionTexture:mt];
    if (dt) [fi setDepthTexture:dt];
    if ([sc respondsToSelector:@selector(motionVectorScaleX)]) [fi setMotionVectorScaleX:[sc motionVectorScaleX]];
    if ([sc respondsToSelector:@selector(motionVectorScaleY)]) [fi setMotionVectorScaleY:[sc motionVectorScaleY]];
    float dtSec = gLastEncT > 0 ? (float)(CFAbsoluteTimeGetCurrent() - gLastEncT) : 1.0f / 30.0f;
    if (dtSec < 0.004f) dtSec = 0.004f;
    if (dtSec > 0.25f) dtSec = 0.25f;
    [fi setDeltaTime:dtSec];
    [fi setAspectRatio:gFiH ? (float)gFiW / (float)gFiH : 1.0f];
    [fi setShouldResetHistory:gPendingReset ? YES : NO];
    gPendingReset = NO;
    [fi setOutputTexture:gFiTex];
    [fi encodeToCommandBuffer:gameCb];
    gLastGameCb = gameCb;
    gLastEncT = CFAbsoluteTimeGetCurrent();

    // Schedule the interpolated blit+present from THIS game cb's completion
    // handler. The handler must be attached before the game COMMITS the buffer:
    // Metal asserts "Completed handler provided after commit call" only once the
    // buffer has been committed (that assertion is what took the game down when
    // the attach used to happen at present time, by which point this very buffer
    // had already been committed). Enqueued is still legal to attach to, so the
    // guard admits anything below Committed. Only attach when nothing is in
    // flight: MfxInterpBlit clears gInterpPending in its @finally, so dropping
    // the extras costs nothing and keeps exactly one interpolated frame in flight.
    if (!atomic_load(&gInterpPending)) {
        @try {
            if (gameCb.status < MTLCommandBufferStatusCommitted) {
                atomic_store(&gInterpPending, 1u);
                [gameCb addCompletedHandler:^(id<MTLCommandBuffer> c) {
                    MfxInterpBlit(gGameLayer, gPresentInterval, c);
                }];
            } else {
                unsigned n = atomic_fetch_add(&gCbCommitSeen, 1) + 1;
                if (n <= 3) MfxLog(@"skip FI attach: game cb status=%ld at encode (>= committed)",
                                    (long)gameCb.status);
            }
        } @catch (NSException *e) {
            MfxLog(@"FI attach error (interpolation disabled): %@", e.reason);
            gFiDead = YES;
        }
    } else {
        unsigned n = atomic_fetch_add(&gSkipPending, 1) + 1;
        if (n <= 3) MfxLog(@"skip FI attach: interp blit in flight (pending)");
    }

    if (gWantPrevCopy && gPrevA && gPrevB) {
        // Copy this frame's color into the other ping-pong slot, ordered after the
        // FI encode (same queue). Next frame uses it as prevColorTexture.
        id<MTLTexture> dst = gPrevTurn ? gPrevA : gPrevB;
        id<MTLCommandBuffer> pcb = [gQueue commandBuffer];
        if (pcb) {
            id<MTLBlitCommandEncoder> b = [pcb blitCommandEncoder];
            [b copyFromTexture:color sourceSlice:0 sourceLevel:0
                  sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake((NSUInteger)color.width, (NSUInteger)color.height, 1)
                     toTexture:dst destinationSlice:0 destinationLevel:0
              destinationOrigin:MTLOriginMake(0, 0, 0)];
            [b endEncoding];
            [pcb commit];
        }
        gPrevTurn = !gPrevTurn;
    }
}

// ---------------------------------------------------------------------------
// Hooks
// ---------------------------------------------------------------------------

// Capture the app's CAMetalLayer: when the engine presents via the command
// buffer there is no layer argument, but interpolation needs the layer for
// nextDrawable/pixelFormat. AppKit_Stats already swizzles nextDrawable;
// method_setImplementation chains, so both run.
static id MfxNextDrawable(id self, SEL _cmd) {
    if (!gGameLayer) {
        gGameLayer = self;
        MfxLog(@"game CAMetalLayer captured via nextDrawable: %@", self);
    }
    return ((id (*)(id, SEL))gNextDrawableOrig)(self, _cmd);
}

// Present boundary on the game's command buffer class (discovered from the
// first game cb). Past runs logged zero "SHIM pacing" lines => the cmbuffer
// afterMinimumDuration: variant is never called; a plain/atTime presentDrawable:
// on the cb class is the remaining unhooked candidate. First firings are logged
// so an OFF run proves which path the engine actually takes.
static void MfxCbPresentLog(id cb, id drawable, const char *which) {
    unsigned n = atomic_fetch_add(&gCbPresentFired, 1) + 1;
    if (n <= 3) MfxLog(@"cmbuffer present #%u via %s: cb=%@ drawable=%@", n, which, cb, drawable);
}
static void MfxCbPresent(id self, SEL _cmd, id drawable) {
    ((void (*)(id, SEL, id))gCbPresentOrig)(self, _cmd, drawable);
    MfxCbPresentLog(self, drawable, "presentDrawable:");
    if (gGameLayer) MfxPresentCommon(gGameLayer, drawable);
}
static void MfxCbPresentAt(id self, SEL _cmd, id drawable, uint64_t t) {
    ((void (*)(id, SEL, id, uint64_t))gCbPresentAtOrig)(self, _cmd, drawable, t);
    MfxCbPresentLog(self, drawable, "presentDrawable:atTime:");
    if (gGameLayer) MfxPresentCommon(gGameLayer, drawable);
}
static void MfxCbPresentMin(id self, SEL _cmd, id drawable, CFTimeInterval d) {
    ((void (*)(id, SEL, id, CFTimeInterval))gCbPresentMinOrig)(self, _cmd, drawable, d);
    MfxCbPresentLog(self, drawable, "presentDrawable:afterMinimumDuration:");
    if (gGameLayer) MfxPresentCommon(gGameLayer, drawable);
}
static void MfxHookCbClass(id cb) {
    if (gCbHookDone || !cb) return;
    gCbHookDone = YES;
    Class c = object_getClass(cb);
    if (!c) return;
    MfxLog(@"game command buffer concrete class: %@", NSStringFromClass(c));
    SEL atSel = NSSelectorFromString(@"presentDrawable:atTime:");
    SEL minSel = NSSelectorFromString(@"presentDrawable:afterMinimumDuration:");
    Method m;
    if ((m = class_getInstanceMethod(c, @selector(presentDrawable:))))
        gCbPresentOrig = method_setImplementation(m, (IMP)MfxCbPresent);
    if ((m = class_getInstanceMethod(c, atSel)))
        gCbPresentAtOrig = method_setImplementation(m, (IMP)MfxCbPresentAt);
    if ((m = class_getInstanceMethod(c, minSel)))
        gCbPresentMinOrig = method_setImplementation(m, (IMP)MfxCbPresentMin);
    MfxLog(@"cmbuffer present hooks: plain=%@ atTime=%@ minDur=%@",
            gCbPresentOrig ? @"Y" : @"n", gCbPresentAtOrig ? @"Y" : @"n", gCbPresentMinOrig ? @"Y" : @"n");
}

// P1 + FI trigger: the game's temporal scaler encode.
static void MfxEncode(id self, SEL _cmd, id<MTLCommandBuffer> cb) {
    ((void (*)(id, SEL, id<MTLCommandBuffer>))gEncOrig)(self, _cmd, cb);
    unsigned long n = atomic_fetch_add(&gEncCalls, 1) + 1;
    if (gScaler != self) {
        gScaler = self;
        MfxLog(@"temporal scaler instance now tracked: %@ (P1 will log every 60 encodes)",
                NSStringFromClass([self class]));
        if (gFI) MfxFIteardown();  // new scaler => new textures/dimensions
    }
    if (!gDevice && cb) {
        gDevice = cb.device;
        if (gDevice) {
            gQueue = [gDevice newCommandQueue];
            MfxLog(@"game Metal device: %@; our command queue ready=%@",
                    [gDevice name] ?: @"?", gQueue ? @"YES" : @"NO");
        }
    }
    MfxHookCbClass(cb);
    if ((n % 60) == 1) MfxP1Log(n);
    if (gSwitchOn && gQueue) MfxFIProduce(cb);
}

// Scene-cut reset mirror: when the game resets the scaler's history, reset ours.
static void MfxSetReset(id self, SEL _cmd, BOOL reset) {
    ((void (*)(id, SEL, BOOL))gResetOrig)(self, _cmd, reset);
    if (reset) gPendingReset = YES;
}

// P2 hooks on the frame-interpolator descriptor (expected: game never calls these).
static BOOL MfxSupportsDevice(id cls, SEL _cmd, id<MTLDevice> device) {
    unsigned n = atomic_fetch_add(&gP2SupDev, 1) + 1;
    if (n <= 3) MfxLog(@"P2 +[MTLFXFrameInterpolatorDescriptor supportsDevice:] call #%u (device=%@)",
                        n, [device name] ?: @"?");
    BOOL r = ((BOOL (*)(id, SEL, id))gSupDevOrig)(cls, _cmd, device);
    if (n <= 3) MfxLog(@"P2 supportsDevice: #%u -> %d", n, (int)r);
    return r;
}
static BOOL MfxSupportsM4(id cls, SEL _cmd, id<MTLDevice> device) {
    unsigned n = atomic_fetch_add(&gP2SupM4, 1) + 1;
    if (n <= 3) MfxLog(@"P2 +[MTLFXFrameInterpolatorDescriptor supportsMetal4FX:] call #%u", n);
    BOOL r = ((BOOL (*)(id, SEL, id))gSupM4Orig)(cls, _cmd, device);
    if (n <= 3) MfxLog(@"P2 supportsMetal4FX: #%u -> %d", n, (int)r);
    return r;
}
static id MfxNewFI(id self, SEL _cmd, id<MTLDevice> device) {
    if (!gSelfMaking) {
        unsigned n = atomic_fetch_add(&gP2NewFI, 1) + 1;
        MfxLog(@"P2 -[MTLFXFrameInterpolatorDescriptor newFrameInterpolatorWithDevice:] "
                "game call #%u (expected 0; our own creation is flagged)", n);
    }
    id fi = ((id (*)(id, SEL, id))gNewFIOrig)(self, _cmd, device);
    if (!gSelfMaking) {
        if (!fi) atomic_fetch_add(&gP2NewFIRetNil, 1);
        MfxLog(@"P2 newFrameInterpolatorWithDevice: -> %@", fi ? @"non-nil" : @"nil");
    }
    return fi;
}

// P1 capture: MTLFXTemporalScaler is a @protocol, so NSClassFromString on it is
// always nil and class_getInstanceMethod can never find encodeToCommandBuffer:.
// The concrete scaler class is only knowable once the descriptor factory
// returns an instance. Hook -[MTLFXTemporalScalerDescriptor newTemporalScalerWithDevice:],
// keep the returned instance in gScaler, then swizzle encodeToCommandBuffer:/setReset:
// on its concrete class (object_getClass) so P1 probes and FI input wiring fire.
static id MfxNewTemporalScaler(id self, SEL _cmd, id<MTLDevice> device) {
    id scaler = ((id (*)(id, SEL, id<MTLDevice>))gNewTSOrig)(self, _cmd, device);
    unsigned n = atomic_fetch_add(&gP2NewTS, 1) + 1;
    if (n <= 3) MfxLog(@"P1 -[MTLFXTemporalScalerDescriptor newTemporalScalerWithDevice:] call #%u -> %@",
                        n, scaler ? @"non-nil" : @"nil");
    if (n <= 3) MfxLogTemporalDescriptor(self, n);  // creation-time config; observation only
    if (scaler) {
        gScaler = scaler;  // latest instance wins (render-thread owned; game keeps it alive)
        Class tsCls = object_getClass(scaler);
        if (tsCls && !gEncOrig) {
            Method me = class_getInstanceMethod(tsCls, @selector(encodeToCommandBuffer:));
            if (me) gEncOrig = method_setImplementation(me, (IMP)MfxEncode);
            Method mr = class_getInstanceMethod(tsCls, NSSelectorFromString(@"setReset:"));
            if (mr) gResetOrig = method_setImplementation(mr, (IMP)MfxSetReset);
            MfxLog(@"P1 hooks installed on scaler concrete class %@ (encode=%@ setReset=%@)",
                    NSStringFromClass(tsCls), gEncOrig ? @"Y" : @"n", gResetOrig ? @"Y" : @"n");
        }
    }
    return scaler;
}

// ---------------------------------------------------------------------------
// P4: Metal 4 MetalFX variant probes (observation only)
//
// The Metal 4 descriptor factories take a device + compiler and return the
// MTL4 FX object. Every hook below calls the stored original IMP first,
// returns its result untouched, counts the call with a per-symbol atomic
// counter and logs only the first 3 calls (P4 log style). When a factory
// returns a non-nil object it is recorded as a Metal 4 FX object and its
// concrete class (object_getClass) gets an observation-only
// encodeToCommandBuffer: hook: original IMP called, counted, first 3 calls
// logged. Nothing here feeds frame interpolation or generation - the MTL4
// encode path stays unwired on purpose (known gap); a missing class or method
// skips safely (never class_addMethod, no new framework dependency: every
// selector is resolved from a string at runtime).
// ---------------------------------------------------------------------------

// Stored original encodeToCommandBuffer: IMPs per hooked owner class (the
// class whose Method was patched - possibly a superclass of the instance
// classes seen so far). Lookup walks the superclass chain, so any instance
// whose method resolves to a hooked owner - including siblings sharing it -
// reaches that owner's original IMP.
static IMP MfxP4FindOrig(Class c) {
    for (Class k = c; k; k = class_getSuperclass(k)) {
        for (int i = 0; i < gP4EncHookN; i++) {
            if (gP4EncHookCls[i] == k) return gP4EncHookOrig[i];
        }
    }
    return 0;
}

// The class in c's chain that defines sel: class_getInstanceMethod returns the
// defining class's Method for every class from c up to the definer, so the
// highest class whose lookup still returns that same Method is the owner.
// method_setImplementation patches that Method, so installs and table entries
// must name the owner: sibling classes sharing it resolve the original IMP
// through the owner instead of the lookup failing.
static Class MfxP4MethodOwner(Class c, SEL sel) {
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return 0;
    Class owner = 0;
    for (Class k = c; k; k = class_getSuperclass(k)) {
        if (class_getInstanceMethod(k, sel) == m) owner = k;
        else break;
    }
    return owner;
}

// Same owner resolution for class methods (+supportsMetal4FX:).
static Class MfxP4ClassMethodOwner(Class c, SEL sel) {
    Method m = class_getClassMethod(c, sel);
    if (!m) return 0;
    Class owner = 0;
    for (Class k = c; k; k = class_getSuperclass(k)) {
        if (class_getClassMethod(k, sel) == m) owner = k;
        else break;
    }
    return owner;
}

// Per-class original +supportsMetal4FX: IMP lookup (walks the superclass
// chain, so a receiver whose Method is owned by a shared ancestor finds it).
static IMP MfxP4FindSupOrig(Class c) {
    for (Class k = c; k; k = class_getSuperclass(k)) {
        for (int i = 0; i < gP4SupHookN; i++) {
            if (gP4SupHookCls[i] == k) return gP4SupHookOrig[i];
        }
    }
    return 0;
}

// Observation-only encode hook on the concrete class of an MTL4 FX object:
// call the original IMP, count, log the first 3 calls. No FI on this path.
static void MfxP4Encode(id self, SEL _cmd, id<MTLCommandBuffer> cb) {
    IMP orig = MfxP4FindOrig(object_getClass(self));
    if (orig) ((void (*)(id, SEL, id<MTLCommandBuffer>))orig)(self, _cmd, cb);
    unsigned n = atomic_fetch_add(&gP4EncN, 1) + 1;
    if (n <= 3) MfxLog(@"P4 encode %@ call #%u (observation only; M4 FI path not implemented)",
                       NSStringFromClass([self class]), n);
}

// Record a non-nil Metal 4 FX object and make sure the encodeToCommandBuffer:
// observation hook is installed for it. The Method found by class lookup can
// belong to a superclass (an inherited method): method_setImplementation then
// patches the owner's Method, affecting every sibling sharing it. So the
// install path resolves the owner (the highest class in the leaf's chain for
// which the lookup still returns the same Method), installs through it and
// registers owner + original IMP; the encode hook then reaches that original
// for any instance whose chain contains the owner. Owners already hooked (or
// carrying one of our hooks) are skipped; a class without the method skips
// safely; the table-full behaviour is unchanged.
static void MfxP4RecordFX(id fx) {
    if (!fx) return;
    gP4FXLast = fx;
    Class c = object_getClass(fx);
    if (!c) return;
    SEL encSel = NSSelectorFromString(@"encodeToCommandBuffer:");
    Method m = class_getInstanceMethod(c, encSel);
    if (!m) {
        MfxLog(@"P4 encode hook skipped: %@ has no encodeToCommandBuffer:", NSStringFromClass(c));
        return;
    }
    Class owner = MfxP4MethodOwner(c, encSel);
    if (!owner) owner = c;  // defensive: the lookup found m, so a definer exists
    for (int i = 0; i < gP4EncHookN; i++) {
        if (gP4EncHookCls[i] == owner) return;  // owner already hooked
    }
    if (gP4EncHookN >= MFX_P4_ENC_HOOK_MAX) {
        if (!gP4EncTableFullLogged) {
            gP4EncTableFullLogged = YES;
            MfxLog(@"P4 encode hook table full (%d classes); further MTL4 FX classes not hooked",
                    MFX_P4_ENC_HOOK_MAX);
        }
        return;
    }
    IMP cur = method_getImplementation(m);
    if (cur == (IMP)MfxP4Encode) return;  // inherited from an already-hooked ancestor
    gP4EncHookCls[gP4EncHookN] = owner;
    gP4EncHookOrig[gP4EncHookN] = cur;
    gP4EncHookN++;
    method_setImplementation(m, (IMP)MfxP4Encode);
    MfxLog(@"P4 encode hook installed on %@ (owner=%@; observation only)",
            NSStringFromClass(c), NSStringFromClass(owner));
}

// Metal 4 factory hooks (device + compiler). Each calls the stored original
// IMP, returns its result untouched, counts (first 3 logged) and records a
// non-nil result. Counting honours gSelfMaking, so shim-internal creation
// could never be logged as an app call (the shim creates no MTL4 objects
// today; the guard keeps the semantics identical to MfxNewFI).
static id MfxNewFI4(id self, SEL _cmd, id<MTLDevice> device, id compiler) {
    id r = ((id (*)(id, SEL, id, id))gNewFI4Orig)(self, _cmd, device, compiler);
    if (!gSelfMaking) {
        unsigned n = atomic_fetch_add(&gP4NewFI4, 1) + 1;
        if (n <= 3) MfxLog(@"P4 -[MTLFXFrameInterpolatorDescriptor newFrameInterpolatorWithDevice:compiler:] "
                           "call #%u -> %@", n, r ? @"non-nil" : @"nil");
        MfxP4RecordFX(r);
    }
    return r;
}

static id MfxNewTS4(id self, SEL _cmd, id<MTLDevice> device, id compiler) {
    id r = ((id (*)(id, SEL, id, id))gNewTS4Orig)(self, _cmd, device, compiler);
    if (!gSelfMaking) {
        unsigned n = atomic_fetch_add(&gP4NewTS4, 1) + 1;
        if (n <= 3) MfxLog(@"P4 -[MTLFXTemporalScalerDescriptor newTemporalScalerWithDevice:compiler:] "
                           "call #%u -> %@", n, r ? @"non-nil" : @"nil");
        MfxP4RecordFX(r);
    }
    return r;
}

static id MfxNewTDS4(id self, SEL _cmd, id<MTLDevice> device, id compiler) {
    id r = ((id (*)(id, SEL, id, id))gNewTDS4Orig)(self, _cmd, device, compiler);
    if (!gSelfMaking) {
        unsigned n = atomic_fetch_add(&gP4NewTDS4, 1) + 1;
        if (n <= 3) MfxLog(@"P4 -[MTLFXTemporalDenoisedScalerDescriptor newTemporalDenoisedScalerWithDevice:compiler:] "
                           "call #%u -> %@", n, r ? @"non-nil" : @"nil");
        MfxP4RecordFX(r);
    }
    return r;
}

static id MfxNewSS4(id self, SEL _cmd, id<MTLDevice> device, id compiler) {
    id r = ((id (*)(id, SEL, id, id))gNewSS4Orig)(self, _cmd, device, compiler);
    if (!gSelfMaking) {
        unsigned n = atomic_fetch_add(&gP4NewSS4, 1) + 1;
        if (n <= 3) MfxLog(@"P4 -[MTLFXSpatialScalerDescriptor newSpatialScalerWithDevice:compiler:] "
                           "call #%u -> %@", n, r ? @"non-nil" : @"nil");
        MfxP4RecordFX(r);
    }
    return r;
}

// +supportsMetal4FX: observation for the descriptor classes beyond
// FrameInterpolator (whose MfxSupportsM4 hook above is untouched). Counts,
// logs the first 3 calls with the actual receiver class, calls the original
// IMP registered for the receiver's owner class and returns its result.
static BOOL MfxSupportsM4X(id cls, SEL _cmd, id<MTLDevice> device) {
    unsigned n = atomic_fetch_add(&gP4SupM4, 1) + 1;
    if (n <= 3) MfxLog(@"P4 +[%@ supportsMetal4FX:] call #%u", NSStringFromClass(cls), n);
    // The registry entry is added before the hook is installed, so the
    // receiver's chain always contains its owner; the fallback is
    // unreachable by construction and only guards against a guessed IMP.
    IMP orig = MfxP4FindSupOrig((Class)cls);
    BOOL r = orig ? ((BOOL (*)(id, SEL, id))orig)(cls, _cmd, device) : YES;
    if (n <= 3) MfxLog(@"P4 supportsMetal4FX: #%u -> %d", n, (int)r);
    return r;
}

// Install MfxSupportsM4X on cls's +supportsMetal4FX:. Returns 1 installed,
// 0 already observed (the Method already carries one of our hooks - a
// superclass Method shared with the FrameInterpolator descriptor or an
// earlier descriptor is already watched there; hooking it twice would
// double-count and chain IMPs), -1 method absent (safe skip). The registry
// entry names the Method's owner class and the original that Method carried:
// a later descriptor's install never overrides it (no single shared slot),
// and one of our own hooks is never stored as an original. Registry full:
// safe skip (0; three descriptors against a 4-slot table keeps this
// unreachable in practice).
static int MfxHookSupM4X(Class cls) {
    SEL sel = NSSelectorFromString(@"supportsMetal4FX:");
    Method m = class_getClassMethod(cls, sel);
    if (!m) return -1;
    IMP cur = method_getImplementation(m);
    if (cur == (IMP)MfxSupportsM4 || cur == (IMP)MfxSupportsM4X) return 0;
    Class owner = MfxP4ClassMethodOwner(cls, sel);
    if (!owner) owner = cls;  // defensive: the lookup found m, so a definer exists
    for (int i = 0; i < gP4SupHookN; i++) {
        if (gP4SupHookCls[i] == owner) return 0;  // owner already registered
    }
    if (gP4SupHookN >= MFX_P4_SUP_HOOK_MAX) return 0;
    gP4SupHookCls[gP4SupHookN] = owner;
    gP4SupHookOrig[gP4SupHookN] = cur;
    gP4SupHookN++;
    method_setImplementation(m, (IMP)MfxSupportsM4X);
    return 1;
}

// ---------------------------------------------------------------------------
// P3: Metal 3 spatial scaler factory + encode observation (observation only)
//
// The Metal 3 spatial factory -[MTLFXSpatialScalerDescriptor
// newSpatialScalerWithDevice:] returns the app's MTLFXSpatialScaler. The
// hook calls the stored original IMP, returns its result untouched, counts
// with a per-symbol atomic counter and logs the first 3 calls with the
// descriptor's creation-time configuration (P3 log style). A non-nil result
// gets an observation-only encodeToCommandBuffer: hook on its concrete
// class (object_getClass): original IMP called first, counted, first 3
// calls logged. The install is owner-aware (the Method found by class
// lookup can belong to a superclass; MfxP4MethodOwner resolves the definer
// and the table stores owner + that Method's original IMP) and never
// patches a Method that already carries one of our hooks (P1 MfxEncode,
// P4 MfxP4Encode or P3's own): such owners are skipped with a log line,
// never double-hooked or overridden. Nothing here feeds frame
// interpolation or generation: a missing class or method skips safely
// (never class_addMethod, no new framework dependency - every selector is
// resolved from a string at runtime), and the Metal 4 compiler: factory
// hooks above stay untouched.
// ---------------------------------------------------------------------------

// Per-class original encodeToCommandBuffer: IMP lookup for P3 hooks (walks
// the superclass chain, mirroring MfxP4FindOrig for the P4 table).
static IMP MfxP3FindOrig(Class c) {
    for (Class k = c; k; k = class_getSuperclass(k)) {
        for (int i = 0; i < gP3EncHookN; i++) {
            if (gP3EncHookCls[i] == k) return gP3EncHookOrig[i];
        }
    }
    return 0;
}

// Observation-only encode hook on the concrete class of an app-created
// Metal 3 spatial scaler: call the original IMP first (void semantics
// unchanged), count, log the first 3 calls. No FI on this path.
static void MfxP3Encode(id self, SEL _cmd, id<MTLCommandBuffer> cb) {
    IMP orig = MfxP3FindOrig(object_getClass(self));
    if (orig) ((void (*)(id, SEL, id<MTLCommandBuffer>))orig)(self, _cmd, cb);
    unsigned n = atomic_fetch_add(&gP3EncN, 1) + 1;
    if (n <= 3) MfxLog(@"P3 encode %@ call #%u (observation only)",
                       NSStringFromClass([self class]), n);
}

// Record a non-nil Metal 3 spatial scaler and make sure the
// encodeToCommandBuffer: observation hook is installed for it. Owners
// already hooked, owners whose Method already carries a P1/P4/P3 hook and
// classes without the method are skipped safely (logged); the table is
// bounded and a full table logs once.
static void MfxP3RecordScaler(id ss) {
    if (!ss) return;
    Class c = object_getClass(ss);
    if (!c) return;
    SEL encSel = NSSelectorFromString(@"encodeToCommandBuffer:");
    Method m = class_getInstanceMethod(c, encSel);
    if (!m) {
        MfxLog(@"P3 encode hook skipped: %@ has no encodeToCommandBuffer:", NSStringFromClass(c));
        return;
    }
    IMP cur = method_getImplementation(m);
    if (cur == (IMP)MfxEncode || cur == (IMP)MfxP4Encode || cur == (IMP)MfxP3Encode) {
        MfxLog(@"P3 encode hook skipped on %@: encodeToCommandBuffer: already carries an "
                "existing observation hook (P1/P4/P3); not double-hooked", NSStringFromClass(c));
        return;
    }
    Class owner = MfxP4MethodOwner(c, encSel);
    if (!owner) owner = c;  // defensive: the lookup found m, so a definer exists
    for (int i = 0; i < gP3EncHookN; i++) {
        if (gP3EncHookCls[i] == owner) return;  // owner already hooked
    }
    if (gP3EncHookN >= MFX_P3_ENC_HOOK_MAX) {
        if (!gP3EncTableFullLogged) {
            gP3EncTableFullLogged = YES;
            MfxLog(@"P3 encode hook table full (%d classes); further spatial scaler classes not hooked",
                    MFX_P3_ENC_HOOK_MAX);
        }
        return;
    }
    gP3EncHookCls[gP3EncHookN] = owner;
    gP3EncHookOrig[gP3EncHookN] = cur;
    gP3EncHookN++;
    method_setImplementation(m, (IMP)MfxP3Encode);
    MfxLog(@"P3 encode hook installed on %@ (owner=%@; observation only)",
            NSStringFromClass(c), NSStringFromClass(owner));
}

// Metal 3 spatial factory hook (single-colon newSpatialScalerWithDevice:).
// Calls the stored original IMP, returns its result untouched, counts
// (first 3 logged with the descriptor configuration) and records a non-nil
// result. Counting honours gSelfMaking, so shim-internal creation could
// never be logged as an app call (the shim creates no spatial scalers).
static id MfxNewSS3(id self, SEL _cmd, id<MTLDevice> device) {
    id r = ((id (*)(id, SEL, id<MTLDevice>))gNewSS3Orig)(self, _cmd, device);
    if (!gSelfMaking) {
        unsigned n = atomic_fetch_add(&gP3NewSS, 1) + 1;
        if (n <= 3) MfxLog(@"P3 -[MTLFXSpatialScalerDescriptor newSpatialScalerWithDevice:] "
                           "call #%u -> %@ desc[%@]",
                           n, r ? @"non-nil" : @"nil", MfxP3DescriptorConfig(self));
        MfxP3RecordScaler(r);
    }
    return r;
}

// Present one interpolated drawable between real frames: half of the measured
// real-present interval (capped at 33 ms). Shared by both blit modes below.
static void MfxPresentInterp(id layer, id nd, float interval) {
    SEL minSel = NSSelectorFromString(@"presentDrawable:afterMinimumDuration:");
    if (gPresentMinOrig && interval > 0.0f) {
        ((void (*)(id, SEL, id, CFTimeInterval))gPresentMinOrig)(layer, minSel, nd,
            (CFTimeInterval)MIN((double)interval / 2.0, 0.033));
    } else if (gPresentOrig) {
        ((void (*)(id, SEL, id))gPresentOrig)(layer, NSSelectorFromString(@"presentDrawable:"), nd);
    } else {
        ((void (*)(id, SEL, id))objc_msgSend)(layer, NSSelectorFromString(@"presentDrawable:"), nd);
    }
    atomic_fetch_add(&gInterpPresents, 1);
}

// Interpolated-frame blit+present. Runs on the game cb's completion-handler
// thread: gFiTex is only valid once the cb carrying the FI encoding has
// finished on the GPU. Racing it would tear; requiring "Completed at present
// time" would almost never fire (a committed cb is still executing when the
// game presents). One interpolated frame in flight at a time (gInterpPending).
//
// Two modes, selected by mfxblit.txt (hot-reloaded; default async):
//   wait  = legacy: commit + waitUntilCompleted ON the completion-handler
//           thread, then present. That thread is a Metal-owned queue; blocking
//           it 44-80 ms per blit stalls every other completion handler on the
//           queue (including the game's own).
//   async = commit the blit and present from the blit cb's OWN completion
//           handler; the handler thread returns immediately. gInterpPending
//           still keeps exactly one interpolated frame in flight, cleared by
//           the blit's completion handler (or by @finally if we never commit).
static void MfxInterpBlit(id layer, float interval, id<MTLCommandBuffer> cb) {
    BOOL async = (atomic_load(&gBlitMode) == 1);
    BOOL handedOff = NO;  // async + committed: the completion handler owns pending-clear
    @try {
        if (!gSwitchOn || gFiDead || !gFI || !gFiTex || !gQueue || !layer) return;
        if (cb && cb.status != MTLCommandBufferStatusCompleted) return;
        // Fresh pooled drawable for the interpolated frame (probe: pool wait).
        CFAbsoluteTime tn0 = CFAbsoluteTimeGetCurrent();
        id nd = ((id (*)(id, SEL))objc_msgSend)(layer, NSSelectorFromString(@"nextDrawable"));
        CFAbsoluteTime tn1 = CFAbsoluteTimeGetCurrent();
        atomic_fetch_add(&gNdUs, (unsigned long long)((tn1 - tn0) * 1e6));
        atomic_fetch_add(&gNdN, 1);
        if (!nd) { atomic_fetch_add(&gSkipNoDr, 1); return; }
        id<MTLTexture> nt = [nd respondsToSelector:@selector(texture)] ? [(id<MfxDrawable>)nd texture] : nil;
        if (!nt || (NSUInteger)nt.width != gFiW || (NSUInteger)nt.height != gFiH ||
            nt.pixelFormat != gFiTFmt) {
            unsigned n = atomic_fetch_add(&gSkipSize, 1) + 1;
            if (n <= 2 || !gFirstFmtMismatchLogged) {
                gFirstFmtMismatchLogged = YES;
                MfxLog(@"skip interpolated present: drawable tex [%@] vs FI output %lulx%lu fmt=%ld (layer=%@)",
                        MfxTexInfo(nt), (unsigned long)gFiW, (unsigned long)gFiH, (long)gFiTFmt,
                        [(id)layer respondsToSelector:@selector(pixelFormat)]
                            ? [NSString stringWithFormat:@"fmt=%ld", (long)[(id)layer pixelFormat]] : @"?");
            }
            return;
        }
        // Blit FI output -> drawable.
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        id<MTLCommandBuffer> bcb = [gQueue commandBuffer];
        if (!bcb) { atomic_fetch_add(&gSkipNoCb, 1); return; }
        id<MTLBlitCommandEncoder> b = [bcb blitCommandEncoder];
        [b copyFromTexture:gFiTex sourceSlice:0 sourceLevel:0
              sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake((NSUInteger)gFiTex.width, (NSUInteger)gFiTex.height, 1)
                 toTexture:nt destinationSlice:0 destinationLevel:0
          destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding];
        if (async) {
            // Attach BEFORE commit (Metal asserts otherwise), then commit and
            // return: the handler thread is never blocked on GPU work.
            [bcb addCompletedHandler:^(id<MTLCommandBuffer> bc) {
                CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
                atomic_fetch_add(&gBlitUs, (unsigned long long)((t1 - t0) * 1e6));
                atomic_fetch_add(&gBlitN, 1);
                @try {
                    MfxPresentInterp(layer, nd, interval);
                } @catch (NSException *e) {
                    MfxLog(@"interp present error: %@", e.reason);
                }
                atomic_store(&gInterpPending, 0u);
            }];
            [bcb commit];
            handedOff = YES;
        } else {
            [bcb commit];
            [bcb waitUntilCompleted];
            atomic_fetch_add(&gBlitUs, (unsigned long long)((CFAbsoluteTimeGetCurrent() - t0) * 1e6));
            atomic_fetch_add(&gBlitN, 1);
            MfxPresentInterp(layer, nd, interval);
        }
    } @catch (NSException *e) {
        MfxLog(@"interp blit error (interpolation disabled): %@", e.reason);
        gFiDead = YES;
    } @finally {
        if (!handedOff) atomic_store(&gInterpPending, 0u);
    }
}

// Interpolated-present core, run right after a real present.
static void MfxPresentCommonInner(id layer, id drawable) {
    atomic_fetch_add(&gRealPresents, 1);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    float interval = (gLastPresentT > 0) ? (float)(now - gLastPresentT) : 0.0f;
    gLastPresentT = now;
    gPresentInterval = interval;  // MfxInterpBlit reads this at cb-completion time
    if (!gSwitchOn || gFiDead || !gQueue) return;
    if (!gFI) { MfxFIEnsure(layer); return; }  // first present: build FI (layer format known)
    if (!gFiTex) return;

    // The completion handler is attached at encode time now (see MfxFIProduce),
    // because Metal asserts if one is added after commit. Here we only drain the
    // reference so a stale cb can never be re-armed from the present path.
    gLastGameCb = nil;
}

// Guarded entry: both hook families (CAMetalLayer and the cb class) funnel
// here; the guard stops a layer<->cb present chain from recursing, and the
// try/catch keeps any interpolation failure from taking the game down.
static void MfxPresentCommon(id layer, id drawable) {
    if (atomic_exchange(&gInPresent, 1u)) return;
    @try { MfxPresentCommonInner(layer, drawable); }
    @catch (NSException *e) { MfxLog(@"present hook error (interpolation disabled): %@", e.reason); gFiDead = YES; }
    atomic_store(&gInPresent, 0u);
}

static void MfxPresent(id layer, SEL _cmd, id drawable) {
    ((void (*)(id, SEL, id))gPresentOrig)(layer, _cmd, drawable);
    MfxPresentCommon(layer, drawable);
}
static void MfxPresentMin(id layer, SEL _cmd, id drawable, CFTimeInterval d) {
    ((void (*)(id, SEL, id, CFTimeInterval))gPresentMinOrig)(layer, _cmd, drawable, d);
    MfxPresentCommon(layer, drawable);
}

// ---------------------------------------------------------------------------
// Stats tick (every 2 s): counters + switch hot-reload
// ---------------------------------------------------------------------------
static void MfxStatsTick(void) {
    // Hot-reload the switch file so a pushed file toggles FI without reinstall.
    NSString *path = nil;
    int r = MfxReadSwitch(&path);
    BOOL now = (r == 1);
    if (now != gSwitchOn) {
        gSwitchOn = now;
        if (now) {
            gFiDead = NO;  // fresh attempt after an explicit re-enable
            MfxFIteardown();
        }
        MfxLog(@"switch changed: %@ -> %@ (path=%@)", gSwitchOn ? @"OFF" : @"ON",
                now ? @"ON" : @"OFF", path ?: @"(none)");
    }

    // Hot-reload the blit-mode switch (async default; "wait"/"0"/"sync"/"legacy"
    // reverts to the legacy blocking path without reinstall — A/B in one session).
    int mode = MfxReadBlitMode();
    if (mode != atomic_load(&gBlitMode)) {
        atomic_store(&gBlitMode, mode);
        MfxLog(@"blit mode changed: %@", mode ? @"async" : @"wait");
    }

    unsigned enc = atomic_load(&gEncCalls);
    unsigned real = atomic_load(&gRealPresents);
    unsigned interp = atomic_load(&gInterpPresents);
    unsigned blitN = atomic_load(&gBlitN);
    unsigned long long blitUs = atomic_load(&gBlitUs);
    unsigned ndN = atomic_load(&gNdN);
    double blitMs = blitN ? (double)blitUs / 1e3 / (double)blitN : 0.0;
    double ndMs = ndN ? (double)atomic_load(&gNdUs) / 1e3 / (double)ndN : 0.0;
    id s = gScaler;
    NSString *dims = @"-";
    if (s) {
        id<MfxScaler> sc = s;
        @try {
            dims = [NSString stringWithFormat:@"%lulx%lu->%lulx%lu",
                    (unsigned long)sc.inputWidth, (unsigned long)sc.inputHeight,
                    (unsigned long)sc.outputWidth, (unsigned long)sc.outputHeight];
        } @catch (__unused NSException *e) {}
    }
    MfxLog(@"stats real=%u cbp=%u interp=%u enc=%u skip(pend/nodr/size/nocb)=%u/%u/%u/%u "
            "p2(supDev/supM4/newFI/nilRet)=%u/%u/%u/%u cbCommitSkip=%u blitAvgMs=%.2f blitN=%u blitSumUs=%llu "
            "ndAvgMs=%.2f ndN=%u mode=%@ state=%@ scaler=%@ dims=%@ layer=%@",
            real, atomic_load(&gCbPresentFired), interp, enc,
            atomic_load(&gSkipPending), atomic_load(&gSkipNoDr), atomic_load(&gSkipSize), atomic_load(&gSkipNoCb),
            atomic_load(&gP2SupDev), atomic_load(&gP2SupM4), atomic_load(&gP2NewFI), atomic_load(&gP2NewFIRetNil),
            atomic_load(&gCbCommitSeen),
            blitMs, blitN, blitUs, ndMs, ndN,
            atomic_load(&gBlitMode) ? @"async" : @"wait",
            MfxStateString(), s ? NSStringFromClass([s class]) : @"none", dims,
            gGameLayer ? NSStringFromClass([gGameLayer class]) : @"none");
}

// ---------------------------------------------------------------------------
// Constructor
// ---------------------------------------------------------------------------
__attribute__((constructor)) static void MfxFiInit(void) {
    MfxLog(@"shim loaded (MetalFX overrides; P1 probes + P2 counts + P3 spatial probe + P4 MTL4 probes + FI in one build)");
    atomic_store(&gBlitMode, MfxReadBlitMode());
    // Fallback channel: fully-static NSLog (no dynamic args -> no iOS redaction)
    // lands in the dvt launch stderr stream even if os_log streaming misses this
    // dylib. Start/end markers prove the constructor ran and completed.
    SHIMLog(@"SHIM-MFX- constructor start");

    NSString *path = nil;
    int r = MfxReadSwitch(&path);
    gSwitchOn = (r == 1);
    MfxLog(@"switch=%@ (%s path=%@)", gSwitchOn ? @"ON" : @"OFF",
            r < 0 ? "no switch file; P1/P2 still log" : "file content decides", path ?: @"(none)");
    MfxLog(@"blit mode=%@ (mfxblit.txt; wait=legacy blocking path, async=fix)",
            atomic_load(&gBlitMode) ? @"async" : @"wait");

    // P2: frame-interpolator descriptor probes.
    Class fd = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
    if (fd) {
        Method m;
        if ((m = class_getClassMethod(fd, @selector(supportsDevice:))))
            gSupDevOrig = method_setImplementation(m, (IMP)MfxSupportsDevice);
        SEL m4sel = NSSelectorFromString(@"supportsMetal4FX:");
        if ((m = class_getClassMethod(fd, m4sel)))
            gSupM4Orig = method_setImplementation(m, (IMP)MfxSupportsM4);
        SEL nfsel = NSSelectorFromString(@"newFrameInterpolatorWithDevice:");
        if ((m = class_getInstanceMethod(fd, nfsel)))
            gNewFIOrig = method_setImplementation(m, (IMP)MfxNewFI);
        MfxLog(@"P2 hooks installed on MTLFXFrameInterpolatorDescriptor "
                "(supportsDevice=%@ supportsMetal4FX=%@ newFrameInterpolator=%@)",
                gSupDevOrig ? @"Y" : @"n", gSupM4Orig ? @"Y" : @"n", gNewFIOrig ? @"Y" : @"n");
    } else {
        MfxLog(@"MTLFXFrameInterpolatorDescriptor class not found; P2 disabled");
    }

    // P1 + FI: the game's temporal scaler. MTLFXTemporalScaler is a @protocol, so
    // NSClassFromString on it is always nil. Hook the descriptor's factory instead;
    // MfxNewTemporalScaler captures the concrete instance and installs the
    // encode/setReset hooks on its real class when the game creates its scaler.
    Class tsd = NSClassFromString(@"MTLFXTemporalScalerDescriptor");
    if (tsd) {
        Method mf = class_getInstanceMethod(tsd, NSSelectorFromString(@"newTemporalScalerWithDevice:"));
        if (mf) gNewTSOrig = method_setImplementation(mf, (IMP)MfxNewTemporalScaler);
        MfxLog(@"P1 descriptor factory hook installed (newTemporalScalerWithDevice=%@); "
                @"scaler encode/setReset hooks install on first instance",
                gNewTSOrig ? @"Y" : @"n");
    } else {
        MfxLog(@"MTLFXTemporalScalerDescriptor class not found; P1 disabled");
    }

    // P4: Metal 4 FX variant probes (observation only). The Metal 4 descriptor
    // factories take a device + compiler; hooks record the returned MTL4 FX
    // objects and watch their encode calls. Missing classes/methods skip
    // safely; nothing is added with class_addMethod and no framework is
    // linked (every selector is resolved from a string).
    Class p4fd = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
    if (p4fd) {
        Method m = class_getInstanceMethod(p4fd,
                        NSSelectorFromString(@"newFrameInterpolatorWithDevice:compiler:"));
        if (m) gNewFI4Orig = method_setImplementation(m, (IMP)MfxNewFI4);
        MfxLog(@"P4 MTLFXFrameInterpolatorDescriptor M4 factory hook=%@",
                gNewFI4Orig ? @"Y" : @"n");
    }
    Class p4ts = NSClassFromString(@"MTLFXTemporalScalerDescriptor");
    if (p4ts) {
        Method m = class_getInstanceMethod(p4ts,
                        NSSelectorFromString(@"newTemporalScalerWithDevice:compiler:"));
        if (m) gNewTS4Orig = method_setImplementation(m, (IMP)MfxNewTS4);
        int sup = MfxHookSupM4X(p4ts);
        MfxLog(@"P4 MTLFXTemporalScalerDescriptor M4 factory hook=%@ supportsMetal4FX=%@",
                gNewTS4Orig ? @"Y" : @"n",
                sup == 1 ? @"Y" : (sup == 0 ? @"already-covered" : @"absent"));
    } else {
        MfxLog(@"P4 MTLFXTemporalScalerDescriptor class not found; P4 temporal probe disabled");
    }
    Class p4tds = NSClassFromString(@"MTLFXTemporalDenoisedScalerDescriptor");
    if (p4tds) {
        Method m = class_getInstanceMethod(p4tds,
                        NSSelectorFromString(@"newTemporalDenoisedScalerWithDevice:compiler:"));
        if (m) gNewTDS4Orig = method_setImplementation(m, (IMP)MfxNewTDS4);
        int sup = MfxHookSupM4X(p4tds);
        MfxLog(@"P4 MTLFXTemporalDenoisedScalerDescriptor M4 factory hook=%@ supportsMetal4FX=%@",
                gNewTDS4Orig ? @"Y" : @"n",
                sup == 1 ? @"Y" : (sup == 0 ? @"already-covered" : @"absent"));
    } else {
        MfxLog(@"P4 MTLFXTemporalDenoisedScalerDescriptor class not found; P4 denoised probe disabled");
    }
    Class p4ss = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    if (p4ss) {
        Method m = class_getInstanceMethod(p4ss,
                        NSSelectorFromString(@"newSpatialScalerWithDevice:compiler:"));
        if (m) gNewSS4Orig = method_setImplementation(m, (IMP)MfxNewSS4);
        int sup = MfxHookSupM4X(p4ss);
        MfxLog(@"P4 MTLFXSpatialScalerDescriptor M4 factory hook=%@ supportsMetal4FX=%@",
                gNewSS4Orig ? @"Y" : @"n",
                sup == 1 ? @"Y" : (sup == 0 ? @"already-covered" : @"absent"));
    } else {
        MfxLog(@"P4 MTLFXSpatialScalerDescriptor class not found; P4 spatial probe disabled");
    }

    // P3: Metal 3 spatial scaler factory observation (observation only).
    // Hooks the single-colon -[MTLFXSpatialScalerDescriptor
    // newSpatialScalerWithDevice:] factory: counts the app's calls, logs the
    // first 3 with the descriptor creation-time configuration and watches the
    // returned scaler's encodeToCommandBuffer: on its concrete class. The
    // Metal 4 compiler: variant above stays untouched; a missing class or
    // method skips safely and nothing is added with class_addMethod.
    Class p3ss = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    if (p3ss) {
        Method m = class_getInstanceMethod(p3ss,
                        NSSelectorFromString(@"newSpatialScalerWithDevice:"));
        if (m) gNewSS3Orig = method_setImplementation(m, (IMP)MfxNewSS3);
        MfxLog(@"P3 MTLFXSpatialScalerDescriptor factory hook installed (newSpatialScalerWithDevice=%@)",
                gNewSS3Orig ? @"Y" : @"n");
    } else {
        MfxLog(@"P3 MTLFXSpatialScalerDescriptor class not found; P3 spatial probe disabled");
    }

    // Present boundary: interpolated frames go out here.
    Class lay = NSClassFromString(@"CAMetalLayer");
    if (lay) {
        Method mn = class_getInstanceMethod(lay, @selector(nextDrawable));
        if (mn) gNextDrawableOrig = method_setImplementation(mn, (IMP)MfxNextDrawable);
        Method mp = class_getInstanceMethod(lay, NSSelectorFromString(@"presentDrawable:"));
        if (mp) gPresentOrig = method_setImplementation(mp, (IMP)MfxPresent);
        Method mq = class_getInstanceMethod(lay, NSSelectorFromString(@"presentDrawable:afterMinimumDuration:"));
        if (mq) gPresentMinOrig = method_setImplementation(mq, (IMP)MfxPresentMin);
        MfxLog(@"present hooks installed on CAMetalLayer (nextDrawable=%@ presentDrawable=%@ presentDrawableMinDur=%@)",
                gNextDrawableOrig ? @"Y" : @"n", gPresentOrig ? @"Y" : @"n", gPresentMinOrig ? @"Y" : @"n");
    } else {
        MfxLog(@"CAMetalLayer class not found; FI present boundary disabled");
    }

    // Stats + switch hot-reload timer. Held in a static (see gStatsTimer decl):
    // a local dispatch_source_t would be released by ARC when this constructor
    // returns, killing the timer before its first fire.
    gStatsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(gStatsTimer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                              2 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gStatsTimer, ^{ MfxStatsTick(); });
    dispatch_resume(gStatsTimer);
    SHIMLog(@"SHIM-MFX- constructor done (P1+P2+P3+P4+FI hooks installed, stats timer armed)");
}
