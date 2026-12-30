// IOKit on iOS: Mac system-power notifications aren't available to apps, and callers
// (Unity) use the returned port without checking. Hand back a dummy port whose run loop
// source never fires.
#import "shimlog.h"
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <mach/mach.h>
#import <dlfcn.h>

typedef struct IONotificationPort *IONotificationPortRef;
typedef void (*IOServiceInterestCallback)(void *refcon, mach_port_t service, uint32_t type, void *arg);

static struct { int unused; } gDummyPort;
static IONotificationPortRef const kDummyPort = (IONotificationPortRef)&gDummyPort;

static CFRunLoopSourceRef DummySource(void) {
    static CFRunLoopSourceRef source;
    if (!source) {
        CFRunLoopSourceContext ctx = {0};
        source = CFRunLoopSourceCreate(NULL, 0, &ctx);
    }
    return source;
}

__attribute__((visibility("default")))
mach_port_t IORegisterForSystemPower(void *refcon, IONotificationPortRef *port, IOServiceInterestCallback cb, mach_port_t *notifier) {
    SHIMLog(@"SHIM IORegisterForSystemPower -> dummy port");
    if (port) *port = kDummyPort;
    if (notifier) *notifier = 1;
    return 1;  // nonzero = success
}

__attribute__((visibility("default"))) kern_return_t IODeregisterForSystemPower(mach_port_t *notifier) { return KERN_SUCCESS; }
__attribute__((visibility("default"))) kern_return_t IOAllowPowerChange(mach_port_t kernelPort, intptr_t id) { return KERN_SUCCESS; }
__attribute__((visibility("default"))) kern_return_t IOCancelPowerChange(mach_port_t kernelPort, intptr_t id) { return KERN_SUCCESS; }

// Real ports go to the real IOKit function.
__attribute__((visibility("default"))) CFRunLoopSourceRef IONotificationPortGetRunLoopSource(IONotificationPortRef port) {
    if (port == kDummyPort || !port) return DummySource();
    static CFRunLoopSourceRef (*real)(IONotificationPortRef);
    if (!real) real = dlsym(dlopen("/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit", RTLD_LAZY), "IONotificationPortGetRunLoopSource");
    return real(port);
}

__attribute__((visibility("default"))) void IONotificationPortDestroy(IONotificationPortRef port) {
    if (port == kDummyPort || !port) return;
    static void (*real)(IONotificationPortRef);
    if (!real) real = dlsym(dlopen("/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit", RTLD_LAZY), "IONotificationPortDestroy");
    real(port);
}

// Some apps ask for the display's IODisplay info dictionary and CFRelease it
// without a NULL check; a generated stub returning 0 trips iOS's
// "CFRelease() called with NULL" trap. Return a small owned dictionary.
__attribute__((visibility("default")))
CFDictionaryRef IODisplayCreateInfoDictionary(uint32_t framebuffer, uint32_t options) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!d) return NULL;
    // Real IOKit stores kDisplayProductName as a dictionary keyed by language,
    // not a plain string; some apps send -count to the value they get back.
    CFMutableDictionaryRef names = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (names) {
        CFDictionarySetValue(names, CFSTR("en"), CFSTR("iPad Display"));
        CFDictionarySetValue(d, CFSTR("DisplayProductName"), names);
        CFRelease(names);
    }
    int vendor = 0x610, v = 1;
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &vendor);
    if (n) { CFDictionarySetValue(d, CFSTR("DisplayVendorID"), n); CFRelease(n); }
    n = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &v);
    if (n) {
        CFDictionarySetValue(d, CFSTR("DisplayProductID"), n);
        CFDictionarySetValue(d, CFSTR("DisplaySerialNumber"), n);
        CFRelease(n);
    }
    return d;
}

// ---------------------------------------------------------------------------
// IOHID <-> iOS GameController bridge (generic; no game-specific logic).
//
// macOS games reach gamepads through IOKit's IOHID family: SDL 2.x's darwin
// joystick driver, hidapi, and engines using IOHIDManager/IOHIDDevice directly
// all enumerate devices via IOHIDManagerCreate + matching callback and read
// values via IOHIDDeviceGetValue / IOHIDValueGetIntegerValue. iOS has no
// IOHIDLib, so those symbols used to be no-op dummies that enumerated nothing.
// Here they are backed by the real iOS GameController framework: each
// connected GCController is exposed as an IOHID gamepad device.
//
// Device identity: Microsoft Xbox 360 wired (vendor 0x045E / product 0x028E /
// version 0) with the standard HID button/axis usages. SDL's built-in
// controller database maps that GUID to the X360 layout, so SDL_GameController
// works without any per-game mapping file. Element order is what SDL expects:
// button page usages 1..14 (A,B,X,Y,LB,LS,RS,Start,Back,Guide,DPad U/D/L/R),
// Generic Desktop usages 0x30 X, 0x31 Y, 0x32 Z (LT), 0x33 Rx, 0x34 Ry,
// 0x35 Rz (RT).
// ---------------------------------------------------------------------------

typedef struct __IOHIDManager *IOHIDManagerRef;
typedef struct __IOHIDDevice *IOHIDDeviceRef;
typedef struct __IOHIDElement *IOHIDElementRef;
typedef struct __IOHIDValue *IOHIDValueRef;
typedef uint32_t IOHIDElementCookie;

#define SHIM_HID_MAGIC 0x53484944u /* 'SHID' */
enum { SHIM_HID_KIND_MGR = 1, SHIM_HID_KIND_DEV = 2, SHIM_HID_KIND_ELEM = 3 };

typedef struct { uint32_t magic; int32_t kind; void *ptr; } ShimHidBox;

static CFMutableDataRef ShimHidWrap(int kind, void *ptr) {
    ShimHidBox box = { SHIM_HID_MAGIC, kind, ptr };
    CFMutableDataRef d = CFDataCreateMutable(kCFAllocatorDefault, (CFIndex)sizeof(box));
    if (!d) return NULL;
    CFDataSetLength(d, (CFIndex)sizeof(box));
    memcpy((void *)CFDataGetBytePtr(d), &box, sizeof(box));
    return d;
}

static void *ShimHidUnwrap(CFTypeRef ref, int kind) {
    if (!ref || CFGetTypeID(ref) != CFDataGetTypeID()) return NULL;
    CFDataRef d = (CFDataRef)ref;
    if (CFDataGetLength(d) != (CFIndex)sizeof(ShimHidBox)) return NULL;
    const ShimHidBox *b = (const ShimHidBox *)CFDataGetBytePtr(d);
    if (b->magic != SHIM_HID_MAGIC || b->kind != kind) return NULL;
    return b->ptr;
}

typedef struct { uint32_t page, usage; int32_t logMin, logMax; } ShimHidElemDef;

static const ShimHidElemDef kShimHidDefs[] = {
    /* button page 1..15 = A,B,X,Y,LB,RB,LS,RS,Start,Back,Guide,DPad U/D/L/R */
    {0x09, 1, 0, 1}, {0x09, 2, 0, 1}, {0x09, 3, 0, 1}, {0x09, 4, 0, 1},
    {0x09, 5, 0, 1}, {0x09, 6, 0, 1}, {0x09, 7, 0, 1}, {0x09, 8, 0, 1},
    {0x09, 9, 0, 1}, {0x09, 10, 0, 1}, {0x09, 11, 0, 1}, {0x09, 12, 0, 1},
    {0x09, 13, 0, 1}, {0x09, 14, 0, 1}, {0x09, 15, 0, 1},
    {0x01, 0x30, -32768, 32767}, {0x01, 0x31, -32768, 32767},
    {0x01, 0x32, 0, 32767}, {0x01, 0x33, -32768, 32767},
    {0x01, 0x34, -32768, 32767}, {0x01, 0x35, 0, 32767},
};
#define SHIM_HID_NUM_ELEMS ((int)(sizeof(kShimHidDefs) / sizeof(kShimHidDefs[0])))

typedef struct {
    ShimHidElemDef def;
    uint32_t type;      /* 0x02 input button, 0x03 input axis */
    uint32_t cookie;
    CFNumberRef valueRef;
    int32_t lastValue;
    int hasValue;
} ShimHIDElemState;

typedef struct {
    void *controllerPtr;   /* GCController, retained by gShimHidControllers */
    int isVirtual;         /* scripted test pad (no GCController behind it) */
    int index;
    int removed;
    void *removalCb; void *removalCtx;
    void *reportCb; void *reportCtx;
    int opened;
    CFMutableArrayRef elemArray;
    ShimHIDElemState *elems;
    CFTypeRef selfRef;
} ShimHIDDevState;

typedef struct {
    void *matchCb; void *matchCtx;
    void *removeCb; void *removeCtx;
    CFRunLoopRef runloop;
    CFStringRef mode;
    int opened;
    CFMutableArrayRef devices;
    CFTypeRef selfRef;
} ShimHIDMgrState;

typedef void (*ShimHidMatchFn)(void *ctx, int result, void *sender, void *device);
typedef void (*ShimHidRemoveFn)(void *ctx, int result, void *sender);

static CFMutableArrayRef gShimHidManagers;   /* boxes of ShimHIDMgrState */
static NSMutableArray *gShimHidControllers;  /* retains GCController refs */
static int gShimHidNextIndex;
static int gShimHidVirtualAttached;
static int gShimHidVirtualButtons[15];
static int gShimHidVirtualAxes[6];
static void ShimHidInstallObservers(void);
static void ShimHidScheduleWork(ShimHIDMgrState *m);
static void ShimHidPollVirtual(void);
static void ShimHidPollVirtualForce(void);
static void ShimHidKickAllManagers(void);

static ShimHIDMgrState *ShimHidMgr(IOHIDManagerRef ref) {
    return (ShimHIDMgrState *)ShimHidUnwrap((CFTypeRef)ref, SHIM_HID_KIND_MGR);
}
static ShimHIDDevState *ShimHidDev(IOHIDDeviceRef ref) {
    return (ShimHIDDevState *)ShimHidUnwrap((CFTypeRef)ref, SHIM_HID_KIND_DEV);
}
static ShimHIDElemState *ShimHidElem(IOHIDElementRef ref) {
    return (ShimHIDElemState *)ShimHidUnwrap((CFTypeRef)ref, SHIM_HID_KIND_ELEM);
}

static CFTypeRef ShimHidLazyStr(CFStringRef *slot, NSString *s) {
    if (!*slot) *slot = (CFStringRef)CFBridgingRetain([s copy]);
    return *slot;
}
static CFTypeRef ShimHidLazyNum(CFNumberRef *slot, int v) {
    if (!*slot) *slot = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &v);
    return *slot;
}

static int ShimHidRead(ShimHIDDevState *d, ShimHIDElemState *e) {
    if (d->isVirtual) {
        if (e->def.page == 0x09) {
            int i = (int)e->def.usage - 1;
            return (i >= 0 && i < 15) ? gShimHidVirtualButtons[i] : 0;
        }
        if (e->def.page == 0x01) {
            int i = (int)e->def.usage - 0x30;
            return (i >= 0 && i < 6) ? gShimHidVirtualAxes[i] : 0;
        }
        return 0;
    }
    GCController *c = (__bridge GCController *)d->controllerPtr;
    GCExtendedGamepad *gp = c.extendedGamepad;
    if (!gp) return 0;
    if (e->def.page == 0x09) {
        switch (e->def.usage) {
            case 1: return gp.buttonA.pressed ? 1 : 0;
            case 2: return gp.buttonB.pressed ? 1 : 0;
            case 3: return gp.buttonX.pressed ? 1 : 0;
            case 4: return gp.buttonY.pressed ? 1 : 0;
            case 5: return gp.leftShoulder.pressed ? 1 : 0;
            case 6: return gp.rightShoulder.pressed ? 1 : 0;
            case 7: return gp.leftThumbstickButton.pressed ? 1 : 0;
            case 8: return gp.rightThumbstickButton.pressed ? 1 : 0;
            case 9: return gp.buttonMenu.pressed ? 1 : 0;
            case 10: return gp.buttonOptions.pressed ? 1 : 0;
            case 11: {
                if ([gp respondsToSelector:@selector(buttonHome)]) {
                    GCControllerButtonInput *h = [gp valueForKey:@"buttonHome"];
                    return h.pressed ? 1 : 0;
                }
                return 0;
            }
            case 12: return gp.dpad.up.pressed ? 1 : 0;
            case 13: return gp.dpad.down.pressed ? 1 : 0;
            case 14: return gp.dpad.left.pressed ? 1 : 0;
            case 15: return gp.dpad.right.pressed ? 1 : 0;
        }
    } else if (e->def.page == 0x01) {
        double v = 0.0;
        switch (e->def.usage) {
            case 0x30: v = gp.leftThumbstick.xAxis.value; break;
            case 0x31: v = -gp.leftThumbstick.yAxis.value; break;
            case 0x32: v = gp.leftTrigger.value; break;
            case 0x33: v = gp.rightThumbstick.xAxis.value; break;
            case 0x34: v = -gp.rightThumbstick.yAxis.value; break;
            case 0x35: v = gp.rightTrigger.value; break;
        }
        if (v < -1.0) v = -1.0;
        if (v > 1.0) v = 1.0;
        return (int)(v * 32767.0);
    }
    return 0;
}

/* Snapshot for the shim's own gamepad -> pointer translator (AppKit.m).
   buttons[0..14] = HID usages 1..15 (A,B,X,Y,LB,RB,LS,RS,Start,Back,Guide,DPad U/D/L/R)
   axes[0..5]    = X, Y, Z(LT), Rx, Ry, Rz(RT) in -32767..32767.
   The scripted virtual pad wins while attached (test channel); otherwise the
   first connected GCController is read. */
__attribute__((visibility("default"))) void ShimHidPadSnapshot(int *buttons, int *axes) {
    if (!buttons || !axes) return;
    for (int i = 0; i < 15; i++) buttons[i] = 0;
    for (int i = 0; i < 6; i++) axes[i] = 0;
    if (gShimHidVirtualAttached) {
        for (int i = 0; i < 15; i++) buttons[i] = gShimHidVirtualButtons[i] ? 1 : 0;
        for (int i = 0; i < 6; i++) axes[i] = gShimHidVirtualAxes[i];
        return;
    }
    GCController *c = nil;
    if (gShimHidControllers && gShimHidControllers.count) c = gShimHidControllers.firstObject;
    if (!c) c = [GCController controllers].firstObject;
    if (!c || !c.extendedGamepad) return;
    ShimHIDDevState tmp;
    memset(&tmp, 0, sizeof(tmp));
    tmp.controllerPtr = (__bridge void *)c;
    ShimHIDElemState e;
    memset(&e, 0, sizeof(e));
    e.def.page = 0x09;
    for (int i = 1; i <= 15; i++) {
        e.def.usage = (uint32_t)i;
        buttons[i - 1] = ShimHidRead(&tmp, &e) ? 1 : 0;
    }
    e.def.page = 0x01;
    for (int i = 0; i < 6; i++) {
        e.def.usage = (uint32_t)(0x30 + i);
        axes[i] = ShimHidRead(&tmp, &e);
    }
}

/* Setter for the on-screen virtual pad overlay (AppKit.m) — same state the scripted
   test channel writes. kind: 0 = button index 0..14 (HID usages 1..15),
   1 = axis index 0..5 (-32767..32767), 2 = attach/detach the virtual device. */
__attribute__((visibility("default"))) void ShimHidVirtualPadSet(int kind, int index, int value) {
    if (kind == 0) {
        if (index >= 0 && index < 15) gShimHidVirtualButtons[index] = value ? 1 : 0;
    } else if (kind == 1) {
        if (index >= 0 && index < 6) {
            if (value < -32767) value = -32767;
            if (value > 32767) value = 32767;
            gShimHidVirtualAxes[index] = value;
        }
    } else if (kind == 2) {
        int want = value ? 1 : 0;
        if (want != gShimHidVirtualAttached) {
            gShimHidVirtualAttached = want;
            ShimHidKickAllManagers();
        }
    }
}

static ShimHIDDevState *ShimHidNewDevice(GCController *c) {
    ShimHIDDevState *d = calloc(1, sizeof(*d));
    if (!d) return NULL;
    if (c) {
        if (!gShimHidControllers) gShimHidControllers = [[NSMutableArray alloc] init];
        [gShimHidControllers addObject:c];
    }
    d->controllerPtr = (__bridge void *)c;
    d->index = gShimHidNextIndex++;
    d->elemArray = CFArrayCreateMutable(kCFAllocatorDefault, SHIM_HID_NUM_ELEMS, &kCFTypeArrayCallBacks);
    d->elems = calloc((size_t)SHIM_HID_NUM_ELEMS, sizeof(ShimHIDElemState));
    for (int i = 0; i < SHIM_HID_NUM_ELEMS; i++) {
        d->elems[i].def = kShimHidDefs[i];
        d->elems[i].type = (kShimHidDefs[i].page == 0x09) ? 0x02u : 0x03u;
        d->elems[i].cookie = (uint32_t)(i + 1);
        CFMutableDataRef box = ShimHidWrap(SHIM_HID_KIND_ELEM, &d->elems[i]);
        if (box) { CFArrayAppendValue(d->elemArray, box); CFRelease(box); }
    }
    d->selfRef = ShimHidWrap(SHIM_HID_KIND_DEV, d);
    return d;
}

/* Scripted virtual gamepad for testing the bridge without hardware:
   a file Documents/shim_pad.txt with lines "attach", "detach",
   "btn <0..13> <0|1>", "axis <0..5> <raw logical value>". */
static ShimHIDDevState *ShimHidNewVirtualDevice(void) {
    ShimHIDDevState *d = ShimHidNewDevice(nil);
    if (!d) return NULL;
    d->isVirtual = 1;
    return d;
}

/* Add devices for newly connected controllers; fire the matching callback. */
static void ShimHidDeliverNew(ShimHIDMgrState *m) {
    if (gShimHidVirtualAttached) {
        int have = 0;
        for (CFIndex i = 0; i < CFArrayGetCount(m->devices); i++) {
            ShimHIDDevState *d = ShimHidDev((IOHIDDeviceRef)CFArrayGetValueAtIndex(m->devices, i));
            if (d && d->isVirtual && !d->removed) { have = 1; break; }
        }
        if (!have) {
            ShimHIDDevState *vd = ShimHidNewVirtualDevice();
            if (vd && vd->selfRef) {
                CFArrayAppendValue(m->devices, vd->selfRef);
                SHIMLog(@"SHIM IOHID dev add #%d virtual test pad", vd->index);
                if (m->matchCb) {
                    SHIMLog(@"SHIM IOHID matchCb mgr=%p cb=%p ctx=%p", (void*)m->selfRef, m->matchCb, m->matchCtx);
                    ((ShimHidMatchFn)m->matchCb)(m->matchCtx, 0, (void *)m->selfRef, (void *)vd->selfRef);
                    SHIMLog(@"SHIM IOHID matchCb mgr=%p returned", (void*)m->selfRef);
                }
            }
        }
    }
    NSArray<GCController *> *ctrls = [GCController controllers];
    for (GCController *c in ctrls) {
        int known = 0;
        for (CFIndex i = 0; i < CFArrayGetCount(m->devices); i++) {
            ShimHIDDevState *d = ShimHidDev((IOHIDDeviceRef)CFArrayGetValueAtIndex(m->devices, i));
            if (d && d->controllerPtr == (__bridge void *)c && !d->removed) { known = 1; break; }
        }
        if (known) continue;
        ShimHIDDevState *d = ShimHidNewDevice(c);
        if (!d || !d->selfRef) continue;
        CFArrayAppendValue(m->devices, d->selfRef);
        SHIMLog(@"SHIM IOHID dev add #%d %@ (%d elems)", d->index, c.vendorName ?: @"controller", SHIM_HID_NUM_ELEMS);
        if (m->matchCb) {
            ((ShimHidMatchFn)m->matchCb)(m->matchCtx, 0, (void *)m->selfRef, (void *)d->selfRef);
        }
    }
}

static void ShimHidDeliverRemoved(ShimHIDMgrState *m) {
    NSArray<GCController *> *ctrls = [GCController controllers];
    for (CFIndex i = 0; i < CFArrayGetCount(m->devices); i++) {
        ShimHIDDevState *d = ShimHidDev((IOHIDDeviceRef)CFArrayGetValueAtIndex(m->devices, i));
        if (!d || d->removed) continue;
        if (d->isVirtual) {
            if (gShimHidVirtualAttached) continue;
            d->removed = 1;
            SHIMLog(@"SHIM IOHID dev remove #%d virtual", d->index);
            if (d->removalCb) ((ShimHidRemoveFn)d->removalCb)(d->removalCtx, 0, (void *)d->selfRef);
            continue;
        }
        GCController *c = (__bridge GCController *)d->controllerPtr;
        if ([ctrls indexOfObjectIdenticalTo:c] != NSNotFound) continue;
        d->removed = 1;
        SHIMLog(@"SHIM IOHID dev remove #%d", d->index);
        if (d->removalCb) {
            ((ShimHidRemoveFn)d->removalCb)(d->removalCtx, 0, (void *)d->selfRef);
        }
    }
}

static void ShimHidKickAllManagers(void) {
    if (!gShimHidManagers) return;
    for (CFIndex i = 0; i < CFArrayGetCount(gShimHidManagers); i++) {
        ShimHIDMgrState *m = ShimHidMgr((IOHIDManagerRef)CFArrayGetValueAtIndex(gShimHidManagers, i));
        if (m) ShimHidScheduleWork(m);
    }
}

static CFAbsoluteTime gShimHidPollLast;
static void ShimHidPollVirtual(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gShimHidPollLast < 0.2) return;
    gShimHidPollLast = now;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shim_pad.txt"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    if (!text.length) return;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSArray<NSString *> *p = [[raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] componentsSeparatedByString:@" "];
        if (p.count < 1 || !p[0].length) continue;
        if ([p[0] isEqualToString:@"attach"]) {
            gShimHidVirtualAttached = 1;
            ShimHidKickAllManagers();
        } else if ([p[0] isEqualToString:@"detach"]) {
            gShimHidVirtualAttached = 0;
            ShimHidKickAllManagers();
        } else if ([p[0] isEqualToString:@"btn"] && p.count >= 3) {
            int i = p[1].intValue;
            if (i >= 0 && i < 14) gShimHidVirtualButtons[i] = p[2].intValue ? 1 : 0;
        } else if ([p[0] isEqualToString:@"axis"] && p.count >= 3) {
            int i = p[1].intValue;
            if (i >= 0 && i < 6) gShimHidVirtualAxes[i] = p[2].intValue;
        } else if ([p[0] isEqualToString:@"move"] && p.count >= 3) {
            void (*nudge)(float, float) = dlsym(RTLD_DEFAULT, "ShimPadNudge");
            if (nudge) nudge(p[1].floatValue, p[2].floatValue);
        }
        SHIMLog(@"SHIM pad cmd: %@", raw);
    }
}

static void ShimHidPollVirtualForce(void) {
    gShimHidPollLast = 0;
    ShimHidPollVirtual();
}

static void ShimHidInstallObservers(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:GCControllerDidConnectNotification object:nil queue:nil
                 usingBlock:^(NSNotification *n) {
        if (!gShimHidManagers) return;
        for (CFIndex i = 0; i < CFArrayGetCount(gShimHidManagers); i++) {
            ShimHIDMgrState *m = ShimHidMgr((IOHIDManagerRef)CFArrayGetValueAtIndex(gShimHidManagers, i));
            if (m) ShimHidScheduleWork(m);
        }
    }];
    [nc addObserverForName:GCControllerDidDisconnectNotification object:nil queue:nil
                 usingBlock:^(NSNotification *n) {
        if (!gShimHidManagers) return;
        for (CFIndex i = 0; i < CFArrayGetCount(gShimHidManagers); i++) {
            ShimHIDMgrState *m = ShimHidMgr((IOHIDManagerRef)CFArrayGetValueAtIndex(gShimHidManagers, i));
            if (m) ShimHidScheduleWork(m);
        }
    }];
    for (GCController *c in [GCController controllers]) {
        if (!gShimHidControllers) gShimHidControllers = [[NSMutableArray alloc] init];
        [gShimHidControllers addObject:c];
    }
    /* Give SDL the same layout the fake HID elements expose (A,B,X,Y,LB,RB,LS,RS,Start,Back,Guide,DPad U/D/L/R). */
    setenv("SDL_GAMECONTROLLERCONFIG",
        "03000000362800000100000000000000,OUYA Game Controller,a:b0,b:b1,x:b2,y:b3,leftshoulder:b4,rightshoulder:b5,leftstick:b6,rightstick:b7,start:b8,back:b9,guide:b10,dpup:b11,dpdown:b12,dpleft:b13,dpright:b14,lefttrigger:a2,righttrigger:a5,leftx:a0,lefty:a1,rightx:a3,righty:a4,",
        0);
    SHIMLog(@"SHIM IOHID observers installed, GC controllers=%lu", (unsigned long)[GCController controllers].count);
}

static void ShimHidPadTimerFired(CFRunLoopTimerRef t, void *info) {
    (void)t; (void)info;
    ShimHidPollVirtual();
}

/* The scripted pad file has to be polled even when no device exists yet, so
   the timer runs on the main run loop from the first manager open on. */
static void ShimHidEnsurePadTimer(void) {
    static CFRunLoopTimerRef timer;
    if (timer) return;
    CFRunLoopTimerContext ctx = { 0, NULL, NULL, NULL, NULL };
    timer = CFRunLoopTimerCreate(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.3, 0.25, 0, 0,
                                 ShimHidPadTimerFired, &ctx);
    if (timer) {
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopDefaultMode);
        SHIMLog(@"SHIM pad poll timer armed");
    }
}

static void ShimHidScheduleWork(ShimHIDMgrState *m) {
    if (!m || !m->runloop) return;
    CFRunLoopRef rl = m->runloop;
    /* Use common modes: SDL's own "SDLJoystick" mode is only entered inside its
       JoystickDetect pump, which may not run until a device exists. */
    CFRunLoopPerformBlock(rl, m->mode ? (CFTypeRef)m->mode : (CFTypeRef)kCFRunLoopCommonModes, ^{
        ShimHidDeliverNew(m);
        ShimHidDeliverRemoved(m);
    });
    CFRunLoopWakeUp(rl);
}

__attribute__((visibility("default")))
IOHIDManagerRef IOHIDManagerCreate(CFAllocatorRef allocator, uint32_t options) {
    (void)allocator; (void)options;
    ShimHIDMgrState *m = calloc(1, sizeof(*m));
    m->devices = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    m->selfRef = ShimHidWrap(SHIM_HID_KIND_MGR, m);
    if (!gShimHidManagers) gShimHidManagers = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    CFArrayAppendValue(gShimHidManagers, m->selfRef);
    SHIMLog(@"SHIM IOHIDManagerCreate -> real (GameController backed)");
    return (IOHIDManagerRef)m->selfRef;
}

__attribute__((visibility("default")))
int IOHIDManagerOpen(IOHIDManagerRef ref, uint32_t options) {
    (void)options;
    ShimHIDMgrState *m = ShimHidMgr(ref);
    if (!m) return -1;
    m->opened = 1;
    ShimHidInstallObservers();
    ShimHidEnsurePadTimer();
    ShimHidPollVirtualForce();
    SHIMLog(@"SHIM IOHIDManagerOpen (GC controllers=%lu)", (unsigned long)[GCController controllers].count);
    return 0; /* kIOReturnSuccess */
}

__attribute__((visibility("default")))
int IOHIDManagerClose(IOHIDManagerRef ref, uint32_t options) {
    (void)options;
    ShimHIDMgrState *m = ShimHidMgr(ref);
    if (m) m->opened = 0;
    return 0;
}
__attribute__((visibility("default")))
void IOHIDManagerSetDeviceMatchingMultiple(IOHIDManagerRef ref, CFArrayRef arr) { (void)ref; (void)arr; }
__attribute__((visibility("default")))
void IOHIDManagerSetDeviceMatching(IOHIDManagerRef ref, CFDictionaryRef d) { (void)ref; (void)d; }
__attribute__((visibility("default")))
void IOHIDManagerRegisterDeviceMatchingCallback(IOHIDManagerRef ref, void *cb, void *ctx) {
    ShimHIDMgrState *m = ShimHidMgr(ref);
    if (!m) return;
    m->matchCb = cb; m->matchCtx = ctx;
    SHIMLog(@"SHIM IOHIDManagerRegisterDeviceMatchingCallback cb=%p", cb);
}
__attribute__((visibility("default")))
void IOHIDManagerRegisterDeviceRemovalCallback(IOHIDManagerRef ref, void *cb, void *ctx) {
    ShimHIDMgrState *m = ShimHidMgr(ref);
    if (!m) return;
    m->removeCb = cb; m->removeCtx = ctx;
}
__attribute__((visibility("default")))
void IOHIDManagerScheduleWithRunLoop(IOHIDManagerRef ref, CFRunLoopRef rl, CFStringRef mode) {
    ShimHIDMgrState *m = ShimHidMgr(ref);
    if (!m) return;
    m->runloop = rl;
    if (m->mode) CFRelease(m->mode);
    m->mode = mode ? (CFStringRef)CFRetain(mode) : NULL;
    ShimHidInstallObservers();
    ShimHidScheduleWork(m);
    SHIMLog(@"SHIM IOHIDManagerScheduleWithRunLoop rl=%p mode=%@", rl, (__bridge NSString *)mode);
}
__attribute__((visibility("default")))
void IOHIDManagerUnscheduleFromRunLoop(IOHIDManagerRef ref, CFRunLoopRef rl, CFStringRef mode) {
    ShimHIDMgrState *m = ShimHidMgr(ref);
    if (m) m->runloop = NULL;
    (void)rl; (void)mode;
}
__attribute__((visibility("default")))
CFArrayRef IOHIDManagerCopyDevices(IOHIDManagerRef ref) {
    ShimHIDMgrState *m = ShimHidMgr(ref);
    if (!m) return CFArrayCreate(kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks);
    ShimHidDeliverNew(m);   /* sync path so callers that never wait on a runloop still see devices */
    return (CFArrayRef)CFRetain(m->devices);
}

/* ----- IOHIDDevice ----- */
__attribute__((visibility("default")))
CFTypeRef IOHIDDeviceGetProperty(IOHIDDeviceRef ref, CFStringRef key) {
    ShimHIDDevState *d = ShimHidDev(ref);
    if (!d || !key) return NULL;
    static int nprop;
    if (nprop < 16) {
        nprop++;
        SHIMLog(@"SHIM IOHID getprop %@", key);
    }
    static CFStringRef product, manufacturer, transport, serial;
    static CFNumberRef vendorID, productID, version, usagePage, usage, locID;
    if (CFEqual(key, CFSTR("PrimaryUsagePage"))) return ShimHidLazyNum(&usagePage, 0x01);
    if (CFEqual(key, CFSTR("PrimaryUsage"))) return ShimHidLazyNum(&usage, 0x05);
    if (CFEqual(key, CFSTR("VendorID"))) return ShimHidLazyNum(&vendorID, 0x2836);
    if (CFEqual(key, CFSTR("ProductID"))) return ShimHidLazyNum(&productID, 0x0001);
    if (CFEqual(key, CFSTR("VersionNumber"))) return ShimHidLazyNum(&version, 0);
    if (CFEqual(key, CFSTR("LocationID"))) return ShimHidLazyNum(&locID, 0x100000 + d->index);
    if (CFEqual(key, CFSTR("Product"))) return ShimHidLazyStr(&product, @"OUYA Game Controller");
    if (CFEqual(key, CFSTR("Manufacturer"))) return ShimHidLazyStr(&manufacturer, @"OUYA");
    if (CFEqual(key, CFSTR("Transport"))) return ShimHidLazyStr(&transport, @"USB");
    if (CFEqual(key, CFSTR("SerialNumber"))) return ShimHidLazyStr(&serial, @"SHIM-HID-1");
    return NULL;
}
__attribute__((visibility("default")))
CFArrayRef IOHIDDeviceCopyMatchingElements(IOHIDDeviceRef ref, CFDictionaryRef matching, uint32_t options) {
    (void)matching; (void)options;
    ShimHIDDevState *d = ShimHidDev(ref);
    if (!d) return NULL;
    SHIMLog(@"SHIM IOHID copy elements dev#%d count=%ld", d->index, (long)CFArrayGetCount(d->elemArray));
    return (CFArrayRef)CFRetain(d->elemArray);
}
__attribute__((visibility("default")))
int IOHIDDeviceGetValue(IOHIDDeviceRef ref, IOHIDElementRef elemRef, IOHIDValueRef *out) {
    static long gets;
    ShimHidPollVirtual();
    ShimHIDDevState *d = ShimHidDev(ref);
    ShimHIDElemState *e = ShimHidElem(elemRef);
    if (!d || !e) return -1;
    if (++gets <= 3) SHIMLog(@"SHIM IOHID getvalue #%ld dev#%d usage=0x%02X", gets, d->index, (unsigned)e->def.usage);
    int v = ShimHidRead(d, e);
    if (!e->hasValue || e->lastValue != v) {
        SHIMLog(@"SHIM IOHID val dev#%d page=0x%02X usage=0x%02X = %d (first=%d)",
              d->index, (unsigned)e->def.page, (unsigned)e->def.usage, v, !e->hasValue);
        int32_t iv = v;
        CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &iv);
        if (e->valueRef) CFRelease(e->valueRef);
        e->valueRef = n;
        e->lastValue = v;
        e->hasValue = 1;
    }
    if (out) *out = (IOHIDValueRef)e->valueRef;
    return 0;
}
__attribute__((visibility("default")))
void IOHIDDeviceRegisterRemovalCallback(IOHIDDeviceRef ref, void *cb, void *ctx) {
    ShimHIDDevState *d = ShimHidDev(ref);
    if (d) { d->removalCb = cb; d->removalCtx = ctx; SHIMLog(@"SHIM IOHID removalCb dev#%d", d->index); }
}
__attribute__((visibility("default")))
void IOHIDDeviceRegisterInputReportCallback(IOHIDDeviceRef ref, uint8_t *report, long len, void *cb, void *ctx) {
    ShimHIDDevState *d = ShimHidDev(ref);
    if (d) { d->reportCb = cb; d->reportCtx = ctx; }
    (void)report; (void)len;
}
__attribute__((visibility("default")))
void IOHIDDeviceScheduleWithRunLoop(IOHIDDeviceRef ref, CFRunLoopRef rl, CFStringRef mode) {
    ShimHIDDevState *d = ShimHidDev(ref);
    SHIMLog(@"SHIM IOHID dev sched dev#%d mode=%@", d ? d->index : -1, (__bridge NSString *)mode);
    (void)rl;
}
__attribute__((visibility("default")))
void IOHIDDeviceUnscheduleFromRunLoop(IOHIDDeviceRef ref, CFRunLoopRef rl, CFStringRef mode) {
    (void)ref; (void)rl; (void)mode;
}
__attribute__((visibility("default")))
int IOHIDDeviceOpen(IOHIDDeviceRef ref, uint32_t options) {
    ShimHIDDevState *d = ShimHidDev(ref);
    if (d) d->opened = 1;
    (void)options;
    SHIMLog(@"SHIM IOHID dev open dev#%d", d ? d->index : -1);
    return 0;
}
__attribute__((visibility("default")))
int IOHIDDeviceClose(IOHIDDeviceRef ref, uint32_t options) {
    ShimHIDDevState *d = ShimHidDev(ref);
    if (d) d->opened = 0;
    (void)options;
    return 0;
}
__attribute__((visibility("default")))
int IOHIDDeviceSetReport(IOHIDDeviceRef ref, int type, long id, const uint8_t *report, long len) {
    // SDL HIDAPI rumble (and other output/feature reports) land here. Best effort:
    // fire the shared haptics helper exported by libShim_ForceFeedback (resolved
    // lazily via dlsym — the two shim dylibs stay independent) and report success,
    // so a game's rumble path completes instead of logging send errors. GetReport
    // stays a -1 stub: capability probes keep answering "no report" (the app's
    // behaviour against the stub build is unchanged).
    ShimHIDDevState *d = ShimHidDev(ref);
    int any = 0;
    if (report) for (long i = 0; i < len; i++) if (report[i]) { any = 1; break; }
    if (any) {
        typedef int (*ShimHapticsFireFn)(float, float, double);
        static ShimHapticsFireFn fire = NULL;
        if (!fire) fire = (ShimHapticsFireFn)dlsym(RTLD_DEFAULT, "ShimHapticsFire");
        if (fire) {
            // [recon] motor-byte heuristic: gamepad rumble reports carry the motor
            // intensities as raw 0..255 bytes; Xbox-style layouts put them at [2]/[3],
            // anything else degrades to the last byte for both motors. The raw payload
            // is logged (debug channel) so on-device runs can refine the mapping.
            float low = 0.7f, high = 0.7f;
            if (len >= 4) { low = report[2] / 255.0f; high = report[3] / 255.0f; }
            else if (len >= 1) { low = high = report[len - 1] / 255.0f; }
            fire(low, high, 300.0);
        } else {
            SHIMLog(@"SHIM IOHID SetReport: haptics helper unavailable (libShim_ForceFeedback not loaded?)");
        }
    }
    SHIMLog(@"SHIM IOHID SetReport dev#%d type=%d id=%ld len=%ld payloadAny=%d (returns 0; helper fired best-effort)",
            d ? d->index : -1, type, id, len, any);
    if (ShimDebugLog() && report && len > 0) {
        char hex[3 * 17];
        long n = len < 16 ? len : 16;
        for (long i = 0; i < n; i++) snprintf(hex + i * 3, 4, "%02x ", report[i]);
        hex[n * 3 > 0 ? n * 3 - 1 : 0] = 0;
        SHIMLog(@"SHIM IOHID SetReport payload[%ld of %ld]%s%s", n, len, hex, len > 16 ? " ..." : "");
    }
    return 0;
}
__attribute__((visibility("default")))
int IOHIDDeviceGetReport(IOHIDDeviceRef ref, int type, long id, uint8_t *report, long *len) {
    (void)ref; (void)type; (void)id; (void)report; (void)len;
    return -1;
}
__attribute__((visibility("default")))
uint32_t IOHIDDeviceGetService(IOHIDDeviceRef ref) { (void)ref; return 0; }

/* ----- IOHIDElement ----- */
__attribute__((visibility("default")))
CFTypeID IOHIDElementGetTypeID(void) { return CFDataGetTypeID(); }
__attribute__((visibility("default")))
uint32_t IOHIDElementGetUsagePage(IOHIDElementRef ref) {
    ShimHIDElemState *e = ShimHidElem(ref);
    return e ? e->def.page : 0;
}
__attribute__((visibility("default")))
uint32_t IOHIDElementGetUsage(IOHIDElementRef ref) {
    ShimHIDElemState *e = ShimHidElem(ref);
    return e ? e->def.usage : 0;
}
__attribute__((visibility("default")))
uint32_t IOHIDElementGetType(IOHIDElementRef ref) {
    ShimHIDElemState *e = ShimHidElem(ref);
    return e ? e->type : 0;
}
__attribute__((visibility("default")))
IOHIDElementCookie IOHIDElementGetCookie(IOHIDElementRef ref) {
    ShimHIDElemState *e = ShimHidElem(ref);
    return e ? e->cookie : 0;
}
__attribute__((visibility("default")))
int32_t IOHIDElementGetLogicalMin(IOHIDElementRef ref) {
    ShimHIDElemState *e = ShimHidElem(ref);
    return e ? e->def.logMin : 0;
}
__attribute__((visibility("default")))
int32_t IOHIDElementGetLogicalMax(IOHIDElementRef ref) {
    ShimHIDElemState *e = ShimHidElem(ref);
    return e ? e->def.logMax : 0;
}
__attribute__((visibility("default")))
CFArrayRef IOHIDElementGetChildren(IOHIDElementRef ref) { (void)ref; return NULL; }

/* ----- IOHIDValue ----- */
__attribute__((visibility("default")))
long IOHIDValueGetIntegerValue(IOHIDValueRef ref) {
    if (!ref) return 0;
    CFNumberRef n = (CFNumberRef)ref;
    if (CFGetTypeID((CFTypeRef)n) != CFNumberGetTypeID()) return 0;
    long long v = 0;
    CFNumberGetValue(n, kCFNumberLongLongType, &v);
    return (long)v;
}

// ---------------------------------------------------------------------------
// Faked GPU registry enumeration (IOService / IORegistry).
//
// The engine builds a GPU info table by enumerating IOKit services
// (IOServiceMatching -> IOServiceGetMatchingServices -> IOIteratorNext) and
// reads each service's device_type / model / name / IOClass. iOS sandboxes
// apps away from the real IOKit registry, so that enumeration comes back empty
// and the engine dereferences the null table. We present one fake GPU service
// for the classes the engine looks for (AppleARMIODevice, IOAccelerator) and
// answer its property queries.
//
// The engine then walks each service's CHILDREN to build the table it actually
// uses (IORegistryEntryGetChildIterator, then per child IOMatchCategory /
// CFBundleIdentifier / vendor-id / MetalPluginName / IOGLBundleName / model).
// A service with no children leaves that table empty, so the GPU node also
// carries one IOAccelerator child (SHIM_IOGPU_CHILD) carrying those properties.
//
// Everything here is CoreFoundation + mach only (no Foundation classes, no
// IOKit headers). IOKit handles are mach_port_t — a 32-bit unsigned int on
// arm64 — and io_object_t / io_iterator_t / io_service_t / io_registry_entry_t
// are all typedefs of it, so we model them as uint32_t. Handles are small
// non-zero sentinels that are never forwarded to the real IOKit (which would
// dereference them), so nothing can dangle; IOObjectRelease only frees our own
// iterator slots. Iterators hand out their single item exactly once.
// ---------------------------------------------------------------------------

typedef uint32_t ShimIOObject; /* io_object_t / io_iterator_t / io_service_t / io_registry_entry_t */

#define SHIM_IOGPU_ENTRY    ((ShimIOObject)0x1001) /* the fake GPU registry entry */
#define SHIM_IOPARENT_ENTRY ((ShimIOObject)0x1002) /* synthetic parent ("AppleARMIODevice" bus) */
#define SHIM_IOGPU_CHILD    ((ShimIOObject)0x1003) /* IOAccelerator child of the GPU node */
#define SHIM_IOIT_BASE      ((ShimIOObject)0x2000) /* iterator handles: base + slot + 1 */
#define SHIM_IOIT_MAX       32

/* kIOProviderClassKey is "IOProviderClass" (IOKit/IOKitKeys.h). IOServiceMatching
   stores the class name under it; the matching functions read it back. */
#define SHIM_IO_PROVIDER_CLASS_KEY CFSTR("IOProviderClass")

typedef struct { int inUse; ShimIOObject count; int emitted; ShimIOObject item; } ShimIoIterState;
static ShimIoIterState gShimIoIters[SHIM_IOIT_MAX];

static int ShimIoIterSlot(ShimIOObject it) {
    if (it <= SHIM_IOIT_BASE || it > SHIM_IOIT_BASE + SHIM_IOIT_MAX) return -1;
    return (int)(it - SHIM_IOIT_BASE - 1);
}

/* Allocate an iterator yielding `count` items (the first being `item`). */
static ShimIOObject ShimIoIterNew(ShimIOObject count, ShimIOObject item) {
    for (int i = 0; i < SHIM_IOIT_MAX; i++) {
        if (!gShimIoIters[i].inUse) {
            gShimIoIters[i].inUse = 1;
            gShimIoIters[i].count = count;
            gShimIoIters[i].emitted = 0;
            gShimIoIters[i].item = item;
            return SHIM_IOIT_BASE + (ShimIOObject)i + 1;
        }
    }
    return 0; /* table exhausted -> empty iterator */
}

/* The class name IOServiceMatching stored in a matching dictionary, or NULL. */
static CFStringRef ShimIoMatchClass(CFDictionaryRef m) {
    if (!m || CFGetTypeID(m) != CFDictionaryGetTypeID()) return NULL;
    CFTypeRef v = CFDictionaryGetValue(m, SHIM_IO_PROVIDER_CLASS_KEY);
    if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return NULL;
    return (CFStringRef)v;
}

static int ShimIoIsGpuClass(CFStringRef cls) {
    if (!cls) return 0;
    return CFStringCompare(cls, CFSTR("AppleARMIODevice"), 0) == kCFCompareEqualTo
        || CFStringCompare(cls, CFSTR("IOAccelerator"), 0) == kCFCompareEqualTo;
}

/* +1 owned value for a faked-GPU property, NULL for unknown keys.
   device_type is CFData (3 bytes "sgx"), not a CFString: the engine checks
   CFGetTypeID(v) == CFDataGetTypeID() then reads CFDataGetBytePtr and compares
   against "sgx" (strncasecmp). */
static CFTypeRef ShimIoGpuProp(CFStringRef key, CFAllocatorRef alloc) {
    if (!key || CFGetTypeID(key) != CFStringGetTypeID()) return NULL;
    if (CFStringCompare(key, CFSTR("device_type"), 0) == kCFCompareEqualTo) {
        static const UInt8 sgx[3] = { 's', 'g', 'x' };
        return CFDataCreate(alloc, sgx, (CFIndex)sizeof(sgx));
    }
    if (CFStringCompare(key, CFSTR("IOClass"), 0) == kCFCompareEqualTo ||
        CFStringCompare(key, CFSTR("IOObjectClass"), 0) == kCFCompareEqualTo)
        return CFStringCreateWithCString(alloc, "AGXAccelerator", kCFStringEncodingUTF8);
    if (CFStringCompare(key, CFSTR("model"), 0) == kCFCompareEqualTo)
        return CFStringCreateWithCString(alloc, "Apple M5", kCFStringEncodingUTF8);
    if (CFStringCompare(key, CFSTR("name"), 0) == kCFCompareEqualTo)
        return CFStringCreateWithCString(alloc, "AGXAccelerator", kCFStringEncodingUTF8);
    return NULL;
}

/* The IOAccelerator child's properties. The engine reads IOMatchCategory (must
   compare equal to the CFString "IOAccelerator"), CFBundleIdentifier, vendor-id
   (CFData, first 4 bytes little-endian), MetalPluginName, IOGLBundleName and
   model. +1 owned value, NULL for keys this node does not carry. */
static CFTypeRef ShimIoChildProp(CFStringRef key, CFAllocatorRef alloc) {
    if (!key || CFGetTypeID(key) != CFStringGetTypeID()) return NULL;
    if (CFStringCompare(key, CFSTR("IOMatchCategory"), 0) == kCFCompareEqualTo)
        return CFStringCreateWithCString(alloc, "IOAccelerator", kCFStringEncodingUTF8);
    if (CFStringCompare(key, CFSTR("CFBundleIdentifier"), 0) == kCFCompareEqualTo)
        return CFStringCreateWithCString(alloc, "com.apple.AGXAccelerator", kCFStringEncodingUTF8);
    if (CFStringCompare(key, CFSTR("vendor-id"), 0) == kCFCompareEqualTo) {
        static const UInt8 vid[4] = { 0x6b, 0x10, 0x00, 0x00 }; /* 0x106b, little-endian */
        return CFDataCreate(alloc, vid, (CFIndex)sizeof(vid));
    }
    if (CFStringCompare(key, CFSTR("MetalPluginName"), 0) == kCFCompareEqualTo)
        return CFStringCreateWithCString(alloc, "AGXMetalG16P", kCFStringEncodingUTF8);
    if (CFStringCompare(key, CFSTR("IOGLBundleName"), 0) == kCFCompareEqualTo)
        return CFStringCreateWithCString(alloc, "AGXG16PGLDriver.bundle", kCFStringEncodingUTF8);
    if (CFStringCompare(key, CFSTR("model"), 0) == kCFCompareEqualTo)
        return CFStringCreateWithCString(alloc, "Apple M5", kCFStringEncodingUTF8);
    return NULL;
}

__attribute__((visibility("default")))
CFMutableDictionaryRef IOServiceMatching(const char *name) {
    if (!name) return NULL;
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!d) return NULL;
    CFStringRef v = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    if (v) { CFDictionarySetValue(d, SHIM_IO_PROVIDER_CLASS_KEY, v); CFRelease(v); }
    SHIMLog(@"SHIM IOKit IOServiceMatching(%s)", name);
    return d;
}

__attribute__((visibility("default")))
kern_return_t IOServiceGetMatchingServices(mach_port_t mainPort, CFDictionaryRef matching, ShimIOObject *existing) {
    (void)mainPort;
    if (!existing) return KERN_FAILURE;
    int gpu = ShimIoIsGpuClass(ShimIoMatchClass(matching));
    *existing = ShimIoIterNew(gpu ? 1 : 0, SHIM_IOGPU_ENTRY);
    if (matching) CFRelease(matching); /* the real function consumes the dictionary */
    SHIMLog(@"SHIM IOKit GetMatchingServices gpu=%d iter=0x%x", gpu, *existing);
    return KERN_SUCCESS;
}

__attribute__((visibility("default")))
ShimIOObject IOServiceGetMatchingService(mach_port_t mainPort, CFDictionaryRef matching) {
    (void)mainPort;
    int gpu = ShimIoIsGpuClass(ShimIoMatchClass(matching));
    if (matching) CFRelease(matching);
    return gpu ? SHIM_IOGPU_ENTRY : 0;
}

__attribute__((visibility("default")))
ShimIOObject IOIteratorNext(ShimIOObject iterator) {
    int slot = ShimIoIterSlot(iterator);
    if (slot < 0 || !gShimIoIters[slot].inUse) return 0;
    if (gShimIoIters[slot].count > 0 && !gShimIoIters[slot].emitted) {
        gShimIoIters[slot].emitted = 1;
        return gShimIoIters[slot].item;
    }
    return 0;
}

__attribute__((visibility("default")))
kern_return_t IOObjectRelease(ShimIOObject object) {
    int slot = ShimIoIterSlot(object);
    if (slot >= 0) gShimIoIters[slot].inUse = 0; /* recycle the slot; GPU/parent are immortal */
    return KERN_SUCCESS;
}

__attribute__((visibility("default")))
kern_return_t IORegistryEntryCreateCFProperties(ShimIOObject entry, CFMutableDictionaryRef *properties,
                                                CFAllocatorRef alloc, uint32_t options) {
    (void)options;
    if (!properties) return KERN_FAILURE;
    if (!alloc) alloc = kCFAllocatorDefault;
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(alloc, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!d) { *properties = NULL; return KERN_FAILURE; }
    if (entry == SHIM_IOGPU_ENTRY) {
        static const struct { const char *k, *v; } props[] = {
            {"IOClass", "AGXAccelerator"}, {"IOObjectClass", "AGXAccelerator"},
            {"model", "Apple M5"}, {"name", "AGXAccelerator"},
        };
        for (unsigned i = 0; i < sizeof(props) / sizeof(props[0]); i++) {
            CFStringRef kk = CFStringCreateWithCString(alloc, props[i].k, kCFStringEncodingUTF8);
            CFStringRef vv = CFStringCreateWithCString(alloc, props[i].v, kCFStringEncodingUTF8);
            if (kk && vv) CFDictionarySetValue(d, kk, vv);
            if (kk) CFRelease(kk);
            if (vv) CFRelease(vv);
        }
        /* device_type is CFData, not a string pair: the engine CFDataGetTypeID-checks
           it and CFDataGetBytePtr-compares against "sgx". Reuse ShimIoGpuProp so this
           dictionary and the single-property accessors answer identically. */
        CFTypeRef dt = ShimIoGpuProp(CFSTR("device_type"), alloc);
        if (dt) {
            CFStringRef kk = CFStringCreateWithCString(alloc, "device_type", kCFStringEncodingUTF8);
            if (kk) { CFDictionarySetValue(d, kk, dt); CFRelease(kk); }
            CFRelease(dt);
        }
        SHIMLog(@"SHIM IOKit CreateCFProperties gpu node -> 5 props");
    } else if (entry == SHIM_IOGPU_CHILD) {
        static const struct { const char *k, *v; } cprops[] = {
            {"IOMatchCategory", "IOAccelerator"}, {"CFBundleIdentifier", "com.apple.AGXAccelerator"},
            {"MetalPluginName", "AGXMetalG16P"}, {"IOGLBundleName", "AGXG16PGLDriver.bundle"},
            {"model", "Apple M5"},
        };
        for (unsigned i = 0; i < sizeof(cprops) / sizeof(cprops[0]); i++) {
            CFStringRef kk = CFStringCreateWithCString(alloc, cprops[i].k, kCFStringEncodingUTF8);
            CFStringRef vv = CFStringCreateWithCString(alloc, cprops[i].v, kCFStringEncodingUTF8);
            if (kk && vv) CFDictionarySetValue(d, kk, vv);
            if (kk) CFRelease(kk);
            if (vv) CFRelease(vv);
        }
        /* vendor-id is CFData, not a string: 4 bytes, little-endian 0x106b. */
        CFTypeRef vid = ShimIoChildProp(CFSTR("vendor-id"), alloc);
        if (vid) {
            CFStringRef kk = CFStringCreateWithCString(alloc, "vendor-id", kCFStringEncodingUTF8);
            if (kk) { CFDictionarySetValue(d, kk, vid); CFRelease(kk); }
            CFRelease(vid);
        }
        SHIMLog(@"SHIM IOKit CreateCFProperties accelerator child -> 6 props");
    }
    /* Parent / unknown entries get an owned (empty) dictionary: callers CFRelease
       the result without a NULL check, so never hand back NULL here. */
    *properties = d;
    return KERN_SUCCESS;
}

__attribute__((visibility("default")))
CFTypeRef IORegistryEntrySearchCFProperty(ShimIOObject entry, const char *plane, CFStringRef key,
                                          CFAllocatorRef alloc, uint32_t options) {
    (void)plane; (void)options;
    if (entry == SHIM_IOGPU_ENTRY) return ShimIoGpuProp(key, alloc ? alloc : kCFAllocatorDefault);
    if (entry == SHIM_IOGPU_CHILD) return ShimIoChildProp(key, alloc ? alloc : kCFAllocatorDefault);
    return NULL; /* parent / unknown: no such property */
}

__attribute__((visibility("default")))
kern_return_t IORegistryEntryGetChildIterator(ShimIOObject entry, const char *plane, ShimIOObject *iterator) {
    (void)plane;
    if (!iterator) return KERN_FAILURE;
    if (entry == SHIM_IOPARENT_ENTRY) {
        *iterator = ShimIoIterNew(1, SHIM_IOGPU_ENTRY); /* the GPU is this bus's child */
    } else if (entry == SHIM_IOGPU_ENTRY) {
        /* The engine reads IOMatchCategory / vendor-id / MetalPluginName / … off the
           GPU node's children; without one its GPU table stays empty. */
        *iterator = ShimIoIterNew(1, SHIM_IOGPU_CHILD);
    } else {
        *iterator = ShimIoIterNew(0, 0); /* the accelerator child and everything else: no children */
    }
    return KERN_SUCCESS;
}

__attribute__((visibility("default")))
kern_return_t IORegistryEntryGetParentEntry(ShimIOObject entry, const char *plane, ShimIOObject *parent) {
    (void)plane;
    if (!parent) return KERN_FAILURE;
    if (entry == SHIM_IOGPU_ENTRY) *parent = SHIM_IOPARENT_ENTRY;
    else if (entry == SHIM_IOGPU_CHILD) *parent = SHIM_IOGPU_ENTRY;
    else *parent = 0;
    return KERN_SUCCESS;
}

__attribute__((visibility("default")))
kern_return_t IORegistryEntryGetRegistryEntryID(ShimIOObject entry, uint64_t *entryID) {
    if (!entryID) return KERN_FAILURE;
    /* Stable, non-zero, and distinct per node: the engine stores this in its table. */
    if (entry == SHIM_IOGPU_ENTRY) *entryID = (uint64_t)0x1001;
    else if (entry == SHIM_IOGPU_CHILD) *entryID = (uint64_t)0x1003;
    else *entryID = (uint64_t)entry;
    return KERN_SUCCESS;
}

// Some apps ask IOService:/ for IOPlatformUUID and CFRelease the result without a NULL check.
// iOS exposes no IOPlatformUUID on that node, so hand back a stable owned CFString.
// For the faked GPU node we answer our own property table and never forward the fake handle
// to the real IOKit; other entries fall through to the real implementation (original behavior).
__attribute__((visibility("default")))
CFTypeRef IORegistryEntryCreateCFProperty(ShimIOObject entry, CFStringRef key, CFAllocatorRef alloc, uint32_t options) {
    if (key && CFGetTypeID(key) == CFStringGetTypeID() &&
        CFStringCompare(key, CFSTR("IOPlatformUUID"), 0) == kCFCompareEqualTo) {
        return CFStringCreateWithCString(alloc ? alloc : kCFAllocatorDefault,
            "8F5A2E0C-6B7D-4A1E-9C3F-2D8B1E7A4C90", kCFStringEncodingUTF8);
    }
    if (entry == SHIM_IOGPU_ENTRY) {
        SHIMLog(@"SHIM IOKit CreateCFProperty gpu node key=%@", key);
        return ShimIoGpuProp(key, alloc ? alloc : kCFAllocatorDefault);
    }
    if (entry == SHIM_IOGPU_CHILD) return ShimIoChildProp(key, alloc ? alloc : kCFAllocatorDefault);
    if (entry == SHIM_IOPARENT_ENTRY) return NULL;
    static CFTypeRef (*real)(uint32_t, CFStringRef, CFAllocatorRef, uint32_t);
    if (!real) {
        void *h = dlopen("/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit", RTLD_LAZY);
        if (h) real = dlsym(h, "IORegistryEntryCreateCFProperty");
    }
    return real ? real(entry, key, alloc, options) : NULL;
}
