// Minimal AppKit implemented on UIKit. A converted macOS binary binds its AppKit
// symbols (classes, NSApp, NSApplicationMain) to this library instead of AppKit.
// Unknown selectors on shim classes are logged once and return 0, so we can see
// what a real app needs next.
#import "shimlog.h"
#import <UIKit/UIKit.h>

#import <GameController/GameController.h>
#import <sys/mman.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CADisplayLink.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <crt_externs.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <execinfo.h>
#import <signal.h>

@class NSWindow, NSView, NSViewController;

static void shim_atexit(void)
{
    SHIMLog(@"SHIM atexit called");
    void *frames[64];
    int n = backtrace(frames, 64);
    for (int i = 0; i < n && i < 24; i++) {
        Dl_info info;
        const char *fn = "?";
        if (dladdr(frames[i], &info)) {
            if (info.dli_sname) fn = info.dli_sname;
            SHIMLog(@"SHIM atexit frame %d: %s %s +0x%lx", i, info.dli_fname ? info.dli_fname : "?", fn,
                  (unsigned long)(info.dli_fbase ? (char *)frames[i] - (char *)info.dli_fbase : 0));
        }
    }
}
__attribute__((constructor)) static void shim_install_atexit(void) { atexit(shim_atexit); }

// MARK: Uncaught ObjC exception reporting (card 16a)
// An uncaught NSException (or an ObjC exception escaping a converted engine's
// C++ boundary) terminates the process through the system handler, which only
// writes the system .ips. The shim installs its own handler that logs the
// exception name/reason and the call stack to stderr plus the same
// Documents/shim_crash.log the signal path writes, then chains to the previous
// handler so existing behaviour (and any app-installed handler) is preserved.
// Normal execution is untouched: the handler only runs when an exception is
// actually uncaught, and it never changes the exception's propagation.
static NSUncaughtExceptionHandler *gShimPrevUncaughtHandler;

static void ShimWriteCrashReport(NSString *text) {
    // Same report file as the signal handler (libSystem.m) so all shim crash
    // evidence lands in one place inside the app container.
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shim_crash.log"];
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:[path stringByDeletingLastPathComponent]]) {
        [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if (![fm fileExistsAtPath:path]) [data writeToFile:path atomically:NO];
    else {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
    }
}

static void ShimUncaughtExceptionHandler(NSException *exc) {
    NSString *name = exc.name ?: @"NSException";
    NSString *reason = exc.reason ?: @"(no reason)";
    NSArray<NSString *> *symbols = [exc callStackSymbols] ?: @[];
    NSString *header = [NSString stringWithFormat:@"SHIM UNCAUGHT EXCEPTION %@: %@\n", name, reason];
    NSMutableString *body = [NSMutableString stringWithString:header];
    for (NSUInteger i = 0; i < symbols.count && i < 32; i++)
        [body appendFormat:@"  #%lu %@\n", (unsigned long)i, symbols[i]];
    fputs(header.UTF8String, stderr);
    for (NSUInteger i = 0; i < symbols.count && i < 32; i++)
        fputs([symbols[i] UTF8String], stderr);
    fflush(stderr);
    ShimWriteCrashReport(body);
    // Chain to the previous handler (if any) so nothing is swallowed.
    if (gShimPrevUncaughtHandler) gShimPrevUncaughtHandler(exc);
}

__attribute__((constructor)) static void ShimInstallUncaughtExceptionHandler(void) {
    gShimPrevUncaughtHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(ShimUncaughtExceptionHandler);
}

__attribute__((visibility("default"))) id NSApp = nil;
__attribute__((visibility("default"))) NSString *const NSApplicationDidFinishLaunchingNotification = @"NSApplicationDidFinishLaunchingNotification";
__attribute__((visibility("default"))) NSString *const NSApplicationWillFinishLaunchingNotification = @"NSApplicationWillFinishLaunchingNotification";

static NSMutableArray<NSWindow *> *gWindows;
static UIViewController *gRootVC;
static UIWindow *gWindow;

// Native text input bridge (implementation in the bridge section below).
static id gShimTextClient;  // engine-side text client: insertText:replacementRange:
static void ShimTextBridgeAttach(id client, NSString *via);
static void ShimTextBridgeDetach(void);
static BOOL ShimIsTextClient(id v);

// Debug size simulation (card 15d): when gShimSimSizeActive is set, every
// shim-side geometry query (ShimScreenBounds / ShimDisplayScale) returns the
// simulated logical point size instead of the live window/scene bounds. Set
// only by the "sizesim <w> <h>" debug command, cleared by "sizesim reset".
// The real UIKit window is never touched, so the simulation is reversible.
static CGSize gShimSimSize;
static BOOL gShimSimSizeActive = NO;
static CGFloat gShimSimScaleOverride = 0;
// Save slots: store real window/rootVC geometry before simulation so that
// ShimSceneClearSimSize can restore it. Without this, ShimSceneResizeNotify
// writes the simulated size into gWindow.frame/bounds and gRootVC.view, and
// after clearing the flag ShimScreenBounds() reads back the polluted values
// instead of the real ones (card 15e root cause, fix 15f).
static CGRect gShimSimSavedWindowFrame, gShimSimSavedWindowBounds;
static CGRect gShimSimSavedRootFrame, gShimSimSavedRootBounds;
static BOOL gShimSimSavedValid = NO;
static void ShimSceneSetSimSize(CGFloat w, CGFloat h) {
    // Save the real geometry before activating simulation. Only save when
    // transitioning from inactive to active (avoids overwriting with already-
    // simulated values on repeated calls).
    if (!gShimSimSizeActive && gWindow) {
        gShimSimSavedWindowFrame = gWindow.frame;
        gShimSimSavedWindowBounds = gWindow.bounds;
        if (gRootVC && gRootVC.view) {
            gShimSimSavedRootFrame = gRootVC.view.frame;
            gShimSimSavedRootBounds = gRootVC.view.bounds;
        }
        gShimSimSavedValid = YES;
    }
    gShimSimSize = CGSizeMake(w, h);
    gShimSimSizeActive = YES;
}
static void ShimSceneClearSimSize(void) {
    gShimSimSizeActive = NO;
    gShimSimSize = CGSizeZero;
    gShimSimScaleOverride = 0;
    // Restore the real geometry that was saved when simulation started.
    // This must happen before the caller reads ShimScreenBounds() again,
    // so that the reset path fans out the true window size (1376x1032).
    if (gShimSimSavedValid && gWindow) {
        gWindow.frame = gShimSimSavedWindowFrame;
        gWindow.bounds = gShimSimSavedWindowBounds;
        if (gRootVC && gRootVC.view) {
            gRootVC.view.frame = gShimSimSavedRootFrame;
            gRootVC.view.bounds = gShimSimSavedRootBounds;
        }
    }
    gShimSimSavedValid = NO;
}

static CGRect ShimScreenBounds(void) {
    if (gShimSimSizeActive) return CGRectMake(0, 0, gShimSimSize.width, gShimSimSize.height);
    if (gWindow) {
        CGRect b = gWindow.bounds;
        if (b.size.width > 0 && b.size.height > 0) return b;
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        UIWindow *w = ws.keyWindow ?: ws.windows.firstObject;
        CGRect b = w ? w.bounds : ws.coordinateSpace.bounds;
        if (b.size.width > 0 && b.size.height > 0) return b;
    }
    CGRect b = UIScreen.mainScreen.bounds;
    if (b.size.width > 0 && b.size.height > 0) return b;
    return CGRectMake(0, 0, 1376, 1032);
}

// Mac applications expect a point-based screen whose backing store is scaled by
// backingScaleFactor.  The game instead sizes its renderer and UI from the
// display mode: with a 2752x2064 pixel display it wants to lay out in those
// same units (scale = displayModeWidth / NSScreen.frame.width must be 1).
// Keep the UIKit host view in points (1376x1032) and expose the pixel-sized
// coordinate space to the game; touch coordinates are multiplied by the same
// display scale before being delivered as AppKit events.
static CGFloat ShimDisplayScale(void) {
    if (gShimSimScaleOverride > 0) return gShimSimScaleOverride;
    if (gRootVC) {
        CGFloat s = gRootVC.view.traitCollection.displayScale;
        if (s > 0) return s;
    }
    CGFloat s = UIScreen.mainScreen.scale;
    return s > 0 ? s : 2.0;
}

static CGRect ShimLogicalScreenBounds(void) {
    CGRect b = ShimScreenBounds();
    CGFloat s = ShimDisplayScale();
    return CGRectMake(0, 0, b.size.width * s, b.size.height * s);
}

static id ShimMissing(id self, SEL _cmd, ...) { return nil; }
static id ShimMissingInit(id self, SEL _cmd, ...) { return self; }  // a nil init would drop the object

static BOOL ShimResolve(Class cls, SEL sel, BOOL isClass) {
    SHIMLog(@"SHIM MISSING %c[%@ %@]", isClass ? '+' : '-', NSStringFromClass(cls), NSStringFromSelector(sel));
    BOOL init = !isClass && [NSStringFromSelector(sel) hasPrefix:@"init"];
    class_addMethod(isClass ? object_getClass(cls) : cls, sel, (IMP)(init ? ShimMissingInit : ShimMissing), "@@:");
    return YES;
}

#define SHIM_RESOLVE \
    + (BOOL)resolveInstanceMethod:(SEL)sel { return [super resolveInstanceMethod:sel] || ShimResolve(self, sel, NO); } \
    + (BOOL)resolveClassMethod:(SEL)sel { return [super resolveClassMethod:sel] || ShimResolve(self, sel, YES); }

// MARK: NSEvent

typedef NS_ENUM(NSUInteger, NSEventType) {
    NSEventTypeLeftMouseDown = 1, NSEventTypeLeftMouseUp = 2, NSEventTypeRightMouseDown = 3, NSEventTypeRightMouseUp = 4,
    NSEventTypeMouseMoved = 5, NSEventTypeLeftMouseDragged = 6, NSEventTypeRightMouseDragged = 7,
    NSEventTypeKeyDown = 10, NSEventTypeKeyUp = 11, NSEventTypeFlagsChanged = 12,
    NSEventTypeRotate = 18, NSEventTypeScrollWheel = 22,
    NSEventTypeMagnify = 30, NSEventTypeSmartMagnify = 32,
};

@interface NSEvent : NSObject
@property NSEventType type;
@property CGPoint locationInWindow;
@property NSTimeInterval timestamp;
@property (weak) NSWindow *window;
@property NSInteger clickCount, buttonNumber;
@property NSUInteger modifierFlags;
@property unsigned short keyCode;
@property (copy) NSString *characters, *charactersIgnoringModifiers;
@property BOOL isARepeat, hasPreciseScrollingDeltas;
@property CGFloat scrollingDeltaX, scrollingDeltaY, deltaX, deltaY;
@property CGFloat magnification;
@property float rotation;
@property NSUInteger phase, momentumPhase;
@end

static NSMutableArray *gMonitors;  // {mask, handler}
static NSUInteger gModifiers;
static CGPoint gMouse;

@implementation NSEvent
SHIM_RESOLVE
+ (id)addLocalMonitorForEventsMatchingMask:(uint64_t)mask handler:(NSEvent *(^)(NSEvent *))handler {
    if (!gMonitors) gMonitors = [NSMutableArray new];
    id token = @[@(mask), [handler copy]];
    [gMonitors addObject:token];
    return token;
}
+ (id)addGlobalMonitorForEventsMatchingMask:(uint64_t)mask handler:(id)handler { return [NSObject new]; }
+ (void)removeMonitor:(id)token { [gMonitors removeObject:token]; }
+ (void)setMouseCoalescingEnabled:(BOOL)flag {}
+ (BOOL)isMouseCoalescingEnabled { return YES; }
+ (NSUInteger)modifierFlags { return gModifiers; }
+ (CGPoint)mouseLocation { return gMouse; }
+ (NSUInteger)pressedMouseButtons { return 0; }
- (CGFloat)deltaZ { return 0; }
- (id)subtype { return nil; }
- (NSUInteger)subtype_ { return 0; }
- (BOOL)isDirectionInvertedFromDevice { return NO; }
@end

// MARK: NSWorkspace / NSRunningApplication
// No Man's Sky listens on the workspace notification center for its own activation and
// ignores input until it hears it. Activation is posted from the scene lifecycle below.

__attribute__((visibility("default"))) NSString *const NSWorkspaceDidActivateApplicationNotification = @"NSWorkspaceDidActivateApplicationNotification";
__attribute__((visibility("default"))) NSString *const NSWorkspaceDidDeactivateApplicationNotification = @"NSWorkspaceDidDeactivateApplicationNotification";
__attribute__((visibility("default"))) NSString *const NSWorkspaceApplicationKey = @"NSWorkspaceApplicationKey";

@interface NSRunningApplication : NSObject
@end
@implementation NSRunningApplication
SHIM_RESOLVE
+ (instancetype)currentApplication { static id app; static dispatch_once_t once; dispatch_once(&once, ^{ app = [self new]; }); return app; }
- (pid_t)processIdentifier { return getpid(); }
- (NSString *)bundleIdentifier { return NSBundle.mainBundle.bundleIdentifier; }
- (NSString *)localizedName { return NSProcessInfo.processInfo.processName; }
- (BOOL)isActive { return UIApplication.sharedApplication.applicationState == UIApplicationStateActive; }
- (BOOL)isHidden { return UIApplication.sharedApplication.applicationState == UIApplicationStateBackground; }
- (BOOL)activateWithOptions:(NSUInteger)options { return YES; }
@end

@interface NSWorkspace : NSObject
@end
@implementation NSWorkspace
SHIM_RESOLVE
+ (instancetype)sharedWorkspace { static id ws; static dispatch_once_t once; dispatch_once(&once, ^{ ws = [self new]; }); return ws; }
- (NSNotificationCenter *)notificationCenter { static NSNotificationCenter *c; static dispatch_once_t once; dispatch_once(&once, ^{ c = [NSNotificationCenter new]; }); return c; }
- (NSRunningApplication *)frontmostApplication { return NSRunningApplication.currentApplication; }
- (NSArray *)runningApplications { return @[NSRunningApplication.currentApplication]; }
@end

// One lock serializes both directions of the notification-center mutation
// race: hook-forwarded observer registrations and the shim's own notification
// posts (activation / window-key / controller replays). A post racing a
// registration while CoreFoundation lazily initializes the center tears its
// dependent-notification state (cold-start crash: CFSetGetValue -> objc_msgSend(0x10)).
static id gAddObserverLock;

static void ShimWorkspaceActivation(BOOL active) {
    @synchronized (gAddObserverLock) {
        [NSWorkspace.sharedWorkspace.notificationCenter
            postNotificationName:active ? NSWorkspaceDidActivateApplicationNotification : NSWorkspaceDidDeactivateApplicationNotification
                          object:NSWorkspace.sharedWorkspace
                        userInfo:@{NSWorkspaceApplicationKey: NSRunningApplication.currentApplication}];
    }
}

// MARK: late observers
// Mac games often register for window-key / app-active notifications in their own frame loop,
// after the window already became key (on macOS that happens later). Tell such late observers
// the current state once, as if it had just happened (No Man's Sky: focus flag from DidBecomeKey).
//
// Registration thread safety: engine threads register from wherever they run, and
// concurrent registration while CoreFoundation lazily initializes the notification
// center races inside CFSet (cold-start crash: _CFXNotificationRegisterObserver ->
// CFSetGetValue -> CFHash -> objc_msgSend(0x10)). Serialize every forwarded
// registration on one lock (exception-safe, re-entrant) and drop malformed input,
// so no caller can take the process down through this hook.
static IMP gAddObserver;
static void ShimAddObserver(NSNotificationCenter *self, SEL _cmd, id observer, SEL sel, NSString *name, id object) {
    if (!observer || !sel) return;  // malformed input: never register, never forward
    @synchronized (gAddObserverLock) {
    ((void (*)(id, SEL, id, SEL, id, id))gAddObserver)(self, _cmd, observer, sel, name, object);
    }
    if (self != NSNotificationCenter.defaultCenter || !name || !gWindows.count) return;
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
    NSWindow *w = gWindows.lastObject;
    id sender = nil;
    if ([name isEqualToString:@"NSWindowDidBecomeKeyNotification"] || [name isEqualToString:@"NSWindowDidBecomeMainNotification"]) sender = w;
    else if ([name isEqualToString:@"NSApplicationDidBecomeActiveNotification"]) sender = NSApp;
    if (!sender || (object && object != sender)) return;
    SHIMLog(@"SHIM late observer for %@: delivering current state", name);
    __weak id weakObserver = observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        id o = weakObserver;
        if (o) ((void (*)(id, SEL, id))objc_msgSend)(o, sel, [NSNotification notificationWithName:name object:sender]);
    });
}
// Inert observer used once at load time to force the default notification
// center's lazy initialization to complete on this single (pre-main) thread.
@interface ShimPreInitObserver : NSObject
+ (instancetype)shared;
- (void)shimPreInitNoop:(NSNotification *)n;
@end
@implementation ShimPreInitObserver
+ (instancetype)shared { static id o; static dispatch_once_t once; dispatch_once(&once, ^{ o = [self new]; }); return o; }
- (void)shimPreInitNoop:(NSNotification *)n {}
@end

__attribute__((constructor)) static void HookLateObservers(void) {
    gAddObserverLock = [NSObject new];  // dedicated lock token, created before the hook is installed
    gAddObserver = method_setImplementation(class_getInstanceMethod(NSNotificationCenter.class, @selector(addObserver:selector:name:object:)), (IMP)ShimAddObserver);
    // The cold-start crash is a race inside CoreFoundation's lazy
    // notification-center initialization: a registration that runs while the
    // center's dependent-notification state is half-built dereferences
    // garbage. Hook-level serialization cannot help when the racing caller
    // bypasses the hook (UIKit/Foundation register through CF directly).
    // Completing one registration here — single-threaded, before any engine
    // thread starts — builds that state once, so every later registration
    // (engine or internal) finds it initialized and never races. The
    // observer itself is inert.
    [[NSNotificationCenter defaultCenter] addObserver:[ShimPreInitObserver shared] selector:@selector(shimPreInitNoop:) name:nil object:nil];
}

// MARK: NSResponder / NSView

@interface NSResponder : NSObject
@property (nonatomic, weak) NSResponder *nextResponder;
@end
@implementation NSResponder
SHIM_RESOLVE
// Unhandled events go up the responder chain (view -> superview -> window), as in AppKit.
#define SHIM_FORWARD(sel) - (void)sel(NSEvent *)e { SHIMLog(@"SHIM fwd %s from=%@ to=%@ resp=%d", #sel, NSStringFromClass([self class]), NSStringFromClass([self.nextResponder class]), (int)[self.nextResponder respondsToSelector:@selector(sel)]); [self.nextResponder sel e]; }
SHIM_FORWARD(mouseDown:) SHIM_FORWARD(mouseUp:) SHIM_FORWARD(mouseDragged:) SHIM_FORWARD(mouseMoved:)
SHIM_FORWARD(scrollWheel:) SHIM_FORWARD(keyDown:) SHIM_FORWARD(keyUp:) SHIM_FORWARD(flagsChanged:)
SHIM_FORWARD(rightMouseDown:) SHIM_FORWARD(rightMouseUp:) SHIM_FORWARD(rightMouseDragged:)
SHIM_FORWARD(magnifyWithEvent:) SHIM_FORWARD(rotateWithEvent:) SHIM_FORWARD(smartMagnifyWithEvent:)
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)becomeFirstResponder { return YES; }
- (BOOL)resignFirstResponder { return YES; }
@end

static void ShimDispatch(NSEvent *e);

// Per-app touch compatibility selected by convert_app.py --touch-gestures map.
// "map" games zoom with the mouse wheel and pan with a left-button drag, so map pinch
// to the wheel and a two-finger drag to a left-button drag.  The default mode
// emits the standard AppKit magnify/rotate/smart-magnify events instead.
static BOOL ShimTouchMapMode(void) {
    static BOOL map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id value = [NSBundle.mainBundle objectForInfoDictionaryKey:@"SHIMTouchGestures"];
        map = [value isKindOfClass:NSString.class] && [value isEqualToString:@"map"];
    });
    return map;
}

// Opt-in engine pointer touch (convert_app.py --engine-touch, plist SHIMTouchPointer).
// An app's own input dispatcher may already know touch: it owns a touch manager and
// takes pointer events (types 35/34/36).  Feed it those from UITouch and leave
// UIKit's mouse/gesture translation out of the way; the app's UI and touch manager
// then run their native touch branches.  Off by default so apps without such a
// dispatcher keep the old mouse translation.
static BOOL ShimTouchPointerMode(void) {
    static BOOL on;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id value = [NSBundle.mainBundle objectForInfoDictionaryKey:@"SHIMTouchPointer"];
        on = [value isKindOfClass:NSNumber.class] ? [value boolValue]
           : ([value isKindOfClass:NSString.class] && [value length] > 0 && ![value isEqualToString:@"0"]);
    });
    return on;
}

@interface ShimHostView : UIView <UIGestureRecognizerDelegate>
@property (weak) NSView *nsView;
@property BOOL pointerInside;
@property (nonatomic) BOOL longPressFired;  // set while a hold's right click stands in for this touch's left press
@property (nonatomic) BOOL leftDown;
@property (nonatomic) NSUInteger touchCount;
@property (nonatomic) BOOL multiTouch;
@property (nonatomic) BOOL pinching;
@property (nonatomic) BOOL rotating;
@property (nonatomic) BOOL panActive;
@property (nonatomic) BOOL panDown;
@property (nonatomic) CGFloat lastPinchScale;
@property (nonatomic) CGFloat lastRotation;
- (void)shimPtrFlushUndecided:(BOOL)heldOnly;
- (void)shimPtrTapAt:(CGPoint)p tapCount:(NSUInteger)tapCount;
- (void)shimPtrFeedTouch:(void *)key phase:(int)phase at:(CGPoint)p tapCount:(NSUInteger)tapCount;
@end

@interface NSView : NSResponder
@property (nonatomic) CGRect frame;
@property (nonatomic) BOOL wantsLayer;
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, weak) NSWindow *window;
@property (nonatomic, readonly) ShimHostView *hostView;
@property (nonatomic, weak) NSView *superview;
@property (nonatomic, readonly) NSMutableArray<NSView *> *shimSubviews;
@end

@implementation NSView
SHIM_RESOLVE
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super init])) {
        _frame = frame;
        _hostView = [[ShimHostView alloc] initWithFrame:frame];
        _hostView.nsView = self;
    }
    return self;
}
- (instancetype)init { return [self initWithFrame:CGRectZero]; }
- (CGRect)bounds { return CGRectMake(0, 0, _frame.size.width, _frame.size.height); }
// NSView frames are in the game's logical (pixel-sized) coordinate space,
// while the backing UIKit host view stays in screen points.
- (void)setFrame:(CGRect)frame {
    _frame = frame;
    if (_hostView.superview) {
        CGFloat s = ShimDisplayScale();
        _hostView.frame = CGRectMake(frame.origin.x / s, frame.origin.y / s, frame.size.width / s, frame.size.height / s);
    }
}
- (void)setLayer:(CALayer *)layer {
    [_layer removeFromSuperlayer];
    _layer = layer;
    layer.frame = _hostView.bounds;
    if ([layer isKindOfClass:CAMetalLayer.class]) {
        layer.opaque = YES;  // lets iOS skip blending the game's frames
        // Metal HUD follows one layer; pin it to each layer that actually goes on screen.
        if ([NSBundle.mainBundle.infoDictionary[@"MetalHudEnabled"] boolValue])
            ((CAMetalLayer *)layer).developerHUDProperties = @{@"mode": @"default"};
    }
    [_hostView.layer addSublayer:layer];
}
- (void)setWantsLayer:(BOOL)flag {
    _wantsLayer = flag;
    if (flag && !_layer)  // AppKit asks the view for its backing layer (Unity returns a CAMetalLayer)
        self.layer = [self respondsToSelector:@selector(makeBackingLayer)]
            ? ((CALayer *(*)(id, SEL))objc_msgSend)(self, @selector(makeBackingLayer)) : [CALayer layer];
}
- (CGPoint)convertPoint:(CGPoint)p fromView:(NSView *)view { return p; }  // single full-window content view
- (CGPoint)convertPoint:(CGPoint)p toView:(NSView *)view { return p; }
// View hierarchy (No Man's Sky adds its Gainput input view on top of the Metal view).
- (NSArray<NSView *> *)subviews { return _shimSubviews ? [_shimSubviews copy] : @[]; }
- (void)addSubview:(NSView *)v {
    if (!_shimSubviews) _shimSubviews = [NSMutableArray new];
    [v removeFromSuperview];
    [_shimSubviews addObject:v];
    v.superview = self;
    v.hostView.userInteractionEnabled = NO;  // touches stay with the window's host view
    CGFloat s = ShimDisplayScale();
    v.hostView.frame = CGRectMake(v.frame.origin.x / s, v.frame.origin.y / s, v.frame.size.width / s, v.frame.size.height / s);
    [_hostView addSubview:v.hostView];
    if (ShimIsTextClient(v)) ShimTextBridgeAttach(v, @"addSubview");  // engine added its text-input client
}
- (void)removeFromSuperview {
    if (self == gShimTextClient) ShimTextBridgeDetach();  // engine removed its text-input client
    [_superview.shimSubviews removeObject:self];
    _superview = nil;
    [_hostView removeFromSuperview];
}
- (NSWindow *)window { return _window ?: _superview.window; }
- (NSResponder *)nextResponder { return [super nextResponder] ?: (_superview ?: (NSResponder *)self.window); }
- (void)setAutoresizesSubviews:(BOOL)flag {}
- (BOOL)isHidden { return _hostView.hidden; }
- (void)setHidden:(BOOL)h { _hostView.hidden = h; }
// Deepest visible subview containing p (in this view's coordinates), topmost first.
- (NSView *)hitTest:(CGPoint)p {
    if (!CGRectContainsPoint(self.bounds, p) || self.isHidden) return nil;
    for (NSView *v in _shimSubviews.reverseObjectEnumerator) {
        NSView *h = [v hitTest:CGPointMake(p.x - v.frame.origin.x, p.y - v.frame.origin.y)];
        if (h) return h;
    }
    return self;
}
// The platform text system routes key events to the first responder through
// -[NSView interpretKeyEvents:]; SDL's cocoa backend calls it on its field
// editor when text input is active. Forward self-inserting characters to the
// receiver's own text-client contract so hardware keyboards produce text
// through the engine's existing path. Control characters are skipped: they
// arrive (and are handled) as key events.
- (void)interpretKeyEvents:(NSArray<NSEvent *> *)events {
    for (NSEvent *e in events) {
        NSString *s = e.characters;
        if (s.length == 0) continue;
        unichar c = [s characterAtIndex:0];
        if (c < 0x20 || c == 0x7f) continue;
        if (class_getInstanceMethod(object_getClass(self), @selector(insertText:replacementRange:)))
            ((void (*)(id, SEL, id, NSRange))objc_msgSend)(self, @selector(insertText:replacementRange:), s, NSMakeRange(0, 0));
    }
}
- (void)setNeedsDisplay:(BOOL)flag {}
- (void)setLayerContentsRedrawPolicy:(NSInteger)policy {}
- (CALayer *)makeBackingLayer { return [CALayer layer]; }
- (void)setAutoresizingMask:(NSUInteger)mask {}
- (void)addTrackingArea:(id)area {}
- (void)removeTrackingArea:(id)area {}
- (NSArray *)trackingAreas { return @[]; }
- (BOOL)isFlipped { return NO; }
@end

@interface NSViewController : NSResponder
@property (nonatomic, strong) NSView *view;
@end

@implementation NSViewController
SHIM_RESOLVE
- (NSView *)view {
    if (!_view) {
        [self loadView];
        if (!_view) _view = [NSView new];
        if ([self respondsToSelector:@selector(viewDidLoad)]) [self performSelector:@selector(viewDidLoad)];
    }
    return _view;
}
- (void)loadView {}
@end


#pragma mark - SDL touch injection: feed the engine's own SDL touch subsystem with real UITouch data
#define SHIM_SDL_TOUCH_ID 0x5344494CULL   /* our own touch device id (not SDL_MOUSE_TOUCHID) */
static int shimSdlTouchDeviceAdded;
static void ShimSDLTouchEmit(int phase, float x, float y, long long fid)   /* 0=down 1=move 2=up */
{
    uintptr_t hdr = (uintptr_t)_dyld_get_image_header(0);
    if (!hdr) return;
    typedef int (*ShimAddFn)(long long, int, const char *);
    typedef int (*ShimTouchFn)(long long, long long, void *, int, float, float, float);
    typedef int (*ShimMotionFn)(long long, long long, void *, float, float, float);
    ShimAddFn add = (ShimAddFn)(hdr + 0x40ade8UL);            /* SDL_AddTouch */
    ShimTouchFn touch = (ShimTouchFn)(hdr + 0x40aeecUL);      /* SDL_SendTouch */
    ShimMotionFn motion = (ShimMotionFn)(hdr + 0x40b30cUL);   /* SDL_SendTouchMotion */
    if (!shimSdlTouchDeviceAdded) {
        shimSdlTouchDeviceAdded = 1;
        int r = add((long long)SHIM_SDL_TOUCH_ID, 0 /* SDL_TOUCH_DEVICE_DIRECT */, "shim-uitouch");
        SHIMLog(@"SHIM sdl touch device added rc=%d", r);
    }
    int rc;
    if (phase == 0) rc = touch((long long)SHIM_SDL_TOUCH_ID, fid, NULL, 1, x, y, 1.0f);
    else if (phase == 1) rc = motion((long long)SHIM_SDL_TOUCH_ID, fid, NULL, x, y, 1.0f);
    else rc = touch((long long)SHIM_SDL_TOUCH_ID, fid, NULL, 0, x, y, 0.0f);
    SHIMLog(@"SHIM sdl touch phase=%d x=%.3f y=%.3f rc=%d", phase, x, y, rc);
}
static void ShimSDLTouchFeed(UITouch *t, UIView *v, int phase)   /* 0=down 1=move 2=up */
{
    CGPoint p = [t locationInView:v];
    CGSize sz = v.bounds.size;
    if (sz.width <= 0 || sz.height <= 0) return;
    ShimSDLTouchEmit(phase, (float)(p.x / sz.width), (float)(p.y / sz.height), (long long)(uintptr_t)t);
}

// ---------------------------------------------------------------------------
// Native touch: feed an app's own pointer events (35 down / 34 update / 36 up)
// into its input dispatcher, so its touch managers and native touch UI branches
// run as they do on the iPad build. Offsets are from the main image base (arm64
// executable) for one engine build:
//   dispatcher  image+0xaf4e1c   f(void *uiManager, void *event)
//   uiManager   *(void**)(image+0xd403ca8)
//   touch count *(uint32_t*)(image+0xd405088)
//   event       0x24 bytes: int16 x@0, int16 y@2, int32 touchId@4,
//               float normX@0x18, float normY@0x1c, uint8 type@0x20
// ---------------------------------------------------------------------------
static void *gShimPtrTouches[8];
static int gShimPtrIds[8];
static int gShimPtrNextId = 1;
static int ShimPointerTouchId(void *t, int release) {
    for (int i = 0; i < 8; i++) {
        if (gShimPtrTouches[i] == t) {
            int id = gShimPtrIds[i];
            if (release) { gShimPtrTouches[i] = nil; gShimPtrIds[i] = 0; }
            return id;
        }
    }
    if (release) return -1;
    for (int i = 0; i < 8; i++) {
        if (!gShimPtrTouches[i]) {
            gShimPtrTouches[i] = t;
            gShimPtrIds[i] = gShimPtrNextId++;
            if (gShimPtrNextId <= 0 || gShimPtrNextId > 0x7ffff0) gShimPtrNextId = 1;
            return gShimPtrIds[i];
        }
    }
    return -1;
}
static void ShimNativePointerEvent(int type, int touchId, float nx, float ny) {
    uintptr_t base = (uintptr_t)_dyld_get_image_header(0);
    if (!base) return;
    void *ui = *(void **)(base + 0xd403ca8UL);
    if (!ui) { SHIMLog(@"SHIM ptr: no uiManager"); return; }
    uintptr_t vt = *(uintptr_t *)ui;
    uintptr_t expect = base + 0x1b199f0UL;
    if (vt != expect) {
        SHIMLog(@"SHIM ptr: uiManager vtable mismatch got=%p want=%p", (void *)vt, (void *)expect);
        return;
    }
    CGRect sb = ShimLogicalScreenBounds();
    if (sb.size.width <= 0 || sb.size.height <= 0) return;
    CGFloat sc = ShimDisplayScale();
    if (sc <= 0) sc = 1;
    float wpt = (float)(sb.size.width / sc), hpt = (float)(sb.size.height / sc);
    int px = (int)(nx * wpt + 0.5f);
    int py = (int)(ny * hpt + 0.5f);
    unsigned char ev[0x30];
    memset(ev, 0, sizeof ev);
    *(int16_t *)(ev + 0x00) = (int16_t)px;         /* window points, top-left, y down */
    *(int16_t *)(ev + 0x02) = (int16_t)py;
    *(int32_t *)(ev + 0x04) = touchId;
    *(float *)(ev + 0x18) = 2.0f * nx - 1.0f;      /* engine-normalized -1..1, y up */
    *(float *)(ev + 0x1c) = 1.0f - 2.0f * ny;
    ev[0x20] = (unsigned char)type;
    unsigned countBefore = *(uint32_t *)(base + 0xd405088UL);
    float *mpos = (float *)((char *)ui + 0x2255cUL);
    float oldx = mpos[0], oldy = mpos[1];
    void (*disp)(void *, void *) = (void (*)(void *, void *))(base + 0xaf4e1cUL);
    disp(ui, ev);
    unsigned countAfter = *(uint32_t *)(base + 0xd405088UL);
    SHIMLog(@"SHIM ptr type=%d id=%d n=(%.3f,%.3f) pt=(%d,%d) count %u->%u mpos(%.3f,%.3f)->(%.3f,%.3f)",
            type, touchId, nx, ny, px, py, countBefore, countAfter, oldx, oldy, mpos[0], mpos[1]);
}
static void ShimNativeTouchFeedAt(void *t, UIView *v, int phase, CGPoint p) {   /* 0=down 1=move 2=up */
    CGSize sz = v.bounds.size;
    if (sz.width <= 0 || sz.height <= 0) return;
    float nx = (float)(p.x / sz.width);
    float ny = (float)(p.y / sz.height);
    int id = ShimPointerTouchId(t, phase == 2);
    if (id < 0) id = (int)((uintptr_t)t & 0x7fffff);
    ShimNativePointerEvent(phase == 0 ? 35 : (phase == 1 ? 34 : 36), id, nx, ny);
}
// ---- pointer-mode tap classification ------------------------------------
// Pointer-up on a menu button that opens a popup screen can crash the Mac
// build's pointer UI path (the screen's init walks into a null singleton),
// while the NSEvent mouse path opens it fine.  So a tap (short hold, no travel,
// one finger) is replayed as mouse events, exactly like the old translation;
// a drag, a second finger or a hold feeds the app's own pointer events
// (touch manager + native UI input, which is what the main view needs).
#define SHIM_PTR_MAX 10
typedef struct {
    void *touch;
    CGPoint start, last;
    CFTimeInterval t0;
    int state;          /* 0 undecided, 1 pointer stream */
} ShimPtrTrack;
static ShimPtrTrack gShimPtrTrack[SHIM_PTR_MAX];
static ShimPtrTrack *ShimPtrFind(void *t) {
    for (int i = 0; i < SHIM_PTR_MAX; i++) if (gShimPtrTrack[i].touch == t) return &gShimPtrTrack[i];
    return NULL;
}
static ShimPtrTrack *ShimPtrAdd(void *t, CGPoint p) {
    for (int i = 0; i < SHIM_PTR_MAX; i++) if (!gShimPtrTrack[i].touch) {
        gShimPtrTrack[i].touch = t; gShimPtrTrack[i].start = p; gShimPtrTrack[i].last = p;
        gShimPtrTrack[i].t0 = CFAbsoluteTimeGetCurrent(); gShimPtrTrack[i].state = 0;
        return &gShimPtrTrack[i];
    }
    return NULL;
}
static void ShimPtrDrop(ShimPtrTrack *k) { if (k) memset(k, 0, sizeof *k); }

@implementation ShimHostView
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat s = self.traitCollection.displayScale;
    if (s <= 0) s = 2.0;
    self.nsView.frame = CGRectMake(0, 0, self.bounds.size.width * s, self.bounds.size.height * s);
    for (CALayer *l in self.layer.sublayers) {
        l.frame = self.bounds;
        l.contentsScale = self.traitCollection.displayScale;
    }
}
- (NSEvent *)eventOfType:(NSEventType)type at:(CGPoint)p {
    NSEvent *e = [NSEvent new];
    e.type = type;
    CGFloat s = self.traitCollection.displayScale;
    if (s <= 0) s = 2.0;
    e.locationInWindow = CGPointMake(p.x * s, (self.bounds.size.height - p.y) * s);  // AppKit origin is bottom-left
    gMouse = e.locationInWindow;
    e.timestamp = NSProcessInfo.processInfo.systemUptime;
    e.window = self.nsView.window;
    e.modifierFlags = gModifiers;
    return e;
}
- (void)send:(SEL)sel type:(NSEventType)type touches:(NSSet<UITouch *> *)touches {
    UITouch *t = touches.anyObject;
    CGPoint p = [t locationInView:self];
    if (type == NSEventTypeLeftMouseDown) {
        if (!self.pointerInside) {  // Mac views learn the pointer is over them from their tracking area
            self.pointerInside = YES;
            NSEvent *enter = [self eventOfType:8 /* NSEventTypeMouseEntered */ at:p];
            if ([self.nsView respondsToSelector:@selector(mouseEntered:)]) [self.nsView performSelector:@selector(mouseEntered:) withObject:enter];
        }
        ShimDispatch([self eventOfType:NSEventTypeMouseMoved at:p]);  // hover first
    }
    NSEvent *e = [self eventOfType:type at:p];
    e.clickCount = MAX(1, t.tapCount);
    ShimDispatch(e);
}
- (void)shimPtrFlushUndecided:(BOOL)heldOnly {
    for (int i = 0; i < SHIM_PTR_MAX; i++) {
        ShimPtrTrack *k = &gShimPtrTrack[i];
        if (!k->touch || k->state != 0) continue;
        if (heldOnly && (CFAbsoluteTimeGetCurrent() - k->t0) < 0.40) continue;
        k->state = 1;
        ShimNativeTouchFeedAt(k->touch, self, 0, k->start);
    }
}
- (void)shimPtrTapAt:(CGPoint)p tapCount:(NSUInteger)tapCount {
    if (!self.pointerInside) {
        self.pointerInside = YES;
        NSEvent *enter = [self eventOfType:8 /* NSEventTypeMouseEntered */ at:p];
        if ([self.nsView respondsToSelector:@selector(mouseEntered:)]) [self.nsView performSelector:@selector(mouseEntered:) withObject:enter];
    }
    ShimDispatch([self eventOfType:NSEventTypeMouseMoved at:p]);
    NSEvent *d = [self eventOfType:NSEventTypeLeftMouseDown at:p];
    d.clickCount = MAX(1, tapCount);
    ShimDispatch(d);
    NSEvent *u = [self eventOfType:NSEventTypeLeftMouseUp at:p];
    u.clickCount = MAX(1, tapCount);
    ShimDispatch(u);
}
- (void)shimPtrFeedTouch:(void *)key phase:(int)phase at:(CGPoint)p tapCount:(NSUInteger)tapCount {
    switch (phase) {
    case 0: {
        ShimPtrTrack *k = ShimPtrFind(key);
        if (!k) k = ShimPtrAdd(key, p);
        if (!k) { ShimNativeTouchFeedAt(key, self, 0, p); return; }
        k->start = p; k->last = p; k->t0 = CFAbsoluteTimeGetCurrent(); k->state = 0;
        int active = 0;
        for (int i = 0; i < SHIM_PTR_MAX; i++) if (gShimPtrTrack[i].touch) active++;
        if (active >= 2) [self shimPtrFlushUndecided:NO];   // second finger: a gesture, not a tap
        __weak ShimHostView *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ShimHostView *s = weakSelf;
            if (s) [s shimPtrFlushUndecided:YES];           // a hold is not a tap either
        });
        break;
    }
    case 1: {
        ShimPtrTrack *k = ShimPtrFind(key);
        if (!k) { ShimNativeTouchFeedAt(key, self, 1, p); return; }
        k->last = p;
        if (k->state == 0) {
            CGFloat dx = p.x - k->start.x, dy = p.y - k->start.y;
            if (dx * dx + dy * dy > 12.0 * 12.0) {          // a drag: pointer stream from the start point
                k->state = 1;
                ShimNativeTouchFeedAt(key, self, 0, k->start);
                ShimNativeTouchFeedAt(key, self, 1, p);
            }
        } else {
            ShimNativeTouchFeedAt(key, self, 1, p);
        }
        break;
    }
    case 2: {
        ShimPtrTrack *k = ShimPtrFind(key);
        if (!k) { ShimNativeTouchFeedAt(key, self, 2, p); return; }
        if (k->state == 1) ShimNativeTouchFeedAt(key, self, 2, p);
        else [self shimPtrTapAt:p tapCount:tapCount];
        ShimPtrDrop(k);
        break;
    }
    default: {
        ShimPtrTrack *k = ShimPtrFind(key);
        if (!k) return;
        if (k->state == 1) ShimNativeTouchFeedAt(key, self, 2, k->last);
        ShimPtrDrop(k);
        break;
    }
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (ShimTouchPointerMode()) {
        for (UITouch *tt in t) [self shimPtrFeedTouch:(void *)tt phase:0 at:[tt locationInView:self] tapCount:tt.tapCount];
        return;
    }
    static int n; if (n++ < 3) SHIMLog(@"SHIM touch began (%d)", n);
    for (UITouch *tt in t) ShimSDLTouchFeed(tt, self, 0);
    self.touchCount += t.count;
    if (self.touchCount >= 2) {
        // A second finger belongs to a multi-touch gesture: end the left press
        // started by the first finger and leave mouse events to the gestures.
        self.multiTouch = YES;
        if (self.leftDown) {
            self.leftDown = NO;
            [self send:@selector(mouseUp:) type:NSEventTypeLeftMouseUp touches:t];
        }
        return;
    }
    self.multiTouch = NO;
    self.longPressFired = NO;  // a new touch never inherits the previous hold's suppression
    self.leftDown = YES;
    [self send:@selector(mouseDown:) type:NSEventTypeLeftMouseDown touches:t];
}
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (ShimTouchPointerMode()) {
        for (UITouch *tt in t) [self shimPtrFeedTouch:(void *)tt phase:1 at:[tt locationInView:self] tapCount:tt.tapCount];
        return;
    }
    for (UITouch *tt in t) ShimSDLTouchFeed(tt, self, 1);
    if (self.multiTouch || self.touchCount >= 2) return;
    if (self.longPressFired) return;  // after the synthesized right click, sliding must not drag the map
    [self send:@selector(mouseMoved:) type:NSEventTypeMouseMoved touches:t];  // SDL's Cocoa listener handles mouseMoved; dragged events did not reach the game
}
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (ShimTouchPointerMode()) {
        for (UITouch *tt in t) [self shimPtrFeedTouch:(void *)tt phase:2 at:[tt locationInView:self] tapCount:tt.tapCount];
        return;
    }
    for (UITouch *tt in t) ShimSDLTouchFeed(tt, self, 2);
    self.touchCount = (self.touchCount > t.count) ? self.touchCount - t.count : 0;
    if (self.multiTouch) {
        if (self.touchCount == 0) self.multiTouch = NO;
        return;
    }
    if (self.longPressFired) { self.longPressFired = NO; return; }  // the hold already closed the left button
    if (self.leftDown) {
        self.leftDown = NO;
        [self send:@selector(mouseUp:) type:NSEventTypeLeftMouseUp touches:t];
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (ShimTouchPointerMode()) {
        for (UITouch *tt in t) [self shimPtrFeedTouch:(void *)tt phase:3 at:[tt locationInView:self] tapCount:tt.tapCount];
        return;
    }
    for (UITouch *tt in t) ShimSDLTouchFeed(tt, self, 2);
    self.touchCount = (self.touchCount > t.count) ? self.touchCount - t.count : 0;
    if (self.multiTouch) {
        if (self.touchCount == 0) self.multiTouch = NO;
        return;
    }
    if (self.longPressFired) { self.longPressFired = NO; self.leftDown = NO; return; }
    if (self.leftDown) {
        self.leftDown = NO;
        [self send:@selector(mouseUp:) type:NSEventTypeLeftMouseUp touches:t];
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.gestureRecognizers.count) return;
    if (ShimTouchPointerMode()) {
        // the touch manager needs every finger: a UIView only reports more
        // than one touch when multipleTouchEnabled is set
        self.multipleTouchEnabled = YES;
        return;
    }  // touches go to the engine's Pointer events; no UIKit gesture translation
    // two-finger drag, trackpad and mouse wheel -> scroll wheel
    UIPanGestureRecognizer *scroll = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(scroll:)];
    scroll.minimumNumberOfTouches = 2;
    scroll.allowedScrollTypesMask = UIScrollTypeMaskAll;
    scroll.cancelsTouchesInView = NO;
    scroll.delaysTouchesBegan = NO;
    scroll.delaysTouchesEnded = NO;
    scroll.delegate = self;
    [self addGestureRecognizer:scroll];
    // pinch and rotation -> AppKit trackpad gesture events (or the map-game
    // compatibility mapping when SHIMTouchGestures is "map")
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinch:)];
    pinch.cancelsTouchesInView = NO;
    pinch.delaysTouchesBegan = NO;
    pinch.delaysTouchesEnded = NO;
    pinch.delegate = self;
    [self addGestureRecognizer:pinch];
    UIRotationGestureRecognizer *rotate = [[UIRotationGestureRecognizer alloc] initWithTarget:self action:@selector(rotate:)];
    rotate.cancelsTouchesInView = NO;
    rotate.delaysTouchesBegan = NO;
    rotate.delaysTouchesEnded = NO;
    rotate.delegate = self;
    [self addGestureRecognizer:rotate];
    // two-finger double tap -> explicit smart magnify (used by apps that do not
    // implement the pinch event)
    UITapGestureRecognizer *smart = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(smartMagnify:)];
    smart.numberOfTapsRequired = 2;
    smart.numberOfTouchesRequired = 2;
    smart.cancelsTouchesInView = NO;
    smart.delaysTouchesBegan = NO;
    smart.delaysTouchesEnded = NO;
    smart.delegate = self;
    [self addGestureRecognizer:smart];
    // mouse/trackpad pointer hover -> mouseMoved
    [self addGestureRecognizer:[[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(hover:)]];
    // one-finger hold -> right click
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(shimLongPress:)];
    hold.minimumPressDuration = 0.55;
    hold.allowableMovement = 10;
    hold.numberOfTouchesRequired = 1;
    hold.cancelsTouchesInView = NO;  // touches keep flowing; touchesEnded stays the only other left-up source
    [self addGestureRecognizer:hold];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // pinch, rotation and the two-finger pan often start together.
    if ([gestureRecognizer isKindOfClass:UITapGestureRecognizer.class] ||
        [otherGestureRecognizer isKindOfClass:UITapGestureRecognizer.class]) return NO;
    return YES;
}

- (void)endPanAt:(CGPoint)p {
    if (!self.panActive) return;
    self.panActive = NO;
    if (!self.panDown) return;
    self.panDown = NO;
    NSEvent *e = [self eventOfType:NSEventTypeLeftMouseUp at:p];
    ShimDispatch(e);
}

- (void)scroll:(UIPanGestureRecognizer *)g {
    CGPoint loc = [g locationInView:self];
    [g setTranslation:CGPointZero inView:self];
    if (self.pinching || self.rotating) {
        [self endPanAt:loc];
        return;
    }
    if (ShimTouchMapMode()) {
        if (g.state == UIGestureRecognizerStateBegan) {
            // do not send mouseDown until the pan really moves: a pinch that
            // begins at the same moment must not become a click at the pinch point
            self.panActive = YES;
            self.panDown = NO;
        } else if (g.state == UIGestureRecognizerStateChanged) {
            if (self.panActive) {
                if (!self.panDown) {
                    self.panDown = YES;
                    NSEvent *down = [self eventOfType:NSEventTypeLeftMouseDown at:loc];
                    down.clickCount = 1;
                    ShimDispatch(down);
                }
                NSEvent *e = [self eventOfType:NSEventTypeLeftMouseDragged at:loc];
                ShimDispatch(e);
            }
        } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled || g.state == UIGestureRecognizerStateFailed) {
            [self endPanAt:loc];
        }
        return;
    }
    CGPoint d = [g translationInView:self];
    NSEvent *e = [self eventOfType:NSEventTypeScrollWheel at:loc];
    CGFloat s = self.traitCollection.displayScale;
    if (s <= 0) s = 2.0;
    e.scrollingDeltaX = e.deltaX = d.x * s / 4;
    e.scrollingDeltaY = e.deltaY = d.y * s / 4;
    e.hasPreciseScrollingDeltas = YES;
    ShimDispatch(e);
}

- (void)pinch:(UIPinchGestureRecognizer *)g {
    CGPoint p = [g locationInView:self];
    if (g.state == UIGestureRecognizerStateBegan) {
        self.pinching = YES;
        self.lastPinchScale = g.scale;
        [self endPanAt:p];
        return;
    }
    CGFloat delta = g.scale - self.lastPinchScale;
    self.lastPinchScale = g.scale;
    if (delta != 0.0) {
        if (ShimTouchMapMode()) {
            NSEvent *e = [self eventOfType:NSEventTypeScrollWheel at:p];
            e.scrollingDeltaX = e.deltaX = 0;
            e.scrollingDeltaY = e.deltaY = delta * 80.0;
            e.hasPreciseScrollingDeltas = YES;
            ShimDispatch(e);
        } else {
            NSEvent *e = [self eventOfType:NSEventTypeMagnify at:p];
            e.magnification = delta;
            ShimDispatch(e);
        }
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled || g.state == UIGestureRecognizerStateFailed)
        self.pinching = NO;
}

- (void)rotate:(UIRotationGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        self.rotating = YES;
        self.lastRotation = g.rotation;
        [self endPanAt:[g locationInView:self]];
        return;
    }
    CGFloat delta = (g.rotation - self.lastRotation) * 180.0 / M_PI;
    self.lastRotation = g.rotation;
    if (delta != 0.0) {
        NSEvent *e = [self eventOfType:NSEventTypeRotate at:[g locationInView:self]];
        e.rotation = (float)delta;
        ShimDispatch(e);
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled || g.state == UIGestureRecognizerStateFailed)
        self.rotating = NO;
}

- (void)smartMagnify:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateEnded) return;
    ShimDispatch([self eventOfType:NSEventTypeSmartMagnify at:[g locationInView:self]]);
}
- (void)hover:(UIHoverGestureRecognizer *)g {
    ShimDispatch([self eventOfType:NSEventTypeMouseMoved at:[g locationInView:self]]);
}
- (void)shimLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    if (g.numberOfTouches != 1) return;  // a second finger belongs to scrolling, never to the right click
    CGPoint p = [g locationInView:self];
    self.longPressFired = YES;
    SHIMLog(@"SHIM long-press right click at %.1f,%.1f", p.x, p.y);
    // close the left press touchesBegan started, then fire a full right click at the hold point
    if (self.leftDown) {
        self.leftDown = NO;
        NSEvent *e = [self eventOfType:NSEventTypeLeftMouseUp at:p];
        e.clickCount = 1;
        ShimDispatch(e);
    }
    NSEvent *e;
    e = [self eventOfType:NSEventTypeRightMouseDown at:p];
    e.clickCount = 1;
    e.buttonNumber = 1;  // AppKit reports the right button as button 1
    ShimDispatch(e);
    e = [self eventOfType:NSEventTypeRightMouseUp at:p];
    e.clickCount = 1;
    e.buttonNumber = 1;
    ShimDispatch(e);
}
@end

// MARK: NSWindowController (declared after NSWindow below)
@class NSWindowController;

// MARK: NSWindow / NSScreen

typedef struct { CGFloat top, left, bottom, right; } NSEdgeInsets_;  // AppKit's NSEdgeInsets layout

@interface NSScreen : NSObject
+ (instancetype)mainScreen;
@end

@interface NSWindow : NSResponder
@property (nonatomic, strong) NSView *contentView;
@property (nonatomic, strong) NSViewController *contentViewController;
@property (nonatomic, weak) id windowController;
@property (nonatomic, weak) id delegate;
@property (nonatomic, copy) NSString *title;
@property (nonatomic) CGRect frame;
@property (nonatomic) BOOL acceptsMouseMovedEvents;
@property (nonatomic) NSUInteger collectionBehavior, styleMask;
@property (nonatomic, weak) id shimFirstResponder;
@end

static void ShimNotify(NSWindow *w, NSString *name) {
    SEL sel = NSSelectorFromString([NSString stringWithFormat:@"window%@:", name]);
    NSNotification *n = [NSNotification notificationWithName:[NSString stringWithFormat:@"NSWindow%@Notification", name] object:w];
    if ([w.delegate respondsToSelector:sel]) ((void (*)(id, SEL, id))objc_msgSend)(w.delegate, sel, n);
    @synchronized (gAddObserverLock) { [NSNotificationCenter.defaultCenter postNotification:n]; }
}


// Diagnostic (temporary): log SDL's Cocoa_WindowListener entries.
extern BOOL NSMouseInRect(CGPoint, CGRect, BOOL);
static IMP gListenMouseDown, gListenMouseUp, gListenMouseMoved, gListenBecomeKey, gListenHitTest;
static void ShimLogListenMouseDown(id self, SEL _cmd, NSEvent *e) {
    NSView *cv = e.window.contentView;
    SHIMLog(@"SHIM SDL mouseDown loc=(%.1f,%.1f) cv=%.0fx%.0f inRect=%d", e.locationInWindow.x, e.locationInWindow.y, cv.frame.size.width, cv.frame.size.height, (int)NSMouseInRect(e.locationInWindow, cv.frame, NO));
    ((void (*)(id, SEL, id))gListenMouseDown)(self, _cmd, e);
    SHIMLog(@"SHIM SDL mouseDown returned");
}
static void ShimLogListenMouseUp(id self, SEL _cmd, NSEvent *e) {
    SHIMLog(@"SHIM SDL mouseUp");
    ((void (*)(id, SEL, id))gListenMouseUp)(self, _cmd, e);
}
static void ShimLogListenMouseMoved(id self, SEL _cmd, NSEvent *e) {
    ((void (*)(id, SEL, id))gListenMouseMoved)(self, _cmd, e);
    SHIMLog(@"SHIM SDL mouseMoved loc=(%.1f,%.1f)", e.locationInWindow.x, e.locationInWindow.y);
}
static void ShimLogListenBecomeKey(id self, SEL _cmd, id n) {
    SHIMLog(@"SHIM SDL windowDidBecomeKey");
    ((void (*)(id, SEL, id))gListenBecomeKey)(self, _cmd, n);
}
static BOOL ShimLogListenHitTest(id self, SEL _cmd, NSEvent *e) {
    BOOL r = ((BOOL (*)(id, SEL, id))gListenHitTest)(self, _cmd, e);
    SHIMLog(@"SHIM SDL processHitTest=%d", (int)r);
    return r;
}
static void ShimInstallListenerLogging(void) {
    static int done;
    if (done) return;
    done = 1;
    Class c = objc_getClass("Cocoa_WindowListener");
    SHIMLog(@"SHIM listener class=%s", c ? "yes" : "nil");
    if (!c) return;
    Method m;
    if ((m = class_getInstanceMethod(c, sel_registerName("mouseDown:")))) gListenMouseDown = method_setImplementation(m, (IMP)ShimLogListenMouseDown);
    if ((m = class_getInstanceMethod(c, sel_registerName("mouseUp:")))) gListenMouseUp = method_setImplementation(m, (IMP)ShimLogListenMouseUp);
    if ((m = class_getInstanceMethod(c, sel_registerName("mouseMoved:")))) gListenMouseMoved = method_setImplementation(m, (IMP)ShimLogListenMouseMoved);
    if ((m = class_getInstanceMethod(c, sel_registerName("windowDidBecomeKey:")))) gListenBecomeKey = method_setImplementation(m, (IMP)ShimLogListenBecomeKey);
    if ((m = class_getInstanceMethod(c, sel_registerName("processHitTest:")))) gListenHitTest = method_setImplementation(m, (IMP)ShimLogListenHitTest);
    SHIMLog(@"SHIM listener hooked md=%p mm=%p bk=%p ht=%p", gListenMouseDown, gListenMouseMoved, gListenBecomeKey, gListenHitTest);
}
static void ShimVpadInstall(void);
static void ShimVpadBringFront(void);
static void ShimVpadSync(void);
static void ShimAttach(NSWindow *w) {
    ShimInstallListenerLogging();
    if (!gRootVC || !w.contentView || ![gWindows containsObject:w]) return;
    UIView *v = w.contentView.hostView;
    if (v.superview == gRootVC.view) return;
    CGRect bounds = ShimScreenBounds();
    CGRect logical = w.frame;
    if (logical.size.width < 1 || logical.size.height < 1) logical = ShimLogicalScreenBounds();
    w.contentView.frame = logical;
    v.frame = bounds;
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [gRootVC.view addSubview:v];
    ShimVpadBringFront();
    ShimNotify(w, @"DidResize");
    ShimNotify(w, @"DidBecomeMain");
    ShimNotify(w, @"DidBecomeKey");
}


@implementation NSWindow
SHIM_RESOLVE
- (void)setVisible:(BOOL)v { [self setIsVisible:v]; }
- (BOOL)visible { return [self isVisible]; }
- (void)setTabbingMode:(long)mode {}
- (void)setAcceptsTouchEvents:(BOOL)v {}
- (void)setWantsBestResolutionOpenGLSurface:(BOOL)v {}
- (void)setOneShot:(BOOL)v {}
- (void)setAlphaValue:(CGFloat)v {}
- (void)registerForDraggedTypes:(NSArray *)types {}
- (id)standardWindowButton:(unsigned long)button { return nil; }
- (BOOL)isMiniaturized { return NO; }
- (BOOL)isZoomed { return NO; }
- (CGPoint)mouseLocationOutsideOfEventStream { return CGPointMake(0, 0); }
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)style backing:(NSUInteger)backing defer:(BOOL)defer {
    if ((self = [super init])) {
        static int n; if (n++ < 4) SHIMLog(@"SHIM NSWindow init rect %g x %g", rect.size.width, rect.size.height);
        if (rect.size.width < 1 || rect.size.height < 1) rect = ShimLogicalScreenBounds();
        _frame = rect;
        self.contentView = [[NSView alloc] initWithFrame:rect];
    }
    return self;
}
- (void)setContentView:(NSView *)v { _contentView = v; v.window = self; ShimAttach(self); }
- (void)setContentViewController:(NSViewController *)vc { _contentViewController = vc; self.contentView = vc.view; }
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)style backing:(NSUInteger)backing defer:(BOOL)defer screen:(id)screen {
    return [self initWithContentRect:rect styleMask:style backing:backing defer:defer];
}
- (CGRect)contentLayoutRect { return CGRectMake(0, 0, _frame.size.width, _frame.size.height); }
- (void)setContentAspectRatio:(CGSize)ratio {}
- (void)setContentMinSize:(CGSize)size {}
- (void)setContentMaxSize:(CGSize)size {}
- (void)setMinSize:(CGSize)size {}
- (void)setFrameOrigin:(CGPoint)origin {}
- (void)center {}
// iPad windows are always full screen; games that request it wait for these notifications
// (Cyberpunk spins until its m_isFullscreenMode flips).
- (void)toggleFullScreen:(id)sender {
    dispatch_async(dispatch_get_main_queue(), ^{
        ShimNotify(self, @"WillEnterFullScreen");
        ShimNotify(self, @"DidEnterFullScreen");
    });
}
- (void)setIsVisible:(BOOL)v { if (v) [self makeKeyAndOrderFront:nil]; else [self orderOut:nil]; }
- (void)makeMainWindow { [self makeKeyAndOrderFront:nil]; }
- (CGPoint)convertPointToScreen:(CGPoint)p { return p; }      // one full-screen window
- (CGPoint)convertPointFromScreen:(CGPoint)p { return p; }
- (CGRect)convertRectToScreen:(CGRect)r { return r; }
- (CGRect)convertRectFromScreen:(CGRect)r { return r; }
- (void)invalidateCursorRectsForView:(id)view {}
- (NSUInteger)styleMask { return _styleMask | (1 << 14); }  // report NSWindowStyleMaskFullScreen
- (CGFloat)titlebarHeight { return 0; }
- (void)setFrame:(CGRect)frame display:(BOOL)display { if (!gRootVC) _frame = frame; }
- (void)setFrame:(CGRect)frame display:(BOOL)display animate:(BOOL)animate { [self setFrame:frame display:display]; }
- (void)setContentSize:(CGSize)size { if (!gRootVC) _frame.size = size; }
- (CGRect)contentRectForFrameRect:(CGRect)r { return r; }
- (CGRect)frameRectForContentRect:(CGRect)r { return r; }
- (BOOL)isKeyWindow { return [gWindows containsObject:self]; }
- (void)setDelegate:(id)d {
    _delegate = d;
    if (d && gRootVC && self.contentView.hostView.superview) {  // already on screen: tell the new delegate
        ShimNotify(self, @"DidBecomeMain");
        ShimNotify(self, @"DidBecomeKey");
    }
}
- (BOOL)isVisible { return [gWindows containsObject:self]; }
- (NSScreen *)screen { return [NSScreen mainScreen]; }
- (void)makeKeyWindow { [self makeKeyAndOrderFront:nil]; }
- (BOOL)makeFirstResponder:(id)r {
    _shimFirstResponder = r;
    // Authoritative focus signal: when the engine (re)focuses a text client —
    // even the one it already has — re-raise the keyboard, because the
    // startup attach may have been dropped while the app was not yet active.
    if (ShimIsTextClient(r)) ShimTextBridgeAttach(r, @"makeFirstResponder");
    else if (gShimTextClient) ShimTextBridgeDetach();       // focus left the text client
    return YES;
}
- (id)firstResponder { return _shimFirstResponder ?: self.contentView; }
- (void)sendEvent:(NSEvent *)e {
    id target = (e.type == NSEventTypeKeyDown || e.type == NSEventTypeKeyUp || e.type == NSEventTypeFlagsChanged)
        ? [self firstResponder] : ([self.contentView hitTest:e.locationInWindow] ?: self.contentView);
    SEL sel = NULL;
    switch (e.type) {
        case NSEventTypeLeftMouseDown: sel = @selector(mouseDown:); break;
        case NSEventTypeLeftMouseUp: sel = @selector(mouseUp:); break;
        case NSEventTypeRightMouseDown: sel = @selector(rightMouseDown:); break;
        case NSEventTypeRightMouseUp: sel = @selector(rightMouseUp:); break;
        case NSEventTypeLeftMouseDragged: sel = @selector(mouseDragged:); break;
        case NSEventTypeRightMouseDragged: sel = @selector(rightMouseDragged:); break;
        case NSEventTypeMouseMoved: sel = @selector(mouseMoved:); break;
        case NSEventTypeScrollWheel: sel = @selector(scrollWheel:); break;
        case NSEventTypeMagnify: sel = @selector(magnifyWithEvent:); break;
        case NSEventTypeRotate: sel = @selector(rotateWithEvent:); break;
        case NSEventTypeSmartMagnify: sel = @selector(smartMagnifyWithEvent:); break;
        case NSEventTypeKeyDown: sel = @selector(keyDown:); break;
        case NSEventTypeKeyUp: sel = @selector(keyUp:); break;
        case NSEventTypeFlagsChanged: sel = @selector(flagsChanged:); break;
    }
    SHIMLog(@"SHIM wnd ev type=%lu loc=(%.1f,%.1f) content=%@ cframe=%.0fx%.0f wframe=%.0fx%.0f target=%@ sel=%s resp=%d wins=%lu", (unsigned long)e.type, e.locationInWindow.x, e.locationInWindow.y, NSStringFromClass([self.contentView class]), self.contentView.frame.size.width, self.contentView.frame.size.height, self.frame.size.width, self.frame.size.height, NSStringFromClass([target class]), sel ? sel_getName(sel) : "NULL", sel ? [target respondsToSelector:sel] : 0, (unsigned long)gWindows.count);
    if (sel && [target respondsToSelector:sel]) ((void (*)(id, SEL, id))objc_msgSend)(target, sel, e);
}
- (void)makeKeyAndOrderFront:(id)sender {
    static int n; if (n++ < 4) SHIMLog(@"SHIM NSWindow makeKeyAndOrderFront rootVC=%d content=%p", gRootVC != nil, self.contentView);
    if (![gWindows containsObject:self]) [gWindows addObject:self];
    ShimAttach(self);
}
- (void)orderFront:(id)sender { [self makeKeyAndOrderFront:sender]; }
- (CGFloat)backingScaleFactor { return gRootVC ? gRootVC.view.traitCollection.displayScale : 2.0; }
- (void)close { [self orderOut:nil]; }
- (void)orderOut:(id)sender { [self.contentView.hostView removeFromSuperview]; [gWindows removeObject:self]; }
@end

@implementation NSScreen
SHIM_RESOLVE
+ (instancetype)mainScreen { static NSScreen *s; if (!s) s = [NSScreen new]; return s; }
+ (NSArray *)screens { return @[[self mainScreen]]; }
- (CGRect)frame { CGRect b = ShimLogicalScreenBounds(); static int n; if (n++ < 4) SHIMLog(@"SHIM NSScreen frame %g x %g", b.size.width, b.size.height); return b; }
- (CGRect)visibleFrame { return [self frame]; }
- (NSDictionary *)deviceDescription { return @{@"NSScreenNumber": @1, @"NSDeviceSize": [NSValue valueWithCGSize:[self frame].size]}; }
- (NSString *)localizedName { return @"iPad"; }
- (NSInteger)maximumFramesPerSecond { return UIScreen.mainScreen.maximumFramesPerSecond; }
- (CGFloat)maximumExtendedDynamicRangeColorComponentValue { return 1.0; }
- (CGFloat)maximumPotentialExtendedDynamicRangeColorComponentValue { return 1.0; }
- (NSTimeInterval)minimumRefreshInterval { return 1.0 / UIScreen.mainScreen.maximumFramesPerSecond; }
- (NSTimeInterval)maximumRefreshInterval { return 1.0 / 24; }  // ProMotion lower bound
- (NSTimeInterval)displayUpdateGranularity { return 0; }
- (CGFloat)maximumReferenceExtendedDynamicRangeColorComponentValue { return 0; }
- (NSEdgeInsets_)safeAreaInsets { return (NSEdgeInsets_){0, 0, 0, 0}; }
- (CGFloat)backingScaleFactor { return gRootVC ? gRootVC.view.traitCollection.displayScale : 2.0; }
@end

// MARK: NSApplication

@interface NSWindowController : NSResponder
@property (nonatomic, strong) NSWindow *window;
@end

// MARK: Scene geometry (rotation / split view / external display)
// The scene is no longer guaranteed to stay full screen: with
// UIRequiresFullScreen=false the system may rotate it, resize it (Slide Over /
// Split View / Stage Manager) or attach an external-display scene. The size and
// orientation queries below always read the live window / scene instead of a
// fixed pixel assumption, and every change fans out to the game through the
// existing NSWindowDidResizeNotification path (ShimNotify "DidResize"), so the
// engine re-queries NSScreen frame and rebuilds its render targets the way it
// does after a window resize on macOS. Touch injection reads the same helpers
// (ShimScreenBounds / ShimDisplayScale / host view bounds) at event time, so no
// separate coordinate cache needs invalidating.
static UIWindowScene *gShimMainWindowScene;   // the scene that owns the Mac windows
static NSInteger gShimLastOrientation = -1;   // last observed interface orientation
static void ShimSceneResizeNotify(void);
static void ShimSceneLogGeometry(NSString *event);

static UIWindowScene *ShimActiveWindowScene(void) {
    if (gWindow && gWindow.windowScene) return gWindow.windowScene;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        return (UIWindowScene *)scene;
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)scene;
    }
    return nil;
}

static NSInteger ShimInterfaceOrientation(UIWindowScene *scene) {
    if (!scene) return -1;
    return (NSInteger)scene.interfaceOrientation;
}

static NSString *ShimOrientationName(NSInteger o) {
    switch (o) {
        case UIInterfaceOrientationPortrait: return @"portrait";
        case UIInterfaceOrientationPortraitUpsideDown: return @"portraitUpsideDown";
        case UIInterfaceOrientationLandscapeLeft: return @"landscapeLeft";
        case UIInterfaceOrientationLandscapeRight: return @"landscapeRight";
        default: return @"unknown";
    }
}

// Resize fan-out: sync the shim window frame to the live screen bounds and
// re-notify every game window, exactly the notifications ShimAttach sends on
// first attach. The engine's window listener re-queries [NSScreen mainScreen]
// frame (which reads the live bounds through ShimLogicalScreenBounds) and
// rebuilds its render targets on resize.
static void ShimSceneResizeNotify(void) {
    CGRect bounds = ShimScreenBounds();
    CGRect logical = ShimLogicalScreenBounds();
    // Debug simulation (sizesim): apply the simulated size to the shim-side
    // geometry (host view frame + game window frames) and re-notify every
    // window through the same DidResize path. Never touch the real UIKit
    // window bounds, so the simulation stays reversible.
    if (gShimSimSizeActive && bounds.size.width > 0 && bounds.size.height > 0) {
        if (gRootVC.view) {
            gRootVC.view.bounds = CGRectMake(0, 0, bounds.size.width, bounds.size.height);
            gRootVC.view.frame = CGRectMake(0, 0, bounds.size.width, bounds.size.height);
        }
        for (UIView *v in gWindow.subviews) {
            if (v == gRootVC.view) continue;
            v.frame = bounds;
        }
    }
    if (gWindow && bounds.size.width > 0 && bounds.size.height > 0) {
        gWindow.frame = bounds;
        // UIKit's setFrame:display: ignores the frame while a root view is set,
        // so write the bounds directly to keep the shim window geometry in sync
        // (this is the shim's own UIWindow subclass, not a real system window).
        gWindow.bounds = CGRectMake(0, 0, bounds.size.width, bounds.size.height);
        for (UIView *v in gWindow.subviews) {
            if (v == gRootVC.view) continue;  // root view auto-resizes with the window
            v.frame = bounds;
        }
    }
    if (gRootVC.view) gRootVC.view.frame = bounds;
    for (NSWindow *w in gWindows) {
        w.frame = logical;
        if (w.contentView) w.contentView.frame = logical;
        ShimNotify(w, @"DidResize");
    }
}

static void ShimSceneLogGeometry(NSString *event) {
    UIWindowScene *scene = ShimActiveWindowScene();
    CGRect bounds = ShimScreenBounds();
    CGRect logical = ShimLogicalScreenBounds();
    CGFloat scale = ShimDisplayScale();
    NSInteger o = ShimInterfaceOrientation(scene);
    gShimLastOrientation = o;
    SHIMLog(@"SHIM scene %@ orientation=%@ window=%.0fx%.0f screen=%.0fx%.0f logical=%.0fx%.0f scale=%.2f%s",
            event, ShimOrientationName(o),
            gWindow ? gWindow.bounds.size.width : 0, gWindow ? gWindow.bounds.size.height : 0,
            bounds.size.width, bounds.size.height,
            logical.size.width, logical.size.height, scale,
            gShimSimSizeActive ? " simulated=1" : "");
}

// Single size-change fan-out shared by the UIKit callbacks (viewWillTransitionToSize
// completion, viewDidLayoutSubviews orientation change, traitCollectionDidChange)
// and the "sizesim" debug command: update the shim-side geometry, re-layout the
// host view and every game window, then re-notify through the existing resize
// path so the engine rebuilds its render targets exactly as it does after a real
// window resize on macOS. newLogicalSize is the post-change logical point size.
static void ShimSceneHandleSizeChange(CGSize newLogicalSize) {
    if (newLogicalSize.width <= 0 || newLogicalSize.height <= 0) {
        SHIMLog(@"SHIM scene resize: ignored invalid size %.0fx%.0f", newLogicalSize.width, newLogicalSize.height);
        return;
    }
    ShimSceneResizeNotify();
    SHIMLog(@"SHIM scene resize %.0fx%.0f scale=%.2f%s",
            newLogicalSize.width, newLogicalSize.height, ShimDisplayScale(),
            gShimSimSizeActive ? " simulated=1" : "");
    ShimSceneLogGeometry(@"resize");
}

// Debug channel: "screensize" logs the current geometry; "orient l|p|u|d"
// requests a geometry update (iOS 16+ requestGeometryUpdateWithPreferences:,
// respondsToSelector-guarded; logs an error when the platform refuses).
static void ShimSceneScreensizeOp(void) {
    ShimSceneLogGeometry(@"screensize");
}

// "sizesim <w> <h>" simulates a window logical size (points) without touching
// the real UIKit window: the shim-side geometry queries then answer with the
// simulated size and the change fans out through the shared resize path, so the
// engine re-lays out and re-renders at the new size deterministically. The
// arguments are logical points (same convention as screensize output; the
// device runs logical 1376x1032 at scale 2 = pixel 2752x2064). "sizesim reset"
// clears the simulation and fans the real bounds out again. Range-checked
// (200..8192); anything else is rejected and logged. Debug channel only.
static void ShimSceneSizesimOp(NSArray<NSString *> *args) {
    if (args.count < 2) {
        SHIMLog(@"SHIM sizesim: usage: sizesim <w> <h> | sizesim reset");
        return;
    }
    if ([args[1] isEqualToString:@"reset"]) {
        if (!gShimSimSizeActive) {
            SHIMLog(@"SHIM sizesim reset: no simulation active");
            return;
        }
        ShimSceneClearSimSize();
        SHIMLog(@"SHIM sizesim reset: simulation cleared, fanning out real bounds");
        ShimSceneHandleSizeChange(ShimScreenBounds().size);
        return;
    }
    if (args.count < 3) {
        SHIMLog(@"SHIM sizesim: usage: sizesim <w> <h> | sizesim reset");
        return;
    }
    CGFloat w = args[1].doubleValue;
    CGFloat h = args[2].doubleValue;
    if (w < 200 || h < 200 || w > 8192 || h > 8192) {
        SHIMLog(@"SHIM sizesim: rejected %.0fx%.0f (outside 200..8192)", w, h);
        return;
    }
    // Keep the existing display scale: the simulated size is in points, the
    // logical coordinate space the game lays out in stays pixel-sized.
    ShimSceneSetSimSize(w, h);
    SHIMLog(@"SHIM sizesim: simulating %.0fx%.0f logical points (scale %.2f preserved)",
            w, h, ShimDisplayScale());
    ShimSceneHandleSizeChange(CGSizeMake(w, h));
}

static void ShimSceneOrientOp(NSString *which) {
    UIWindowScene *scene = ShimActiveWindowScene();
    if (!scene) { SHIMLog(@"SHIM scene orient: no window scene"); return; }
    // requestGeometryUpdateWithPreferences:errorHandler: must run on the main
    // thread; the debug poll normally arrives there, but the pump may run on a
    // fiber, so hop onto the main queue when we are not already there.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimSceneOrientOp(which); });
        return;
    }
    UIInterfaceOrientationMask mask;
    if ([which isEqualToString:@"l"]) mask = UIInterfaceOrientationMaskLandscapeLeft;
    else if ([which isEqualToString:@"r"]) mask = UIInterfaceOrientationMaskLandscapeRight;
    else if ([which isEqualToString:@"p"]) mask = UIInterfaceOrientationMaskPortrait;
    else if ([which isEqualToString:@"u"]) mask = UIInterfaceOrientationMaskPortraitUpsideDown;
    else { SHIMLog(@"SHIM scene orient: unknown target %@ (want l|r|p|u)", which); return; }
    SEL sel = @selector(requestGeometryUpdateWithPreferences:errorHandler:);
    if (![scene respondsToSelector:sel]) {
        SHIMLog(@"SHIM scene orient: requestGeometryUpdate unavailable on this iOS version");
        return;
    }
    // Preferences: prefer the designated initWithInterfaceOrientations:
    // initializer, then init + setInterfaceOrientations:. Never pass nil:
    // requestGeometryUpdateWithPreferences: fails (or worse) on nil prefs.
    id prefs = nil;
    Class prefsClass = nil;
    if (@available(iOS 16.0, *)) prefsClass = UIWindowSceneGeometryPreferencesIOS.class;
    if (prefsClass) {
        SEL initSel = @selector(initWithInterfaceOrientations:);
        if ([prefsClass instancesRespondToSelector:initSel]) {
            prefs = ((id (*)(id, SEL))objc_msgSend)(prefsClass, sel_registerName("alloc"));
            if (prefs) prefs = ((id (*)(id, SEL, UIInterfaceOrientationMask))objc_msgSend)
                (prefs, initSel, mask);
        }
        if (!prefs) {
            SEL setSel = @selector(setInterfaceOrientations:);
            if ([prefsClass instancesRespondToSelector:setSel]) {
                prefs = ((id (*)(id, SEL))objc_msgSend)(prefsClass, sel_registerName("alloc"));
                if (prefs) ((void (*)(id, SEL, UIInterfaceOrientationMask))objc_msgSend)
                    (prefs, setSel, mask);
            }
        }
    }
    if (!prefs) {
        SHIMLog(@"SHIM scene orient: geometry preferences unsupported on this iOS; skipping");
        return;
    }
    // The fourth argument is a completion block (void(^)(NSError *)), not a
    // pointer to an NSError: a real block here, ARC-retained for the duration
    // of the call. Passing &err used to crash when UIKit invoked the handler.
    void (^handler)(NSError *) = ^(NSError *e) {
        if (e) SHIMLog(@"SHIM scene orient: geometry update failed domain=%@ code=%ld", e.domain, (long)e.code);
        else SHIMLog(@"SHIM scene orient: geometry update completed");
    };
    ((void (*)(id, SEL, id, id))objc_msgSend)(scene, sel, prefs, handler);
    SHIMLog(@"SHIM scene orient: requested %@ (mask %lu)", which, (unsigned long)mask);
}

@implementation NSWindowController
SHIM_RESOLVE
- (instancetype)initWithWindow:(NSWindow *)w { if ((self = [super init])) { _window = w; w.windowController = self; } return self; }
- (instancetype)init { return [self initWithWindow:nil]; }
- (void)setWindow:(NSWindow *)w { _window = w; w.windowController = self; }
- (void)showWindow:(id)sender { [_window makeKeyAndOrderFront:sender]; }
- (void)close { [_window close]; }
- (BOOL)isWindowLoaded { return _window != nil; }
- (void)loadWindow {}
- (void)windowDidLoad {}
- (void)windowWillLoad {}
@end

@interface NSApplication : NSResponder
@property (nonatomic, weak) id delegate;
@end

// MARK: games with their own main loop (Cyberpunk): UIKit on its own stack
// UIApplicationMain never returns, but such games call nextEventMatchingMask: from deep inside
// their loop. On the first poll we start UIKit on a separate 8 MB stack; once its scene is up we
// switch back to the game's stack. UIKit's stack stays parked for good (as UIApplicationMain would);
// later polls pump the main run loop, which is per thread, so UIKit keeps working.

typedef struct { uint64_t x19_x30[12], sp, d8_d15[8]; } ShimContext;
void ShimContextSwitch(ShimContext *save, const ShimContext *load);
__asm__(".text\n.p2align 2\n.private_extern _ShimContextSwitch\n_ShimContextSwitch:\n"
        "stp x19, x20, [x0, #0]\n stp x21, x22, [x0, #16]\n stp x23, x24, [x0, #32]\n"
        "stp x25, x26, [x0, #48]\n stp x27, x28, [x0, #64]\n stp x29, x30, [x0, #80]\n"
        "mov x9, sp\n str x9, [x0, #96]\n"
        "stp d8, d9, [x0, #104]\n stp d10, d11, [x0, #120]\n stp d12, d13, [x0, #136]\n stp d14, d15, [x0, #152]\n"
        "ldp x19, x20, [x1, #0]\n ldp x21, x22, [x1, #16]\n ldp x23, x24, [x1, #32]\n"
        "ldp x25, x26, [x1, #48]\n ldp x27, x28, [x1, #64]\n ldp x29, x30, [x1, #80]\n"
        "ldr x9, [x1, #96]\n mov sp, x9\n"
        "ldp d8, d9, [x1, #104]\n ldp d10, d11, [x1, #120]\n ldp d12, d13, [x1, #136]\n ldp d14, d15, [x1, #152]\n"
        "ret\n");

static ShimContext gGameContext, gUIKitContext;
static BOOL gPolling;                           // a game polls: input is queued, not dispatched
static NSMutableArray<NSEvent *> *gEventQueue;
static BOOL gUIKitStarted, gUIKitOnFiber;
static NSEvent *gCurrentEvent;
static NSUInteger gPresentationOptions;

static void ShimUIKitFiberMain(void) {
    UIApplicationMain(*_NSGetArgc(), *_NSGetArgv(), @"UIApplication", @"ShimAppDelegate");
    abort();  // UIApplicationMain never returns
}

static void ShimStartUIKitOnFiber(void) {
    SHIMLog(@"SHIM game polls for events: starting UIKit on its own stack");
    gUIKitStarted = gUIKitOnFiber = gPolling = YES;
    if (!gEventQueue) gEventQueue = [NSMutableArray new];
    size_t size = 8 << 20, guard = 16 << 10;
    char *stack = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (stack == MAP_FAILED) abort();
    mprotect(stack, guard, PROT_NONE);  // overflow guard at the bottom
    memset(&gUIKitContext, 0, sizeof gUIKitContext);
    gUIKitContext.x19_x30[11] = (uint64_t)ShimUIKitFiberMain;  // x30: "return" into the fiber
    gUIKitContext.sp = ((uint64_t)stack + size) & ~15ULL;
    ShimContextSwitch(&gGameContext, &gUIKitContext);  // back here once the scene is up
}

// Called on UIKit's stack once launch work is done: park it and resume the game.
static void ShimYieldToGame(void) {
    static BOOL yielded;
    if (!gUIKitOnFiber || yielded) return;
    yielded = YES;
    SHIMLog(@"SHIM UIKit up: resuming the game's loop");
    ShimContextSwitch(&gUIKitContext, &gGameContext);
}

static NSEvent *ShimTakeEvent(uint64_t mask, BOOL dequeue) {
    for (NSUInteger i = 0; i < gEventQueue.count; i++) {
        NSEvent *e = gEventQueue[i];
        if (!(mask & (1ULL << e.type))) continue;
        if (!dequeue) return e;
        [gEventQueue removeObjectAtIndex:i--];
        for (NSArray *m in [gMonitors copy]) {  // local monitors see events as they are dequeued
            if (!([m[0] unsignedLongLongValue] & (1ULL << e.type))) continue;
            e = ((NSEvent *(^)(NSEvent *))m[1])(e);
            if (!e) break;
        }
        if (e) return e;
    }
    return nil;
}

// The text bridge lives further down this file; the debug channel below
// routes text operations to it through this entry point.
static void ShimDebugTextInputOp(NSString *op, NSString *body);

// The system-integration bridges (clipboard/alerts/pickers) live further down
// too; the debug channel routes their commands through this entry point.
static void ShimSystemIntegrationOp(NSString *cmd, NSString *body);

// Game-services bridge (Game Center achievements / cloud storage) lives in
// AppKit_GameServices.m (same dylib); the shim_input commands below route
// ach/achstatus/cloudput/cloudget/clouddel to it.
void ShimGameServicesDebugOp(NSString *cmd, NSString *body);

// MARK: Scripted input (debug channel)
// We push a file into the app container at Documents/shim_input.txt with lines
//   click <fx> <fy>     (fractions of the window, origin top-left)
// and the next poll injects the mouse events; the file is then removed. Lets a
// run be driven through menus without rebuilding the IPA.
static void ShimPostMouse(NSEventType type, CGPoint p, NSWindow *w) {
    SHIMLog(@"SHIM post type=%lu p=(%.1f,%.1f) w=%@", (unsigned long)type, p.x, p.y, NSStringFromClass([w class]));
    NSEvent *e = [NSEvent new];
    e.type = type;
    e.locationInWindow = p;
    e.timestamp = NSProcessInfo.processInfo.systemUptime;
    e.window = w;
    e.clickCount = 1;
    e.modifierFlags = 0;
    if (!gEventQueue) gEventQueue = [NSMutableArray new];
    [gEventQueue addObject:e];
}

// Debug channel: "rumble [low] [high] [ms]" / "rumble stop" fires the native haptics
// helper exported by libShim_ForceFeedback (resolved lazily via dlsym, so this dylib
// stays independent of it). Debug only; product behaviour is unaffected.
static void ShimRumbleDebugOp(NSString *raw) {
    static void (*fn)(NSString *, NSString *);
    if (!fn) fn = (void (*)(NSString *, NSString *))dlsym(RTLD_DEFAULT, "ShimHapticsDebugOp");
    if (!fn) { SHIMLog(@"SHIM rumble: haptics bridge unavailable (libShim_ForceFeedback not loaded?)"); return; }
    NSRange sp = [raw rangeOfString:@" "];
    NSString *body = sp.location == NSNotFound ? @"" : [raw substringFromIndex:sp.location + 1];
    fn(@"rumble", body);
}

static void ShimPollInputFile(void) {
    static CFAbsoluteTime last;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last < 0.25) return;
    last = now;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shim_input.txt"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    NSData *data = [NSData dataWithContentsOfFile:path];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    NSWindow *w = gWindows.lastObject;
    if (!w || !data.length) return;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    SHIMLog(@"SHIM input: %@", text);
    CGSize sz = w.frame.size;
    CGFloat scale = ShimDisplayScale();  // events are in window pixels, the frame is in points
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if (raw.length == 0) continue;
        NSArray<NSString *> *p = [raw componentsSeparatedByString:@" "];
        if (p.count < 2) {
            // Single-word debug commands (no arguments), debug channel only.
            if ([p[0] isEqualToString:@"del"] || [p[0] isEqualToString:@"kb"] || [p[0] isEqualToString:@"unmark"]) {
                SHIMLog(@"SHIM text bridge debug %@ (focus retrigger)", p[0]);
                ShimDebugTextInputOp(p[0], nil);
            } else if ([p[0] isEqualToString:@"pbread"] || [p[0] isEqualToString:@"alert"] ||
                       [p[0] isEqualToString:@"alertok"] || [p[0] isEqualToString:@"pbdismiss"] ||
                       [p[0] isEqualToString:@"pick"] || [p[0] isEqualToString:@"pickok"] ||
                       [p[0] isEqualToString:@"pickcancel"]) {
                ShimSystemIntegrationOp(p[0], nil);
            } else if ([p[0] isEqualToString:@"rumble"]) {
                ShimRumbleDebugOp(raw);
            } else if ([p[0] isEqualToString:@"achstatus"]) {
                // Game Center / cloud availability + degradation reasons.
                ShimGameServicesDebugOp(@"achstatus", nil);
            } else if ([p[0] isEqualToString:@"screensize"]) {
                // Scene geometry snapshot: window/screen/logical bounds, scale, orientation.
                ShimSceneScreensizeOp();
            }
            continue;
        }
        if ([p[0] isEqualToString:@"orient"] && p.count >= 2) {
            // Request a geometry update: orient l|p|u|d (deterministic rotation
            // verification on device). Failure is logged, never fatal.
            ShimSceneOrientOp(p[1]);
        }
        if ([p[0] isEqualToString:@"sizesim"]) {
            // Simulated window size for resize fan-out verification: the op
            // handles both the argumented form (sizesim <w> <h>) and the bare
            // "sizesim reset" form (which can arrive with 1 or 2 tokens).
            ShimSceneSizesimOp(p);
        }
        if ([p[0] isEqualToString:@"http"] && p.count >= 2) {
            // Debug channel: GET through the libcurl bridge (dlsym into
            // libShim_libcurl, like the rumble command). Runs off the main
            // thread; the bridge logs host/status/bytes/error only.
            NSString *url = p[1];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                static void (*fn)(NSString *, NSString *, NSString *);
                if (!fn) fn = (void (*)(NSString *, NSString *, NSString *))dlsym(RTLD_DEFAULT, "ShimCurlDebugOp");
                if (!fn) { SHIMLog(@"SHIM http: curl bridge unavailable"); return; }
                fn(@"http", url, nil);
            });
        } else if ([p[0] isEqualToString:@"httppost"] && p.count >= 3) {
            // Debug channel: POST <url> <body>. The body is never logged.
            NSString *url = p[1];
            NSRange s1 = [raw rangeOfString:@" "];
            NSString *rest = s1.location == NSNotFound ? @"" : [raw substringFromIndex:s1.location + 1];
            NSRange s2 = [rest rangeOfString:@" "];
            NSString *body = s2.location == NSNotFound ? @"" : [rest substringFromIndex:s2.location + 1];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                static void (*fn)(NSString *, NSString *, NSString *);
                if (!fn) fn = (void (*)(NSString *, NSString *, NSString *))dlsym(RTLD_DEFAULT, "ShimCurlDebugOp");
                if (!fn) { SHIMLog(@"SHIM httppost: curl bridge unavailable"); return; }
                fn(@"httppost", url, body);
            });
        } else if ([p[0] isEqualToString:@"ach"] && p.count >= 2) {
            // Debug channel: report an achievement id through the bridge.
            ShimGameServicesDebugOp(@"ach", p[1]);
        } else if ([p[0] isEqualToString:@"cloudput"] && p.count >= 3) {
            // Debug channel: cloudput <key> <value...>; value may contain spaces.
            NSRange s1 = [raw rangeOfString:@" "];
            NSString *rest = s1.location == NSNotFound ? @"" : [raw substringFromIndex:s1.location + 1];
            NSRange s2 = [rest rangeOfString:@" "];
            NSString *value = s2.location == NSNotFound ? @"" : [rest substringFromIndex:s2.location + 1];
            ShimGameServicesDebugOp(@"cloudput", [NSString stringWithFormat:@"%@ %@", p[1], value]);
        } else if (([p[0] isEqualToString:@"cloudget"] || [p[0] isEqualToString:@"clouddel"]) && p.count >= 2) {
            // Debug channel: read / remove one cloud-storage key.
            ShimGameServicesDebugOp([p[0] isEqualToString:@"cloudget"] ? @"cloudget" : @"clouddel", p[1]);
        } else if ([p[0] isEqualToString:@"click"] && p.count >= 3) {
            CGPoint pt = CGPointMake(p[1].doubleValue * sz.width * scale, (1.0 - p[2].doubleValue) * sz.height * scale);
            ShimPostMouse(NSEventTypeMouseMoved, pt, w);
            ShimPostMouse(NSEventTypeLeftMouseDown, pt, w);
            ShimPostMouse(NSEventTypeLeftMouseUp, pt, w);
            SHIMLog(@"SHIM click (%.2f, %.2f) -> (%.0f, %.0f)", p[1].doubleValue, p[2].doubleValue, pt.x, pt.y);
        } else if ([p[0] isEqualToString:@"sdltouch"]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimSDLTouchEmit(0, 0.5f, 0.5f, 777); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.70 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimSDLTouchEmit(1, 0.52f, 0.48f, 777); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimSDLTouchEmit(2, 0.52f, 0.48f, 777); });
            SHIMLog(@"SHIM sdltouch test fired");
        } else if ([p[0] isEqualToString:@"sdltouchdrag"]) {
            for (int i = 0; i <= 12; i++) {
                float x = 0.40f + 0.0125f * (float)i;
                int64_t t = (int64_t)((0.2 + 0.04 * i) * NSEC_PER_SEC);
                int phase = (i == 0) ? 0 : (i == 12 ? 2 : 1);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, t), dispatch_get_main_queue(), ^{
                    ShimSDLTouchEmit(phase, x, 0.5f, 888);
                });
            }
            SHIMLog(@"SHIM sdltouchdrag fired");
        } else if ([p[0] isEqualToString:@"ptap"] || [p[0] isEqualToString:@"pdrag"]) {
            BOOL drag = [p[0] isEqualToString:@"pdrag"];
            float x = p.count >= 3 ? p[1].floatValue : 0.5f;
            float y = p.count >= 3 ? p[2].floatValue : 0.5f;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(35, 4242, x, y); });
            if (drag) {
                for (int i = 1; i <= 12; i++) {
                    float nx = x + 0.012f * (float)i;
                    int64_t t = (int64_t)((0.10 + 0.07 * i) * NSEC_PER_SEC);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, t), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(34, 4242, nx, y); });
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 + 0.07 * 12 + 0.12) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(36, 4242, x + 0.144f, y); });
            } else {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(36, 4242, x, y); });
            }
            SHIMLog(@"SHIM %@ fired at (%.3f,%.3f)", p[0], x, y);
        } else if ([p[0] isEqualToString:@"pinch"]) {
            float x = p.count >= 3 ? p[1].floatValue : 0.5f;
            float y = p.count >= 3 ? p[2].floatValue : 0.5f;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ShimNativePointerEvent(35, 5001, x - 0.04f, y);
                ShimNativePointerEvent(35, 5002, x + 0.04f, y);
            });
            for (int i = 1; i <= 10; i++) {
                float d = 0.04f + 0.006f * (float)i;
                int64_t t = (int64_t)((0.25 + 0.06 * i) * NSEC_PER_SEC);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, t), dispatch_get_main_queue(), ^{
                    ShimNativePointerEvent(34, 5001, x - d, y);
                    ShimNativePointerEvent(34, 5002, x + d, y);
                });
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ShimNativePointerEvent(36, 5001, x - 0.10f, y);
                ShimNativePointerEvent(36, 5002, x + 0.10f, y);
            });
            SHIMLog(@"SHIM pinch fired at (%.3f,%.3f)", x, y);
        } else if ([p[0] isEqualToString:@"praw"]) {
            int type = p.count >= 3 ? p[1].intValue : 34;
            float x = p.count >= 4 ? p[2].floatValue : 0.5f;
            float y = p.count >= 4 ? p[3].floatValue : 0.5f;
            int tid = p.count >= 5 ? p[4].intValue : 4242;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(type, tid, x, y); });
            SHIMLog(@"SHIM praw %d id=%d at (%.3f,%.3f)", type, tid, x, y);
        } else if ([p[0] isEqualToString:@"phold"]) {
            float x = p.count >= 3 ? p[1].floatValue : 0.5f;
            float y = p.count >= 3 ? p[2].floatValue : 0.5f;
            double secs = p.count >= 4 ? p[3].doubleValue : 8.0;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(35, 4242, x, y); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.10 + secs) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(36, 4242, x, y); });
            SHIMLog(@"SHIM phold fired at (%.3f,%.3f) for %.1fs", x, y, secs);
        } else if ([p[0] isEqualToString:@"ttap"] || [p[0] isEqualToString:@"tdrag"] || [p[0] isEqualToString:@"thold"] || [p[0] isEqualToString:@"tpinch"]) {
            // synthetic touch through the SAME tap/drag/hold classification as a real finger
            BOOL drag = [p[0] isEqualToString:@"tdrag"];
            BOOL hold = [p[0] isEqualToString:@"thold"];
            BOOL pinch = [p[0] isEqualToString:@"tpinch"];
            float fx = p.count >= 3 ? p[1].floatValue : 0.5f;
            float fy = p.count >= 3 ? p[2].floatValue : 0.5f;
            double secs = p.count >= 4 ? p[3].doubleValue : 3.0;
            NSWindow *w = gWindows.lastObject;
            ShimHostView *hv = w ? (ShimHostView *)w.contentView.hostView : nil;
            if (!hv) { SHIMLog(@"SHIM t*: no host view"); return; }
            CGSize sz = hv.bounds.size;
            static char keys[4];
            void *k0 = &keys[0], *k1 = &keys[1];
            CGPoint at = CGPointMake(fx * sz.width, fy * sz.height);
            if (pinch) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [hv shimPtrFeedTouch:k0 phase:0 at:CGPointMake(at.x - 0.04 * sz.width, at.y) tapCount:1];
                    [hv shimPtrFeedTouch:k1 phase:0 at:CGPointMake(at.x + 0.04 * sz.width, at.y) tapCount:1];
                });
                for (int i = 1; i <= 10; i++) {
                    CGFloat d = (0.04 + 0.006 * i) * sz.width;
                    int64_t tt = (int64_t)((0.25 + 0.06 * i) * NSEC_PER_SEC);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, tt), dispatch_get_main_queue(), ^{
                        [hv shimPtrFeedTouch:k0 phase:1 at:CGPointMake(at.x - d, at.y) tapCount:1];
                        [hv shimPtrFeedTouch:k1 phase:1 at:CGPointMake(at.x + d, at.y) tapCount:1];
                    });
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [hv shimPtrFeedTouch:k0 phase:2 at:CGPointMake(at.x - 0.10 * sz.width, at.y) tapCount:1];
                    [hv shimPtrFeedTouch:k1 phase:2 at:CGPointMake(at.x + 0.10 * sz.width, at.y) tapCount:1];
                });
            } else {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [hv shimPtrFeedTouch:k0 phase:0 at:at tapCount:1];
                });
                if (drag) {
                    for (int i = 1; i <= 20; i++) {
                        CGFloat nx = at.x + 0.010 * i * sz.width;
                        int64_t tt = (int64_t)((0.10 + 0.016 * i) * NSEC_PER_SEC);
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, tt), dispatch_get_main_queue(), ^{
                            [hv shimPtrFeedTouch:k0 phase:1 at:CGPointMake(nx, at.y) tapCount:1];
                        });
                    }
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.10 + 0.016 * 20 + 0.05) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [hv shimPtrFeedTouch:k0 phase:2 at:CGPointMake(at.x + 0.200 * sz.width, at.y) tapCount:1];
                    });
                } else if (hold) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.10 + secs) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [hv shimPtrFeedTouch:k0 phase:2 at:at tapCount:1];
                    });
                } else {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.10 + 0.09) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [hv shimPtrFeedTouch:k0 phase:2 at:at tapCount:1];
                    });
                }
            }
            SHIMLog(@"SHIM %@ fired at (%.3f,%.3f)", p[0], fx, fy);
        } else if ([p[0] isEqualToString:@"pointer"]) {
            float x = p.count >= 3 ? p[1].floatValue : 0.5f;
            float y = p.count >= 3 ? p[2].floatValue : 0.5f;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(35, 4242, x, y); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.50 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(34, 4242, x + 0.02f, y); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.90 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(34, 4242, x + 0.04f, y); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShimNativePointerEvent(36, 4242, x + 0.04f, y); });
            SHIMLog(@"SHIM pointer test fired at (%.3f,%.3f)", x, y);
        } else if ([p[0] isEqualToString:@"key"]) {
            unsigned short code = p[1].intValue;
            NSString *chars = code == 36 ? @"\r" : code == 49 ? @" " : code == 48 ? @"\t" : code == 53 ? @"\x1b" : @"";
            for (NSEventType t = NSEventTypeKeyDown; t <= NSEventTypeKeyUp; t++) {
                NSEvent *e = [NSEvent new];
                e.type = t; e.keyCode = code; e.characters = chars; e.charactersIgnoringModifiers = chars;
                e.timestamp = NSProcessInfo.processInfo.systemUptime; e.window = w; e.modifierFlags = 0;
                if (!gEventQueue) gEventQueue = [NSMutableArray new];
                [gEventQueue addObject:e];
            }
            SHIMLog(@"SHIM key %d", code);
        } else if ([p[0] isEqualToString:@"pbwrite"] || [p[0] isEqualToString:@"alert"]) {
            // Debug channel: pbwrite <utf8...> writes the system clipboard
            // string; alert <title>|<message> presents a bridged NSAlert.
            NSRange sp = [raw rangeOfString:@" "];
            NSString *body = sp.location == NSNotFound ? @"" : [raw substringFromIndex:sp.location + 1];
            ShimSystemIntegrationOp(p[0], body);
        } else if ([p[0] isEqualToString:@"text"] || [p[0] isEqualToString:@"mark"]) {
            // Debug text injection (debug channel only): push the rest of the
            // line through the bridge's real commit path into the attached text
            // client, so automated runs can verify CJK text without an IME.
            // "mark" stages composition; "unmark" commits it like a final IME
            // commit. No product behaviour changes: this is the debug channel.
            NSRange sp = [raw rangeOfString:@" "];
            NSString *body = sp.location == NSNotFound ? @"" : [raw substringFromIndex:sp.location + 1];
            ShimDebugTextInputOp(p[0], body);
        } else if ([p[0] isEqualToString:@"rumble"]) {
            // Debug channel: rumble [low] [high] [ms] / rumble stop — native
            // haptics bridge (libShim_ForceFeedback). Debug only.
            ShimRumbleDebugOp(raw);
        } else if ([p[0] isEqualToString:@"crashsegv"] || [p[0] isEqualToString:@"crashabort"] ||
                   [p[0] isEqualToString:@"crashexc"]) {
            // Debug channel (card 16a): deliberately crash the process to verify
            // the shim crash reporting end to end. crashsegv raises SIGSEGV,
            // crashabort raises SIGABRT (the shim handler logs and re-raises so
            // the system .ips is still written), crashexc throws an uncaught
            // NSException through the shim uncaught-exception handler. Debug
            // only — a normal run never triggers these.
            if ([p[0] isEqualToString:@"crashsegv"]) {
                SHIMLog(@"SHIM crash test: raising SIGSEGV");
                raise(SIGSEGV);
            } else if ([p[0] isEqualToString:@"crashabort"]) {
                SHIMLog(@"SHIM crash test: raising SIGABRT");
                raise(SIGABRT);
            } else {
                SHIMLog(@"SHIM crash test: throwing uncaught NSException");
                [NSException raise:@"ShimCrashTest" format:@"shim_input crashexc debug command"];
            }
        }
    }
}

// MARK: Generic gamepad -> pointer / click / wheel / key translator
// IOKit.m: buttons[0..14] = HID usages 1..15 (A,B,X,Y,LB,RB,LS,RS,Start,Back,Guide,DPad U/D/L/R),
// axes[0..5] = X, Y, Z(LT), Rx, Ry, Rz(RT) in -32767..32767.
static void (*gShimPadSnapshotFn)(int *, int *);
static void ShimPadSnapshot(int *buttons, int *axes) {
    if (!gShimPadSnapshotFn)
        gShimPadSnapshotFn = (void (*)(int *, int *))dlsym(RTLD_DEFAULT, "ShimHidPadSnapshot");
    if (gShimPadSnapshotFn) { gShimPadSnapshotFn(buttons, axes); return; }
    memset(buttons, 0, 15 * sizeof(int));
    memset(axes, 0, 6 * sizeof(int));
}

static CGPoint gShimPadPoint;       // pointer position in window pixels, origin top-left
static BOOL gShimPadPointValid;
static int gShimPadPrev[15];
static CFAbsoluteTime gShimPadLastTick;
static CFTimeInterval gShimPadWheelAt;

static void ShimPadPost(NSEventType type, CGPoint loc, NSWindow *w) {
    NSEvent *e = [NSEvent new];
    e.type = type;
    e.locationInWindow = loc;
    e.timestamp = NSProcessInfo.processInfo.systemUptime;
    e.window = w;
    e.clickCount = 1;
    if (type == NSEventTypeRightMouseDown || type == NSEventTypeRightMouseUp) e.buttonNumber = 1;
    ShimDispatch(e);
}

static void ShimPadKey(unsigned short code, NSString *chars, NSWindow *w) {
    for (NSEventType t = NSEventTypeKeyDown; t <= NSEventTypeKeyUp; t++) {
        NSEvent *e = [NSEvent new];
        e.type = t;
        e.keyCode = code;
        e.characters = chars;
        e.charactersIgnoringModifiers = chars;
        e.timestamp = NSProcessInfo.processInfo.systemUptime;
        e.window = w;
        ShimDispatch(e);
    }
}

static void ShimPadWheel(CGFloat dy, CGPoint loc, NSWindow *w) {
    NSEvent *e = [NSEvent new];
    e.type = NSEventTypeScrollWheel;
    e.locationInWindow = loc;
    e.timestamp = NSProcessInfo.processInfo.systemUptime;
    e.window = w;
    e.scrollingDeltaX = e.deltaX = 0;
    e.scrollingDeltaY = e.deltaY = dy;
    e.hasPreciseScrollingDeltas = YES;
    ShimDispatch(e);
}

static BOOL gShimPadDirty;
void ShimPadNudge(float dx, float dy) {
    gShimPadPoint.x += dx;
    gShimPadPoint.y += dy;
    gShimPadDirty = YES;
}

static void ShimPollGamepad(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gShimPadLastTick && now - gShimPadLastTick < 1.0 / 120.0) return;
    double dt = gShimPadLastTick ? now - gShimPadLastTick : 1.0 / 60.0;
    gShimPadLastTick = now;
    NSWindow *w = gWindows.lastObject;
    if (!w) return;
    int b[15], ax[6];
    ShimPadSnapshot(b, ax);
    static int sPadPolls; static CFAbsoluteTime sPadLogAt;
    if (ShimDebugLog()) {
        sPadPolls++;
        if (now - sPadLogAt >= 1.0) {
            SHIMLog(@"SHIM pad poll rate=%d/s ax=(%d,%d) ptr=(%.0f,%.0f) dt=%.3f", sPadPolls, ax[0], ax[1], gShimPadPoint.x, gShimPadPoint.y, dt);
            sPadPolls = 0; sPadLogAt = now;
        }
    }
    CGSize sz = w.frame.size;
    CGFloat wpx = sz.width, hpx = sz.height;
    if (wpx <= 0 || hpx <= 0) return;
    if (!gShimPadPointValid) { gShimPadPoint = CGPointMake(wpx * 0.5, hpx * 0.5); gShimPadPointValid = YES; }
    CGFloat sx = ax[0] / 32767.0, sy = ax[1] / 32767.0;
    if (fabs(sx) < 0.2) sx = 0;
    if (fabs(sy) < 0.2) sy = 0;
    CGFloat dx = sx * 1400.0 * dt, dy = sy * 1400.0 * dt;
    CGFloat step = 600.0 * dt;
    if (b[13]) dx -= step;   // d-pad left
    if (b[14]) dx += step;   // d-pad right
    if (b[11]) dy -= step;   // d-pad up
    if (b[12]) dy += step;   // d-pad down
    BOOL moved = (dx != 0 || dy != 0 || gShimPadDirty);
    gShimPadDirty = NO;
    if (moved) {
        gShimPadPoint.x += dx;
        gShimPadPoint.y += dy;
        if (gShimPadPoint.x < 0) gShimPadPoint.x = 0;
        if (gShimPadPoint.x > wpx) gShimPadPoint.x = wpx;
        if (gShimPadPoint.y < 0) gShimPadPoint.y = 0;
        if (gShimPadPoint.y > hpx) gShimPadPoint.y = hpx;
        ShimPadPost(NSEventTypeMouseMoved, CGPointMake(gShimPadPoint.x, hpx - gShimPadPoint.y), w);
    }
    CGPoint loc = CGPointMake(gShimPadPoint.x, hpx - gShimPadPoint.y);
    if (b[0] && !gShimPadPrev[0]) {   // A = left click
        ShimPadPost(NSEventTypeMouseMoved, loc, w);
        ShimPadPost(NSEventTypeLeftMouseDown, loc, w);
    }
    if (!b[0] && gShimPadPrev[0]) ShimPadPost(NSEventTypeLeftMouseUp, loc, w);
    if (b[1] && !gShimPadPrev[1]) {   // B = right click
        ShimPadPost(NSEventTypeMouseMoved, loc, w);
        ShimPadPost(NSEventTypeRightMouseDown, loc, w);
    }
    if (!b[1] && gShimPadPrev[1]) ShimPadPost(NSEventTypeRightMouseUp, loc, w);
    if (b[2] && !gShimPadPrev[2]) ShimPadKey(36, @"\r", w);      // X = Return
    if (b[3] && !gShimPadPrev[3]) ShimPadKey(53, @"\x1b", w);    // Y = Escape
    if (b[8] && !gShimPadPrev[8]) ShimPadKey(36, @"\r", w);      // Start = Return
    if (b[9] && !gShimPadPrev[9]) ShimPadKey(53, @"\x1b", w);    // Back = Escape
    if (b[4] && !gShimPadPrev[4]) ShimPadWheel(60.0, loc, w);    // LB = wheel up
    if (b[5] && !gShimPadPrev[5]) ShimPadWheel(-60.0, loc, w);   // RB = wheel down
    if (ax[2] > 8000 && now - gShimPadWheelAt > 0.12) { ShimPadWheel(40.0, loc, w); gShimPadWheelAt = now; }
    if (ax[5] > 8000 && now - gShimPadWheelAt > 0.12) { ShimPadWheel(-40.0, loc, w); gShimPadWheelAt = now; }
    for (int i = 0; i < 15; i++) gShimPadPrev[i] = b[i] ? 1 : 0;
    static int logged;
    if (!logged && (moved || b[0] || b[1])) {
        logged = 1;
        SHIMLog(@"SHIM pad translator active: pointer=(%.0f,%.0f) w=%.0fx%.0f", gShimPadPoint.x, gShimPadPoint.y, wpx, hpx);
    }
}

@implementation NSApplication
SHIM_RESOLVE
+ (instancetype)sharedApplication {
    if (!NSApp) { NSApp = [self new]; gWindows = [NSMutableArray new]; }
    return NSApp;
}
- (BOOL)setActivationPolicy:(NSInteger)policy { return YES; }
- (void)activateIgnoringOtherApps:(BOOL)flag {}
- (void)finishLaunching {}
- (NSArray *)windows { return gWindows; }
- (void)terminate:(id)sender {
    SHIMLog(@"SHIM -[NSApplication terminate:] sender=%@", sender);
    void *frames[64];
    int n = backtrace(frames, 64);
    NSString *exeName = NSProcessInfo.processInfo.processName;
    for (int i = 0; i < n; i++) {
        Dl_info info;
        if (dladdr(frames[i], &info) && info.dli_fname && exeName.UTF8String &&
            strstr(info.dli_fname, exeName.UTF8String))
            SHIMLog(@"SHIM terminate frame %d: +0x%lx", i, (unsigned long)((char *)frames[i] - (char *)info.dli_fbase));
    }
    exit(0);
}
- (void)sendEvent:(NSEvent *)e { [e.window sendEvent:e]; }
- (NSWindow *)keyWindow { return gWindows.lastObject; }
- (NSWindow *)mainWindow { return gWindows.lastObject; }
- (void)run {
    if (gUIKitStarted) { for (;;) CFRunLoopRun(); }  // UIKit already up (game polled first)
    SHIMLog(@"SHIM -[NSApplication run] -> UIApplicationMain");
    UIApplicationMain(*_NSGetArgc(), *_NSGetArgv(), @"UIApplication", @"ShimAppDelegate");  // Info.plist NSPrincipalClass is the Mac app class
}
- (BOOL)isRunning { return gUIKitStarted; }
- (NSUInteger)presentationOptions { return gPresentationOptions; }
- (void)setPresentationOptions:(NSUInteger)o { gPresentationOptions = o; }
- (BOOL)isActive { return YES; }
- (void)stop:(id)sender {}
- (void)updateWindows {}
- (NSEvent *)currentEvent { return gCurrentEvent; }
- (void)postEvent:(NSEvent *)e atStart:(BOOL)atStart {
    if (!gEventQueue) gEventQueue = [NSMutableArray new];
    if (atStart) [gEventQueue insertObject:e atIndex:0]; else [gEventQueue addObject:e];
}
- (void)discardEventsMatchingMask:(uint64_t)mask beforeEvent:(NSEvent *)last {
    NSIndexSet *drop = [gEventQueue indexesOfObjectsPassingTest:^BOOL(NSEvent *e, NSUInteger i, BOOL *stop) {
        if (e == last) { *stop = YES; return NO; }
        return (mask & (1ULL << e.type)) != 0;
    }];
    [gEventQueue removeObjectsAtIndexes:drop];
}
- (NSEvent *)nextEventMatchingMask:(uint64_t)mask untilDate:(NSDate *)date inMode:(NSString *)mode dequeue:(BOOL)dequeue {
    if (!gUIKitStarted) ShimStartUIKitOnFiber();
    ShimPollInputFile();
    ShimPollGamepad();
    NSEvent *e = ShimTakeEvent(mask, dequeue);
    NSTimeInterval wait = date ? date.timeIntervalSinceNow : 0;
    while (!e) {  // let iOS deliver input (our touch/key handlers queue it), until an event or the date
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, MAX(0, MIN(wait, 0.25)), true);
        ShimPollInputFile();
        ShimPollGamepad();
        e = ShimTakeEvent(mask, dequeue);
        wait = date ? date.timeIntervalSinceNow : 0;
        if (wait <= 0) break;
    }
    if (e && dequeue) gCurrentEvent = e;
    static unsigned polls, delivered; static CFAbsoluteTime last;
    polls++; if (e && dequeue) delivered++;
    if (CFAbsoluteTimeGetCurrent() - last > 5) {  // is input reaching a polling game?
        if (ShimDebugLog()) SHIMLog(@"SHIM polls=%u delivered=%u queued=%lu (last 5 s)", polls, delivered, (unsigned long)gEventQueue.count);
        polls = delivered = 0; last = CFAbsoluteTimeGetCurrent();
    }
    return e;
}
@end

// Delegate class from the main nib's source XML (designable.nib), e.g. Unity's PlayerAppDelegate.
// The class in the main executable that adopts NSApplicationDelegate (matched by protocol name).
static NSString *ExeDelegateClass(void) {
    unsigned n = 0;
    const char **names = objc_copyClassNamesForImage(_dyld_get_image_name(0), &n);
    NSString *found = nil;
    for (unsigned i = 0; i < n && !found; i++) {
        unsigned pc = 0;
        Protocol * __unsafe_unretained *ps = class_copyProtocolList(objc_getClass(names[i]), &pc);
        for (unsigned j = 0; j < pc; j++)
            if (!strcmp(protocol_getName(ps[j]), "NSApplicationDelegate")) found = @(names[i]);
        free(ps);
    }
    free(names);
    return found;
}

static NSString *NibDelegateClass(NSString *nibName) {
    // bundlePath is the Mac root (see RuntimeHooks.m), so this is the Mac app's own nib
    NSString *path = [NSBundle.mainBundle.bundlePath stringByAppendingFormat:@"/Contents/Resources/%@.nib/designable.nib", nibName];
    NSString *xml = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!xml) return ExeDelegateClass();  // compiled nib (a single NIBArchive file, e.g. No Man's Sky)
    NSRegularExpression *outlet = [NSRegularExpression regularExpressionWithPattern:@"<outlet property=\"delegate\" destination=\"([^\"]+)\"" options:0 error:nil];
    NSTextCheckingResult *m = xml ? [outlet firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)] : nil;
    if (!m) return nil;
    NSString *dest = [xml substringWithRange:[m rangeAtIndex:1]];
    NSString *pattern = [NSString stringWithFormat:@"id=\"%@\"[^>]*customClass=\"([^\"]+)\"", dest];
    NSRegularExpression *obj = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *c = [obj firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)];
    return c ? [xml substringWithRange:[c rangeAtIndex:1]] : nil;
}

// AppKit's event path: local monitors (may swallow/replace), then -[NSApp sendEvent:].
// Once a game polls (see ShimStartUIKitOnFiber), input is queued for its loop instead.
static void ShimDispatch(NSEvent *e) {
    if (!e.window) e.window = gWindows.lastObject;
    if (gPolling) { [gEventQueue addObject:e]; return; }
    for (NSArray *m in [gMonitors copy]) {
        if (!([m[0] unsignedLongLongValue] & (1ULL << e.type))) continue;
        e = ((NSEvent *(^)(NSEvent *))m[1])(e);
        if (!e) return;
    }
    [(NSApplication *)NSApp sendEvent:e];
}

__attribute__((visibility("default"))) int NSApplicationMain(int argc, const char *argv[]) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    Class principal = NSClassFromString(info[@"NSPrincipalClass"]) ?: [NSApplication class];
    NSApplication *app = [principal sharedApplication];
    NSString *delegateName = info[@"SHIMAppDelegate"] ?: NibDelegateClass(info[@"NSMainNibFile"]);
    static id delegate;  // nib top-level objects are retained by the nib owner; keep it alive
    delegate = [NSClassFromString(delegateName) new];
    SHIMLog(@"SHIM NSApplicationMain principal=%@ delegate=%@ (%@)", principal, delegateName, delegate);
    app.delegate = delegate;
    [app run];
    return 0;
}

// MARK: UIKit side

@interface ShimViewController : UIViewController
@end
// USB HID keyboard usage -> macOS virtual key code (kVK_*).
static int ShimMacKeyCode(long hid) {
    static const short letters[26] = {0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6};
    static const short digits[10] = {18, 19, 20, 21, 23, 22, 26, 28, 25, 29};  // 1..9, 0
    static const short fkeys[12] = {122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111};
    if (hid >= 4 && hid <= 29) return letters[hid - 4];
    if (hid >= 30 && hid <= 39) return digits[hid - 30];
    if (hid >= 58 && hid <= 69) return fkeys[hid - 58];
    switch (hid) {
        case 40: return 36;  case 41: return 53;  case 42: return 51;  case 43: return 48;  case 44: return 49;
        case 45: return 27;  case 46: return 24;  case 47: return 33;  case 48: return 30;  case 49: return 42;
        case 51: return 41;  case 52: return 39;  case 53: return 50;  case 54: return 43;  case 55: return 47;
        case 56: return 44;  case 57: return 57;  case 74: return 115; case 75: return 116; case 76: return 117;
        case 77: return 119; case 78: return 121; case 79: return 124; case 80: return 123; case 81: return 125;
        case 82: return 126; case 224: return 59; case 225: return 56; case 226: return 58; case 227: return 55;
        case 228: return 62; case 229: return 60; case 230: return 61; case 231: return 54;
    }
    return -1;
}

static NSUInteger ShimMacModifiers(UIKeyModifierFlags f) {
    NSUInteger m = 0;
    if (f & UIKeyModifierAlphaShift) m |= 1 << 16;
    if (f & UIKeyModifierShift) m |= 1 << 17;
    if (f & UIKeyModifierControl) m |= 1 << 18;
    if (f & UIKeyModifierAlternate) m |= 1 << 19;
    if (f & UIKeyModifierCommand) m |= 1 << 20;
    return m;
}

@implementation ShimViewController
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)viewDidAppear:(BOOL)animated { [super viewDidAppear:animated]; [self becomeFirstResponder]; }

// Rotation / resize support (card: scene lifecycle). The Mac app behind the
// shim expects a resizable, rotatable surface: report every iPad orientation,
// let the system autorotate, and on every size/orientation/trait change sync
// the game window and re-notify it through the existing resize path.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad)
        return UIInterfaceOrientationMaskAll;
    return UIInterfaceOrientationMaskAllButUpsideDown;
}
- (BOOL)shouldAutorotate { return YES; }
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        (void)ctx;
        CGRect nb = self.view.bounds;
        ShimSceneHandleSizeChange(nb.size);
    }];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIWindowScene *scene = self.view.window.windowScene;
    NSInteger o = ShimInterfaceOrientation(scene);
    if (o != gShimLastOrientation) {
        SHIMLog(@"SHIM scene orientation changed to %@", ShimOrientationName(o));
        ShimSceneHandleSizeChange(self.view.bounds.size);
    }
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (@available(iOS 17.0, *)) {
        if ([self.traitCollection displayScale] != previousTraitCollection.displayScale ||
            [self.traitCollection horizontalSizeClass] != previousTraitCollection.horizontalSizeClass) {
            ShimSceneHandleSizeChange(self.view.bounds.size);
        }
    } else {
        if (self.traitCollection.displayScale != previousTraitCollection.displayScale) {
            ShimSceneHandleSizeChange(self.view.bounds.size);
        }
    }
}
- (void)sendPresses:(NSSet<UIPress *> *)presses down:(BOOL)down {
    for (UIPress *press in presses) {
        UIKey *key = press.key;
        if (!key) continue;
        int code = ShimMacKeyCode(key.keyCode);
        if (code < 0) continue;
        NSUInteger before = gModifiers;
        gModifiers = ShimMacModifiers(key.modifierFlags);
        BOOL modifierKey = key.keyCode >= 224 && key.keyCode <= 231;
        NSEvent *e = [NSEvent new];
        e.type = modifierKey ? NSEventTypeFlagsChanged : (down ? NSEventTypeKeyDown : NSEventTypeKeyUp);
        if (modifierKey && before == gModifiers) continue;
        e.keyCode = code;
        e.characters = key.characters;
        e.charactersIgnoringModifiers = key.charactersIgnoringModifiers;
        e.modifierFlags = gModifiers;
        e.timestamp = press.timestamp;
        e.locationInWindow = gMouse;
        ShimDispatch(e);
    }
}
@end

// ---------------------------------------------------------------------------
// Native text input bridge: when the engine's text subsystem needs text input
// it creates its platform text client — an AppKit view implementing
// -insertText:replacementRange: (the public text-input contract; the cocoa
// backend of a cross-platform SDL stack uses exactly this shape for its field
// editor) — adds it to the window and makes it first responder. We detect
// that contract on the shim's fake AppKit classes and, in place of the
// (absent) platform text system, give the engine a real UIKit input surface
// so the system keyboard appears, including CJK IME composition. Committed
// text is handed to the engine client's -insertText:replacementRange: exactly
// as the platform text system would; composition stays local; backspace is
// re-injected as the same key event the hardware keyboard path uses. Nothing
// here names a particular app or engine: the hook is the public text-client
// interface, and no executable addresses or offsets are involved.
//
// Input surface (card 09e): a real, nearly invisible UITextField — the one
// UIKit text view that reliably raises the system keyboard for a first
// responder in the key window of an active app. The field is 1x1 at the
// screen bottom (alpha 0.02), autocorrect / capitalisation / spell-check /
// smart quotes off; the engine owns the text, so the field never accumulates
// it. A hand-rolled UITextInput view was tried first and never presented the
// keyboard on device (cards 09b-09d).
//
// Startup safety (card 09e, R2): the engine attaches its client during
// startup, before the app is active. Creating the UIKit surface — and making
// it first responder — at that moment races CoreFoundation's lazy
// notification-centre initialisation against the engine's own startup
// registrations (cold-start SIGSEGV, cards 09b-09d). So attach only records
// the client pointer: no view is created and first responder is not touched
// until the app is active and startup has had time to finish (deferred
// creation >=2 s after attach, rechecked every second up to 15 s), or a kb /
// text debug command asks for it on demand. The bridge registers no
// NSNotificationCenter observer through the hooked observer-registration
// path; the keyboard-show diagnostic uses the block API at deferred-creation
// time, long after the cold-start race window.
// ---------------------------------------------------------------------------
static UILabel *gShimMarkedLabel;
static NSString *gShimMarkedStaged;  // debug "mark" staging (overlay simulation)

// Composition preview: shows the IME's marked text (pinyin etc.) until it is
// committed, so the user can see what they are building. The game's own field
// keeps showing committed text only. Never creates the label just to hide it:
// the detach path can run at startup and must stay UIKit-quiet.
static void ShimTextInputShowMarked(NSString *marked) {
    if (!marked.length) {
        if (gShimMarkedLabel) gShimMarkedLabel.hidden = YES;
        return;
    }
    if (!gRootVC.view) return;
    if (!gShimMarkedLabel) {
        gShimMarkedLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 60, gRootVC.view.bounds.size.width, 28)];
        gShimMarkedLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        gShimMarkedLabel.textAlignment = NSTextAlignmentCenter;
        gShimMarkedLabel.textColor = [UIColor colorWithWhite:1 alpha:0.85];
        gShimMarkedLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
        gShimMarkedLabel.font = [UIFont systemFontOfSize:17];
        [gRootVC.view addSubview:gShimMarkedLabel];
    }
    gShimMarkedLabel.text = marked;
    gShimMarkedLabel.hidden = NO;
}

// --- engine client delivery -------------------------------------------------

static void ShimTextBridgeCommit(NSString *s) {
    if (!s.length) return;
    id client = gShimTextClient;
    if (client && [client respondsToSelector:@selector(insertText:replacementRange:)]) {
        ((void (*)(id, SEL, id, NSRange))objc_msgSend)(client, @selector(insertText:replacementRange:), s, NSMakeRange(0, 0));
        SHIMLog(@"SHIM text bridge commit %lu chars -> client", (unsigned long)s.length);
    } else {
        SHIMLog(@"SHIM text bridge commit %lu chars (no client)", (unsigned long)s.length);
    }
}

// Re-inject a delete as the hardware keyboard's delete key (51) so the
// engine's own key handling (selection, field limits, sound) sees a genuine
// press. pair=YES adds the matching key-up (the hardware path's shape, used
// for keyboard backspace); the del debug command keeps the proven key-down-
// only shape.
static void ShimTextBridgeInjectDelete(BOOL pair) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSEvent *e = [NSEvent new];
        e.type = NSEventTypeKeyDown;
        e.keyCode = 51;  // delete key
        e.characters = @"\x7f";
        e.charactersIgnoringModifiers = @"\x7f";
        e.modifierFlags = gModifiers;
        e.timestamp = CACurrentMediaTime();
        e.locationInWindow = gMouse;
        ShimDispatch(e);
        if (pair) {
            NSEvent *u = [NSEvent new];
            u.type = NSEventTypeKeyUp;
            u.keyCode = 51;
            u.characters = @"\x7f";
            u.charactersIgnoringModifiers = @"\x7f";
            u.modifierFlags = gModifiers;
            u.timestamp = CACurrentMediaTime();
            u.locationInWindow = gMouse;
            ShimDispatch(u);
        }
        SHIMLog(@"SHIM text bridge delete injected (pair=%d)", pair);
    });
}

// --- the hidden input surface -------------------------------------------------

@interface ShimTextInputFieldDelegate : NSObject <UITextFieldDelegate>
@end

@implementation ShimTextInputFieldDelegate

- (BOOL)textFieldShouldBeginEditing:(UITextField *)tf {
    SHIMLog(@"SHIM text bridge field begin editing fr=%d state=%ld", tf.isFirstResponder, (long)UIApplication.sharedApplication.applicationState);
    return YES;
}

- (void)textFieldDidEndEditing:(UITextField *)tf {
    SHIMLog(@"SHIM text bridge field end editing");
}

- (BOOL)textField:(UITextField *)tf shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)s {
    if (tf.markedTextRange) {
        // IME composition in progress: preview the marked text, never commit it.
        ShimTextInputShowMarked(tf.text);
        return YES;  // let the field hold the composition
    }
    if (s.length == 0) {
        // Keyboard backspace: forward as the hardware delete key (51).
        tf.text = @"";
        ShimTextInputShowMarked(nil);
        ShimTextBridgeInjectDelete(YES);
        return NO;
    }
    // Committed input (including CJK final commit): hand it to the engine
    // client; the field stays empty because the engine owns the text.
    tf.text = @"";
    ShimTextInputShowMarked(nil);
    ShimTextBridgeCommit(s);
    return NO;
}

- (void)textFieldDidChange:(UITextField *)tf {
    // Backstop commit: some IME flows finish composition without a clean
    // shouldChangeCharactersInRange commit call.
    if (tf.markedTextRange) {
        ShimTextInputShowMarked(tf.text);
        return;
    }
    if (tf.text.length) {
        NSString *s = tf.text;
        tf.text = @"";
        ShimTextInputShowMarked(nil);
        ShimTextBridgeCommit(s);
    }
}

@end

static UITextField *gShimTextInputField;
static ShimTextInputFieldDelegate *gShimTextFieldDelegate;
static BOOL gShimKbShowSeen;

// Create the hidden input surface (once). Called from the deferred creator
// (post-startup) and from the kb debug command — never from the attach path.
static void ShimTextInputFieldEnsure(void) {
    if (gShimTextInputField) return;
    if (!gRootVC.view) return;
    CGRect b = gRootVC.view.bounds;
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, MAX(0, b.size.height - 2), 1, 1)];
    tf.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    tf.alpha = 0.02;  // presentable but invisible (a fully transparent view may not raise the keyboard)
    tf.clipsToBounds = YES;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.spellCheckingType = UITextSpellCheckingTypeNo;
    tf.smartQuotesType = UITextSmartQuotesTypeNo;
    tf.smartDashesType = UITextSmartDashesTypeNo;
    tf.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    tf.keyboardType = UIKeyboardTypeDefault;
    tf.returnKeyType = UIReturnKeyDefault;
    gShimTextFieldDelegate = [ShimTextInputFieldDelegate new];
    tf.delegate = gShimTextFieldDelegate;
    gShimTextInputField = tf;
    [gRootVC.view addSubview:tf];
    SHIMLog(@"SHIM text bridge field created (1x1, alpha 0.02, traits off)");
    // Keyboard presentation diagnostic. The block API does not route through
    // the hooked selector-based observer-registration path, and this runs at
    // deferred-creation time — after the cold-start race window.
    [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillShowNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        gShimKbShowSeen = YES;
        SHIMLog(@"SHIM text bridge UIKeyboardWillShow seen");
    }];
}

// Deferred input-surface creation (R2 fix): wait until the app is active (and
// startup has had >=2 s), then create the surface and make it first responder
// once. Rechecks every second, up to 15 s; stops if the client detached.
static int gShimBridgeDeferredTries;
static BOOL gShimBridgeDeferredPending;

static void ShimTextBridgeDeferredCreate(void) {
    if (!gShimTextClient) { gShimBridgeDeferredPending = NO; return; }
    BOOL active = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    if (!active && gShimBridgeDeferredTries < 15) {
        gShimBridgeDeferredTries++;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ShimTextBridgeDeferredCreate();
        });
        return;
    }
    gShimBridgeDeferredPending = NO;
    ShimTextInputFieldEnsure();
    if (!gShimTextInputField) return;
    if (!gShimTextInputField.isFirstResponder) {
        [gShimTextInputField becomeFirstResponder];
        SHIMLog(@"SHIM text bridge deferred surface firstResponder=%d state=%ld kbShow=%d tries=%d",
               gShimTextInputField.isFirstResponder, (long)UIApplication.sharedApplication.applicationState, gShimKbShowSeen, gShimBridgeDeferredTries);
    }
}

static void ShimTextBridgeScheduleDeferred(void) {
    if (gShimBridgeDeferredPending) return;
    gShimBridgeDeferredPending = YES;
    gShimBridgeDeferredTries = 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ShimTextBridgeDeferredCreate();
    });
}

// Debug-channel text operations (scripted input file): text / del / kb /
// mark / unmark. Runs on the main queue; debug channel only, no product
// behaviour changes. kb uses (and creates on demand) the input surface; the
// other commands deliver through the engine client directly.
static void ShimDebugTextInputOp(NSString *op, NSString *body) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([op isEqualToString:@"del"]) {
            ShimTextBridgeInjectDelete(NO);  // proven key-down-only shape
        } else if ([op isEqualToString:@"kb"]) {
            ShimTextInputFieldEnsure();
            if (!gShimTextInputField) { SHIMLog(@"SHIM text bridge debug kb: no input field (no root view)"); return; }
            [gShimTextInputField resignFirstResponder];
            [gShimTextInputField becomeFirstResponder];
            BOOL keywin = NO;
            for (UIWindow *w in UIApplication.sharedApplication.windows) if (w.isKeyWindow) { keywin = YES; break; }
            SHIMLog(@"SHIM text bridge debug kb firstResponder=%d state=%ld kbShow=%d keywin=%d",
                   gShimTextInputField.isFirstResponder, (long)UIApplication.sharedApplication.applicationState, gShimKbShowSeen, keywin);
        } else if ([op isEqualToString:@"mark"]) {
            // Composition staging for the debug channel: the overlay previews
            // it and unmark commits it. Real IME composition flows through
            // the field delegate (markedTextRange) and cannot be driven from
            // the debug channel — that is a method limitation, not a gap.
            gShimMarkedStaged = [body copy] ?: @"";
            ShimTextInputShowMarked(gShimMarkedStaged);
            SHIMLog(@"SHIM text bridge debug mark staged len=%lu", (unsigned long)gShimMarkedStaged.length);
        } else if ([op isEqualToString:@"unmark"]) {
            if (gShimMarkedStaged.length) {
                ShimTextBridgeCommit(gShimMarkedStaged);
                gShimMarkedStaged = nil;
            }
            ShimTextInputShowMarked(nil);
            SHIMLog(@"SHIM text bridge debug unmark fired");
        } else {  // text
            if (!body.length) { SHIMLog(@"SHIM text bridge debug text: empty body"); return; }
            ShimTextBridgeCommit(body);
        }
    });
}

// Client discrimination (card 09c): a real text client implements the
// platform text-input contract on its own class chain. The shim's
// missing-selector stubs also install such selectors on demand, so a bare
// lookup cannot tell them apart: inspect the resolved method's implementation.
// A method whose IMP is the missing stub was never implemented by the class
// itself (the engine dispatched the selector once and the shim answered with
// a stub) and must not become the injection target; only a native
// implementation identifies an engine-side client (e.g. a field editor).
static BOOL ShimIsTextClient(id v) {
    if (!v || [v isKindOfClass:UIView.class]) return NO;
    Method m = class_getInstanceMethod(object_getClass(v), @selector(insertText:replacementRange:));
    if (!m) return NO;
    IMP imp = method_getImplementation(m);
    if (imp == (IMP)ShimMissing || imp == (IMP)ShimMissingInit) return NO;
    return YES;
}

// Attach a text client: record it, nothing else. No UIKit view is created and
// first responder is not touched here — that work is deferred until the app
// is active (R2: startup-time UIKit/CF work races the engine's startup
// registrations). A refocus of the already-attached client also only
// re-arms the deferred check (which re-raises a resigned surface); the kb
// debug command raises it immediately. via distinguishes the signal:
// "makeFirstResponder" is authoritative (the engine focused this client —
// even for the same client); "addSubview" only sets the target when none is
// attached yet, so a later stray client cannot overwrite the focused field
// editor.
static void ShimTextBridgeAttach(id client, NSString *via) {
    if (!client) return;
    BOOL authoritative = [via isEqualToString:@"makeFirstResponder"];
    if (client == gShimTextClient) {
        SHIMLog(@"SHIM text bridge refocus client=%@ via=%@ (deferred path owns presentation)", NSStringFromClass([client class]), via);
        ShimTextBridgeScheduleDeferred();
        return;
    }
    if (gShimTextClient && !authoritative) {
        SHIMLog(@"SHIM text bridge candidate ignored client=%@ via=%@ (keeping %@)", NSStringFromClass([client class]), via, NSStringFromClass([gShimTextClient class]));
        return;
    }
    gShimTextClient = client;
    SHIMLog(@"SHIM text bridge attach client=%@ via=%@ (surface deferred)", NSStringFromClass([client class]), via);
    ShimTextBridgeScheduleDeferred();
}

static void ShimTextBridgeDetach(void) {
    if (!gShimTextClient) return;
    SHIMLog(@"SHIM text bridge detach client=%@", NSStringFromClass([gShimTextClient class]));
    gShimTextClient = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [gShimTextInputField resignFirstResponder];
        gShimTextInputField.text = @"";
        ShimTextInputShowMarked(nil);
        if (gRootVC) [gRootVC becomeFirstResponder];  // hardware keyboard path resumes
    });
}

@interface ShimAppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation ShimAppDelegate
@end

// ProMotion: iOS only raises an app's render cadence above 60 Hz when the app
// supplies a preferred frame rate range through an active CADisplayLink (or a
// CAAnimation); Info.plist and AppOptions alone do nothing on iPad. The game has
// no display link of its own, so ask for the screen's maximum refresh rate here.
// https://developer.apple.com/documentation/quartzcore/optimizing-iphone-and-ipad-apps-to-support-promotion-displays
@interface ShimPromotionRequester : NSObject
@end
@implementation ShimPromotionRequester
- (void)shimTick:(CADisplayLink *)link {
    static int ticks;
    ticks++;
    if (ticks <= 2 || ticks % 300 == 0)
        if (ShimDebugLog()) SHIMLog(@"SHIM ProMotion tick %d duration=%.5f target=%.3f", ticks, link.duration, link.targetTimestamp);
}
@end

static CADisplayLink *gProMotionLink;
static ShimPromotionRequester *gProMotionRequester;
static void ShimRequestHighRefreshRate(UIWindowScene *scene) {
    if (gProMotionLink) return;
    UIScreen *screen = scene.screen;
    NSInteger maxFPS = screen.maximumFramesPerSecond;
    SHIMLog(@"SHIM ProMotion screen maxFPS=%ld bounds=%@", (long)maxFPS, NSStringFromCGRect(screen.bounds));
    if (maxFPS <= 60) return;
    gProMotionRequester = [ShimPromotionRequester new];
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:gProMotionRequester selector:@selector(shimTick:)];
    link.preferredFrameRateRange = CAFrameRateRangeMake(60, maxFPS, maxFPS);
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    gProMotionLink = link;
    SHIMLog(@"SHIM ProMotion link added range=%.0f..%.0f preferred=%.0f",
          link.preferredFrameRateRange.minimum, link.preferredFrameRateRange.maximum,
          link.preferredFrameRateRange.preferred);
}


// MARK: On-screen virtual gamepad (shared shim, generic: any game that reads gamepads)

static void (*gShimVpadSetFn)(int, int, int);
static int gShimVpadAttached;

static void ShimVpadSet(int kind, int idx, int val) {
    if (!gShimVpadSetFn) gShimVpadSetFn = (void (*)(int, int, int))dlsym(RTLD_DEFAULT, "ShimHidVirtualPadSet");
    if (gShimVpadSetFn) gShimVpadSetFn(kind, idx, val);
}

static void ShimVpadAttach(void) {
    if (gShimVpadAttached) return;
    gShimVpadAttached = 1;
    ShimVpadSet(2, 0, 1);
}

@interface ShimVpadButton : UIView
@property (nonatomic, assign) int hidButton;
@property (nonatomic, assign) int hidAxis;
@end
@implementation ShimVpadButton
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    ShimVpadAttach();
    if (self.hidButton >= 0) ShimVpadSet(0, self.hidButton, 1);
    if (self.hidAxis >= 0) ShimVpadSet(1, self.hidAxis, 32767);
    self.alpha = 0.5;
}
- (void)shimRelease {
    if (self.hidButton >= 0) ShimVpadSet(0, self.hidButton, 0);
    if (self.hidAxis >= 0) ShimVpadSet(1, self.hidAxis, 0);
    self.alpha = 1.0;
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self shimRelease]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self shimRelease]; }
@end

@interface ShimVpadStick : UIView
@property (nonatomic, assign) CGPoint origin;   // where the finger went down (floating origin)
@property (nonatomic, assign) BOOL tracking;
@property (nonatomic, strong) UIView *knob;
@end
@implementation ShimVpadStick
- (UIView *)knob {
    if (!_knob) {
        CGFloat k = MIN(self.bounds.size.width, self.bounds.size.height) * 0.42;
        _knob = [[UIView alloc] initWithFrame:CGRectMake(0, 0, k, k)];
        _knob.backgroundColor = [UIColor colorWithWhite:1 alpha:0.34];
        _knob.layer.cornerRadius = k * 0.5;
        _knob.layer.borderWidth = 1.5;
        _knob.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.75].CGColor;
        _knob.userInteractionEnabled = NO;
        _knob.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
        [self addSubview:_knob];
    }
    return _knob;
}
- (void)shimApplyTouch:(UITouch *)t {
    ShimVpadAttach();
    CGPoint p = [t locationInView:self];
    CGFloat r = MIN(self.bounds.size.width, self.bounds.size.height) * 0.5;
    if (r < 1) return;
    CGFloat dx = (p.x - self.origin.x) / r, dy = (p.y - self.origin.y) / r;
    if (dx * dx + dy * dy < 0.06 * 0.06) { dx = 0; dy = 0; }
    if (dx < -1) dx = -1; else if (dx > 1) dx = 1;
    if (dy < -1) dy = -1; else if (dy > 1) dy = 1;
    ShimVpadSet(1, 0, (int)(dx * 32767.0));
    ShimVpadSet(1, 1, (int)(dy * 32767.0));
    // knob follows the thumb (clamped to the stick radius) so the touch is visible
    self.knob.center = CGPointMake(self.origin.x + dx * r, self.origin.y + dy * r);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    if (!t) return;
    self.origin = [t locationInView:self];
    self.tracking = YES;
    self.knob.center = self.origin;
    ShimVpadAttach();
    ShimVpadSet(1, 0, 0);
    ShimVpadSet(1, 1, 0);
    SHIMLog(@"SHIM vpad stick began at (%.0f,%.0f)", self.origin.x, self.origin.y);
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.tracking) return;
    for (UITouch *t in touches) [self shimApplyTouch:t];
}
- (void)shimRelease {
    ShimVpadSet(1, 0, 0);
    ShimVpadSet(1, 1, 0);
    self.tracking = NO;
    if (_knob) _knob.center = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { SHIMLog(@"SHIM vpad stick ended"); [self shimRelease]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { SHIMLog(@"SHIM vpad stick cancelled"); [self shimRelease]; }
@end

@interface ShimVpadOverlay : UIView
@end
@implementation ShimVpadOverlay
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

static UIView *gShimVpadOverlay;
static NSTimer *gShimVpadSyncTimer;

static void ShimVpadMakeButton(UIView *ov, NSString *title, int btn, int axis, CGRect frame, UIViewAutoresizing mask) {
    ShimVpadButton *b = [[ShimVpadButton alloc] initWithFrame:frame];
    b.hidButton = btn;
    b.hidAxis = axis;
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.22];
    b.layer.cornerRadius = MIN(frame.size.width, frame.size.height) * 0.5;
    b.layer.borderWidth = 1.5;
    b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.6].CGColor;
    b.userInteractionEnabled = YES;
    b.multipleTouchEnabled = YES;
    b.autoresizingMask = mask;
    UILabel *l = [UILabel new];
    l.text = title;
    l.textColor = [UIColor colorWithWhite:1 alpha:0.9];
    l.font = [UIFont boldSystemFontOfSize:MIN(frame.size.width, frame.size.height) * 0.4];
    l.textAlignment = NSTextAlignmentCenter;
    l.frame = b.bounds;
    l.userInteractionEnabled = NO;
    [b addSubview:l];
    [ov addSubview:b];
}

// Register the controller connect/disconnect watcher once. Kept separate from ShimVpadInstall so
// that it is armed even when a real controller is already connected at launch (in which case
// ShimVpadInstall returns early); otherwise a later disconnect would never bring the pad back.
// Real controller present? (GCController is the source of truth.) A file
// Documents/shim_realpad.txt lets tests simulate "a controller is attached" without hardware.
static BOOL ShimVpadHasRealController(void) {
    if (GCController.controllers.count > 0) return YES;
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/shim_realpad.txt"];
    return [[NSFileManager defaultManager] fileExistsAtPath:p];
}

static void ShimVpadWatch(void) {
    static int watched;
    if (watched) return;
    watched = 1;
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimVpadSync(); });
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidDisconnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShimVpadSync(); });
    }];
    gShimVpadSyncTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) { ShimVpadSync(); }];
    [NSRunLoop.mainRunLoop addTimer:gShimVpadSyncTimer forMode:NSRunLoopCommonModes];
}

// Per-app switch. Absent => default follows the input mode: an app with native touch
// input (SHIMTouchPointer) must not get an on-screen gamepad by default; apps driven
// only through translated mouse/keyboard keep the screen pad. Explicit "0"/"1" wins.
static BOOL ShimVpadEnabled(void) {
    static int cached = -1;
    if (cached >= 0) return cached != 0;
    id v = [NSBundle.mainBundle objectForInfoDictionaryKey:@"SHIMVirtualPad"];
    if ([v isKindOfClass:NSNumber.class]) return cached = [(NSNumber *)v boolValue];
    if ([v isKindOfClass:NSString.class] && [(NSString *)v length] > 0) {
        NSString *s = (NSString *)v;
        if ([s isEqualToString:@"0"] || [s caseInsensitiveCompare:@"no"] == NSOrderedSame) return cached = 0;
        if ([s isEqualToString:@"1"] || [s caseInsensitiveCompare:@"yes"] == NSOrderedSame) return cached = 1;
    }
    return cached = ShimTouchPointerMode() ? 0 : 1;
}

static void ShimVpadInstall(void) {
    if (gShimVpadOverlay || !gRootVC) return;
    if (!ShimVpadEnabled()) return;
    ShimVpadWatch();
    if (ShimVpadHasRealController()) return;   // a real controller is present: keep the screen clear
    CGRect b = gRootVC.view.bounds;
    if (b.size.width < 10 || b.size.height < 10) return;
    CGFloat W = b.size.width, H = b.size.height;
    ShimVpadOverlay *ov = [[ShimVpadOverlay alloc] initWithFrame:b];
    ov.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    ov.userInteractionEnabled = YES;
    ov.multipleTouchEnabled = YES;
    UIViewAutoresizing toLeftTop = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    UIViewAutoresizing toBottomLeft = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    UIViewAutoresizing toBottomRight = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    // left stick
    CGFloat sr = 130;
    ShimVpadStick *st = [[ShimVpadStick alloc] initWithFrame:CGRectMake(50, H - 50 - 2 * sr, 2 * sr, 2 * sr)];
    st.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    st.layer.cornerRadius = sr;
    st.layer.borderWidth = 2;
    st.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.45].CGColor;
    st.userInteractionEnabled = YES;
    st.multipleTouchEnabled = YES;
    st.autoresizingMask = toBottomLeft;
    [ov addSubview:st];
    // d-pad above the stick
    CGFloat dp = 62, gap = 70;
    CGFloat dx0 = 50 + sr - dp / 2, dy0 = H - 50 - 2 * sr - 30 - 3 * gap;
    ShimVpadMakeButton(ov, @"▲", 11, -1, CGRectMake(dx0, dy0, dp, dp), toBottomLeft);
    ShimVpadMakeButton(ov, @"▼", 12, -1, CGRectMake(dx0, dy0 + 2 * gap, dp, dp), toBottomLeft);
    ShimVpadMakeButton(ov, @"◀", 13, -1, CGRectMake(dx0 - gap, dy0 + gap, dp, dp), toBottomLeft);
    ShimVpadMakeButton(ov, @"▶", 14, -1, CGRectMake(dx0 + gap, dy0 + gap, dp, dp), toBottomLeft);
    // face buttons (Xbox layout: A down, B right, X left, Y up)
    CGFloat cx = W - 170, cy = H - 190, fr = 90, bs = 78;
    ShimVpadMakeButton(ov, @"A", 0, -1, CGRectMake(cx - bs / 2, cy + fr - bs / 2, bs, bs), toBottomRight);
    ShimVpadMakeButton(ov, @"B", 1, -1, CGRectMake(cx + fr - bs / 2, cy - bs / 2, bs, bs), toBottomRight);
    ShimVpadMakeButton(ov, @"X", 2, -1, CGRectMake(cx - fr - bs / 2, cy - bs / 2, bs, bs), toBottomRight);
    ShimVpadMakeButton(ov, @"Y", 3, -1, CGRectMake(cx - bs / 2, cy - fr - bs / 2, bs, bs), toBottomRight);
    // triggers and bumpers: left pair above the stick, right pair above the face buttons
    // (real controller: trigger on top, bumper underneath)
    UIViewAutoresizing topLeft = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    UIViewAutoresizing topRight = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
    ShimVpadMakeButton(ov, @"LT", -1, 2, CGRectMake(40, 26, 104, 56), topLeft);
    ShimVpadMakeButton(ov, @"LB", 4, -1, CGRectMake(40, 94, 104, 56), topLeft);
    ShimVpadMakeButton(ov, @"RT", -1, 5, CGRectMake(W - 144, 26, 104, 56), topRight);
    ShimVpadMakeButton(ov, @"RB", 5, -1, CGRectMake(W - 144, 94, 104, 56), topRight);
    // start / back (top-centre)
    ShimVpadMakeButton(ov, @"Back", 9, -1, CGRectMake(W / 2 - 150, 26, 130, 52), UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin);
    ShimVpadMakeButton(ov, @"Start", 8, -1, CGRectMake(W / 2 + 20, 26, 130, 52), UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin);
    gShimVpadOverlay = ov;
    [gRootVC.view addSubview:ov];
    [gRootVC.view bringSubviewToFront:ov];
    SHIMLog(@"SHIM virtual pad overlay installed (%.0fx%.0f)", W, H);
}

// A real controller connected? then hide the on-screen pad; none? show it again.
static void ShimVpadSync(void) {
    if (!gRootVC) return;
    BOOL hasController = ShimVpadHasRealController();
    if (hasController) {
        if (gShimVpadOverlay) {
            [gShimVpadOverlay removeFromSuperview];
            gShimVpadOverlay = nil;
            if (gShimVpadAttached) { gShimVpadAttached = 0; ShimVpadSet(2, 0, 0); }
            SHIMLog(@"SHIM virtual pad overlay hidden (controller connected)");
        }
    } else if (!gShimVpadOverlay) {
        ShimVpadInstall();
    }
}

static void ShimVpadBringFront(void) {
    if (gShimVpadOverlay && gRootVC) {
        if (gShimVpadOverlay.superview != gRootVC.view) [gRootVC.view addSubview:gShimVpadOverlay];
        else [gRootVC.view bringSubviewToFront:gShimVpadOverlay];
    } else {
        ShimVpadInstall();
        if (gShimVpadOverlay) [gRootVC.view bringSubviewToFront:gShimVpadOverlay];
    }
}

@interface ShimSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation ShimSceneDelegate

// External-display scenes: the Mac app is a single-window app; an attached
// display would get its own scene. With UIApplicationSupportsMultipleScenes
// false the system normally does not deliver one, but when it does (or on a
// future platform change) we must not grab it into the main window path: the
// game's window, notification fan-out and touch base all belong to the main
// scene. So an external-display scene only logs and keeps a plain window; the
// main scene continues unaffected.
static BOOL ShimIsExternalDisplayScene(UISceneSession *session) {
    NSString *role = session.role;
    return [role isEqualToString:@"UIWindowSceneSessionRoleExternalDisplay"] ||
           [role isEqualToString:@"UISceneSessionRoleExternalDisplay"];
}

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    if (ShimIsExternalDisplayScene(session)) {
        // Log-only external display scene: no game windows, no vpad, no
        // ProMotion request, no launch handoff. Keeps a plain window so the
        // system has somewhere to draw if it insists on connecting one.
        SHIMLog(@"SHIM scene external display connect role=%@ - logging only, main scene unaffected", session.role);
        self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
        self.window.rootViewController = [UIViewController new];
        self.window.backgroundColor = UIColor.blackColor;
        [self.window makeKeyAndVisible];
        return;
    }
    gShimMainWindowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    gWindow = self.window;
    gRootVC = [ShimViewController new];
    gRootVC.view.backgroundColor = UIColor.blackColor;
    self.window.rootViewController = gRootVC;
    [self.window makeKeyAndVisible];
    for (NSWindow *w in gWindows) ShimAttach(w);
    ShimVpadInstall();
    ShimRequestHighRefreshRate((UIWindowScene *)scene);
    // Log the scene geometry right after connect. Screen bounds here come from
    // the window/scene itself (ShimScreenBounds prefers gWindow.bounds), so
    // this is accurate even before the game's windows attach their host views.
    {
        UIWindowScene *ws = (UIWindowScene *)scene;
        NSInteger o = (NSInteger)ws.interfaceOrientation;
        gShimLastOrientation = o;
        SHIMLog(@"SHIM scene connect orientation=%@ window=%.0fx%.0f screenScale=%.2f",
                ShimOrientationName(o), ws.coordinateSpace.bounds.size.width,
                ws.coordinateSpace.bounds.size.height, ws.screen.scale);
    }

    static BOOL launched;
    if (launched) return;
    launched = YES;
    // Run the Mac app's launch code after the scene is up: iOS kills apps whose first scene
    // takes ~20 s to connect, and Mac games do heavy setup in applicationDidFinishLaunching.
    dispatch_async(dispatch_get_main_queue(), ^{ [self finishMacLaunch]; });
}

// Foreground/background -> the Mac app-activation notifications games pause/resume on.
static void ShimPostApp(NSString *name, SEL delegateSel) {
    NSApplication *app = NSApp;
    NSNotification *n = [NSNotification notificationWithName:name object:app];
    if ([app.delegate respondsToSelector:delegateSel]) [app.delegate performSelector:delegateSel withObject:n];
    @synchronized (gAddObserverLock) { [NSNotificationCenter.defaultCenter postNotification:n]; }
}
- (void)sceneWillResignActive:(UIScene *)scene {
    SHIMLog(@"SHIM scene sceneWillResignActive (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
    ShimPostApp(@"NSApplicationWillResignActiveNotification", @selector(applicationWillResignActive:));
    ShimPostApp(@"NSApplicationDidResignActiveNotification", @selector(applicationDidResignActive:));
    ShimWorkspaceActivation(NO);
}
- (void)sceneDidEnterBackground:(UIScene *)scene {
    SHIMLog(@"SHIM scene sceneDidEnterBackground (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
    ShimPostApp(@"NSApplicationWillHideNotification", @selector(applicationWillHide:));
    ShimPostApp(@"NSApplicationDidHideNotification", @selector(applicationDidHide:));
}
- (void)sceneWillEnterForeground:(UIScene *)scene {
    SHIMLog(@"SHIM scene sceneWillEnterForeground (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
    ShimPostApp(@"NSApplicationWillUnhideNotification", @selector(applicationWillUnhide:));
    ShimPostApp(@"NSApplicationDidUnhideNotification", @selector(applicationDidUnhide:));
}
- (void)sceneDidDisconnect:(UIScene *)scene {
    SHIMLog(@"SHIM scene sceneDidDisconnect (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    SHIMLog(@"SHIM scene sceneDidBecomeActive (app state %ld)", (long)UIApplication.sharedApplication.applicationState);
    if ([scene isKindOfClass:UIWindowScene.class] && !ShimIsExternalDisplayScene(scene.session))
        ShimSceneLogGeometry(@"becameActive");
    ShimPostApp(@"NSApplicationWillBecomeActiveNotification", @selector(applicationWillBecomeActive:));
    ShimPostApp(@"NSApplicationDidBecomeActiveNotification", @selector(applicationDidBecomeActive:));
    ShimWorkspaceActivation(YES);
}

- (void)finishMacLaunch {
    NSApplication *app = NSApp;
    NSNotification *will = [NSNotification notificationWithName:NSApplicationWillFinishLaunchingNotification object:app];
    NSNotification *did = [NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:app];
    if ([app.delegate respondsToSelector:@selector(applicationWillFinishLaunching:)])
        [app.delegate performSelector:@selector(applicationWillFinishLaunching:) withObject:will];
    @synchronized (gAddObserverLock) { [NSNotificationCenter.defaultCenter postNotification:will]; }
    if ([app.delegate respondsToSelector:@selector(applicationDidFinishLaunching:)])
        [app.delegate performSelector:@selector(applicationDidFinishLaunching:) withObject:did];
    @synchronized (gAddObserverLock) { [NSNotificationCenter.defaultCenter postNotification:did]; }
    // macOS activates the app after launch; the scene became active before the game's launch code
    // registered for it (No Man's Sky ignores input until it hears this).
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        ShimPostApp(@"NSApplicationWillBecomeActiveNotification", @selector(applicationWillBecomeActive:));
        ShimPostApp(@"NSApplicationDidBecomeActiveNotification", @selector(applicationDidBecomeActive:));
        ShimWorkspaceActivation(YES);
        for (NSWindow *w in gWindows) {  // likewise window focus (No Man's Sky: NSWindowDidBecomeKeyNotification)
            ShimNotify(w, @"DidBecomeMain");
            ShimNotify(w, @"DidBecomeKey");
        }
    }
    // iOS announces already-paired controllers early in launch, before games that register in
    // applicationDidFinishLaunching (Cyberpunk) are listening. Replay them a few seconds later,
    // once the game's loop (and its input system) is running, as a Mac would deliver them.
    NSNumber *replay = NSBundle.mainBundle.infoDictionary[@"SHIMControllerReplay"];
    if (!replay || replay.boolValue) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        for (GCController *c in GCController.controllers) {
            SHIMLog(@"SHIM replaying controller connect for %@", c.vendorName);
            @synchronized (gAddObserverLock) { [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:c]; }
        }
        for (GCMouse *m in GCMouse.mice)
            @synchronized (gAddObserverLock) { [NSNotificationCenter.defaultCenter postNotificationName:GCMouseDidConnectNotification object:m]; }
    });
    // Games with their own loop: hand the thread back (no-op otherwise). Not from here: this runs
    // inside a main-queue block, and parking the stack mid-block would wedge the main queue for
    // good (GameController and other main-queue deliveries would never arrive). A run-loop timer
    // callout doesn't hold the queue.
    CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent(), 0, 0, 0,
                                                          ^(CFRunLoopTimerRef timer) { ShimYieldToGame(); });
    CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
    CFRelease(t);
}
@end

// MARK: System integration bridges — clipboard, alerts, file pickers
// UIPasteboard / UIAlertController / UIDocumentPickerViewController back the
// NSPasteboard / NSAlert / NSOpenPanel / NSSavePanel classes below. The waits
// reuse the shim's UIKit context: the game thread IS the main thread (UIKit
// runs on its own stack via ShimStartUIKitOnFiber, or directly from
// -[NSApplication run]), and -[NSApplication nextEventMatchingMask:...]
// already pumps the main run loop with CFRunLoopRunInMode — a modal wait uses
// the same pump, so presenting a sheet never deadlocks the game loop, and
// while a sheet is up the wait keeps polling the debug input channel so
// on-device automation can present and end these surfaces deterministically.
// Every path has a fallback: with no view controller to present on, or after
// a wait timeout, the bridge logs (including the caller's frames, as the old
// logged NSAlert stub did) and returns the classic stub default instead of
// hanging the app.

static UIViewController *ShimTopViewController(void) {
    UIViewController *vc = gRootVC;
    if (!vc) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            UIWindow *w = ws.keyWindow ?: ws.windows.firstObject;
            if (w.rootViewController) { vc = w.rootViewController; break; }
        }
    }
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void ShimLogCallerFrames(NSString *what) {
    void *frames[64];
    int n = backtrace(frames, 64);
    NSString *exeName = NSProcessInfo.processInfo.processName;
    for (int i = 0; i < n; i++) {
        Dl_info info;
        if (dladdr(frames[i], &info) && info.dli_fname && exeName.UTF8String &&
            strstr(info.dli_fname, exeName.UTF8String))
            SHIMLog(@"SHIM %@ frame %d: +0x%lx", what, i, (unsigned long)((char *)frames[i] - (char *)info.dli_fbase));
    }
}

// MARK: NSPasteboard → UIPasteboard
// Text and file URLs are bridged as strings: UIPasteboard.strings carries the
// text, URLs their absolute strings. changeCount is the shim's own counter,
// incremented on every mutation.

static long long gShimPasteboardChangeCount = 1;

@interface NSPasteboard : NSObject
@end

@interface NSPasteboard ()
@property (nonatomic, copy) NSString *shimName;
@end

@implementation NSPasteboard
SHIM_RESOLVE

+ (instancetype)generalPasteboard {
    static NSPasteboard *pb;
    if (!pb) pb = [[NSPasteboard alloc] init];
    return pb;
}

+ (instancetype)pasteboardWithName:(NSString *)name {
    static NSMutableDictionary<NSString *, NSPasteboard *> *named;
    if (!named) named = [NSMutableDictionary new];
    NSString *key = name.length ? name : @"";
    NSPasteboard *pb = named[key];
    if (!pb) {
        pb = [[NSPasteboard alloc] init];
        pb.shimName = key;
        named[key] = pb;
    }
    return pb;
}

- (UIPasteboard *)shimUIPasteboard {
    if (self.shimName.length) return [UIPasteboard pasteboardWithName:self.shimName create:YES];
    return UIPasteboard.generalPasteboard;
}

- (long long)changeCount { return gShimPasteboardChangeCount; }

- (void)clearContents {
    [[self shimUIPasteboard] setStrings:@[]];
    gShimPasteboardChangeCount++;
    SHIMLog(@"SHIM NSPasteboard clearContents (%@)", self.shimName.length ? self.shimName : @"general");
}

- (BOOL)declareTypes:(NSArray<NSString *> *)types owner:(id)owner {
    // macOS replaces the pasteboard contents; this bridge keeps strings only,
    // so declareTypes records the intent and clears the payload.
    [[self shimUIPasteboard] setStrings:@[]];
    gShimPasteboardChangeCount++;
    SHIMLog(@"SHIM NSPasteboard declareTypes: %@ (owner=%@; strings-only bridge)", types, owner);
    return YES;
}

- (BOOL)addTypes:(NSArray<NSString *> *)types owner:(id)owner {
    gShimPasteboardChangeCount++;
    SHIMLog(@"SHIM NSPasteboard addTypes: %@ (owner=%@; strings-only bridge)", types, owner);
    return YES;
}

- (BOOL)setString:(NSString *)str forType:(NSString *)type {
    [[self shimUIPasteboard] setStrings:@[str ?: @""]];
    gShimPasteboardChangeCount++;
    SHIMLog(@"SHIM NSPasteboard setString forType %@: %lu chars", type, (unsigned long)str.length);
    return YES;
}

- (NSString *)stringForType:(NSString *)type {
    NSString *s = [[self shimUIPasteboard] string];
    SHIMLog(@"SHIM NSPasteboard stringForType %@: %lu chars", type, (unsigned long)s.length);
    return s;
}

- (NSArray<NSString *> *)types {
    UIPasteboard *pb = [self shimUIPasteboard];
    NSMutableArray<NSString *> *out = [NSMutableArray new];
    if (pb.string.length) {
        [out addObject:@"public.utf8-plain-text"];  // NSPasteboardTypeString
        [out addObject:@"NSStringPboardType"];
    }
    if (pb.URLs.count) {
        [out addObject:@"public.file-url"];  // NSPasteboardTypeFileURL
        [out addObject:@"NSURLPboardType"];
    }
    return out;
}

- (BOOL)writeObjects:(NSArray *)objects {
    NSMutableArray<NSString *> *strings = [NSMutableArray new];
    for (id o in objects) {
        if ([o isKindOfClass:NSString.class]) [strings addObject:o];
        else if ([o isKindOfClass:NSURL.class]) [strings addObject:[(NSURL *)o absoluteString]];
        else if ([o isKindOfClass:NSNumber.class]) [strings addObject:[o stringValue]];
    }
    if (!strings.count) {
        SHIMLog(@"SHIM NSPasteboard writeObjects: nothing string-bridgeable (%lu objects)", (unsigned long)objects.count);
        return NO;
    }
    [[self shimUIPasteboard] setStrings:strings];
    gShimPasteboardChangeCount++;
    SHIMLog(@"SHIM NSPasteboard writeObjects: wrote %lu string(s)", (unsigned long)strings.count);
    return YES;
}

- (NSArray *)readObjectsForClasses:(NSArray *)classes options:(NSDictionary *)options {
    UIPasteboard *pb = [self shimUIPasteboard];
    NSMutableArray *out = [NSMutableArray new];
    for (Class c in classes) {
        if (c == NSURL.class) {
            for (NSString *u in pb.URLs) [out addObject:[NSURL URLWithString:u]];
        } else {
            NSString *s = pb.string;
            if (s.length) [out addObject:s];
        }
    }
    SHIMLog(@"SHIM NSPasteboard readObjectsForClasses: %lu class(es) -> %lu object(s)",
            (unsigned long)classes.count, (unsigned long)out.count);
    return out;
}
@end

// MARK: NSAlert → UIAlertController
// Buttons: the first added button gets the default style, the second the
// cancel style, the rest default. runModal returns NSAlertFirstButtonReturn
// (1000), NSAlertSecondButtonReturn (1001), NSAlertThirdButtonReturn (1002)...
// in the order the buttons were added.

@interface ShimAlertWait : NSObject
@property (nonatomic, assign) BOOL done;
@property (nonatomic, assign) NSInteger result;   // NSAlertFirstButtonReturn + button index
@property (nonatomic, strong) dispatch_semaphore_t sem;
@end
@implementation ShimAlertWait
@end

static ShimAlertWait *gShimAlertWait;        // current runModal wait (debug channel ends it)
static UIAlertController *gShimAlertVC;      // alert currently on screen

static UIAlertController *ShimMakeAlert(NSString *title, NSString *message, NSArray<NSString *> *titles,
                                        void (^onButton)(NSInteger ret)) {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    if (!titles.count) titles = @[@"OK"];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIAlertActionStyle style = i == 0 ? UIAlertActionStyleDefault
                                   : (i == 1 ? UIAlertActionStyleCancel : UIAlertActionStyleDefault);
        NSInteger ret = 1000 + (NSInteger)i;   // NSAlertFirstButtonReturn + index
        [ac addAction:[UIAlertAction actionWithTitle:titles[i] style:style
                                            handler:^(UIAlertAction *) { if (onButton) onButton(ret); }]];
    }
    return ac;
}

@interface NSAlert : NSObject
@property (nonatomic, copy) NSString *messageText;
@property (nonatomic, copy) NSString *informativeText;
@property (nonatomic, assign) NSInteger alertStyle;   // NSAlertStyleWarning/Informational/Critical
@property (nonatomic, strong) id icon;                 // NSImage; kept, not rendered
@end

@interface NSAlert ()
@property (nonatomic, strong) NSMutableArray<NSString *> *buttonTitles;
@end

@implementation NSAlert
SHIM_RESOLVE

- (id)addButtonWithTitle:(NSString *)title {
    if (!self.buttonTitles) self.buttonTitles = [NSMutableArray new];
    [self.buttonTitles addObject:title ?: @"OK"];
    SHIMLog(@"SHIM NSAlert button: %@", title);
    return nil;  // engines that keep the returned button keep working through shim stubs
}

- (NSInteger)runModal {
    SHIMLog(@"SHIM NSAlert runModal: %@ | %@", self.messageText, self.informativeText);
    UIViewController *presenter = ShimTopViewController();
    if (!presenter) {
        SHIMLog(@"SHIM NSAlert: no presenter — falling back to the logged-stub behaviour");
        ShimLogCallerFrames(@"NSAlert");
        return 1000;  // NSAlertFirstButtonReturn
    }
    ShimAlertWait *wait = [ShimAlertWait new];
    wait.result = 1000;
    wait.sem = dispatch_semaphore_create(0);
    UIAlertController *ac = ShimMakeAlert(self.messageText, self.informativeText, self.buttonTitles, ^(NSInteger ret) {
        wait.result = ret;
        wait.done = YES;
        dispatch_semaphore_signal(wait.sem);
    });
    gShimAlertWait = wait;
    gShimAlertVC = ac;
    dispatch_async(dispatch_get_main_queue(), ^{ [presenter presentViewController:ac animated:YES completion:nil]; });
    if ([NSThread isMainThread]) {
        // Same pump as -[NSApplication nextEventMatchingMask:...]: the main
        // run loop delivers the sheet's actions; keep polling the debug
        // channel so alertok/pbdismiss can end the sheet on-device.
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 120;
        while (!wait.done && CFAbsoluteTimeGetCurrent() < deadline) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, true);
            ShimPollInputFile();
        }
    } else {
        dispatch_semaphore_wait(wait.sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)));
    }
    gShimAlertWait = nil;
    gShimAlertVC = nil;
    if (!wait.done) {
        SHIMLog(@"SHIM NSAlert: wait timed out — returning NSAlertFirstButtonReturn");
        [ac dismissViewControllerAnimated:YES completion:nil];
        return 1000;
    }
    SHIMLog(@"SHIM NSAlert: caller received button return %ld", (long)wait.result);
    return wait.result;
}

- (void)beginSheetModalForWindow:(NSWindow *)window completionHandler:(void (^)(NSInteger))handler {
    SHIMLog(@"SHIM NSAlert beginSheetModal: %@ | %@", self.messageText, self.informativeText);
    UIViewController *presenter = ShimTopViewController();
    if (!presenter) {
        SHIMLog(@"SHIM NSAlert sheet: no presenter — completing with NSAlertFirstButtonReturn");
        if (handler) handler(1000);
        return;
    }
    UIAlertController *ac = ShimMakeAlert(self.messageText, self.informativeText, self.buttonTitles, ^(NSInteger ret) {
        if (handler) handler(ret);
    });
    dispatch_async(dispatch_get_main_queue(), ^{ [presenter presentViewController:ac animated:YES completion:nil]; });
}
@end

// MARK: NSOpenPanel / NSSavePanel → UIDocumentPickerViewController
// runModal presents an import-mode picker and returns NSModalResponseOK (1)
// with the picked URLs, or NSModalResponseCancel (0). Extension names are
// mapped best-effort to UTIs; already-UTI strings pass through. The save
// panel's nameFieldStringValue/canCreateDirectories are recorded and logged —
// the iOS picker cannot pre-name a file or create directories, so those stay
// best-effort.

static NSString *ShimUTIForName(NSString *name) {
    static NSDictionary<NSString *, NSString *> *map;
    if (!map) map = @{
        @"txt": @"public.plain-text", @"text": @"public.plain-text", @"md": @"public.plain-text",
        @"rtf": @"public.rtf", @"csv": @"public.comma-separated-values",
        @"json": @"public.json", @"xml": @"public.xml", @"plist": @"com.apple.property-list",
        @"png": @"public.png", @"jpg": @"public.jpeg", @"jpeg": @"public.jpeg",
        @"gif": @"com.compuserve.gif", @"heic": @"public.heic", @"tiff": @"public.tiff",
        @"bmp": @"public.bmp", @"pdf": @"com.adobe.pdf",
        @"mp4": @"public.mpeg-4", @"mov": @"public.movie", @"avi": @"public.avi",
        @"mp3": @"public.mp3", @"wav": @"public.audio", @"aiff": @"public.aiff-audio",
        @"zip": @"public.zip-archive",
    };
    NSString *n = name.lowercaseString;
    if ([n hasPrefix:@"."]) n = [n substringFromIndex:1];
    return map[n] ?: @"public.item";
}

@interface ShimPickerWait : NSObject
@property (nonatomic, assign) BOOL done;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, strong) NSArray<NSURL *> *urls;
@property (nonatomic, strong) dispatch_semaphore_t sem;
@end
@implementation ShimPickerWait
@end

@interface ShimPickerDelegate : NSObject <UIDocumentPickerDelegate>
@property (nonatomic, strong) ShimPickerWait *wait;
@end
@implementation ShimPickerDelegate
- (void)documentPicker:(UIDocumentPickerViewController *)c didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    SHIMLog(@"SHIM picker: picked %lu URL(s)", (unsigned long)urls.count);
    self.wait.urls = urls ?: @[];
    self.wait.cancelled = NO;
    self.wait.done = YES;
    dispatch_semaphore_signal(self.wait.sem);
    [c dismissViewControllerAnimated:YES completion:nil];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)c {
    SHIMLog(@"SHIM picker: cancelled");
    self.wait.cancelled = YES;
    self.wait.done = YES;
    dispatch_semaphore_signal(self.wait.sem);
    [c dismissViewControllerAnimated:YES completion:nil];
}
@end

static ShimPickerWait *gShimPickerWait;
static UIDocumentPickerViewController *gShimPickerVC;
static ShimPickerDelegate *gShimPickerDelegate;

static NSInteger ShimRunDocumentPicker(NSString *title, NSString *message, NSArray<NSString *> *fileTypes,
                                       NSArray *contentTypes, BOOL multiple, NSArray<NSURL *> **outURLs) {
    *outURLs = nil;
    UIViewController *presenter = ShimTopViewController();
    if (!presenter) {
        SHIMLog(@"SHIM panel: no presenter — falling back to NSModalResponseCancel");
        return 0;
    }
    NSMutableArray<NSString *> *types = [NSMutableArray new];
    for (NSString *t in fileTypes) {
        if (![t isKindOfClass:NSString.class] || !t.length) continue;
        [types addObject:[t containsString:@"/"] ? t : ShimUTIForName(t)];
    }
    for (id t in contentTypes) {  // UTType objects: best effort via identifier
        if ([t respondsToSelector:@selector(identifier)]) {
            NSString *uti = [t performSelector:@selector(identifier)];
            if ([uti isKindOfClass:NSString.class] && uti.length) [types addObject:uti];
        }
    }
    if (!types.count) [types addObject:@"public.item"];
    SHIMLog(@"SHIM panel: presenting picker title=%@ types=%@ multiple=%d", title, types, multiple);
    ShimPickerWait *wait = [ShimPickerWait new];
    wait.sem = dispatch_semaphore_create(0);
    SEL initSel = @selector(initWithDocumentTypes:inMode:);  // string UTIs: no UTType framework link needed
    UIDocumentPickerViewController *dp = nil;
    if ([UIDocumentPickerViewController instancesRespondToSelector:initSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        dp = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:types inMode:UIDocumentPickerModeImport];
#pragma clang diagnostic pop
    }
    if (!dp) {
        SHIMLog(@"SHIM panel: picker unavailable on this OS — returning NSModalResponseCancel");
        return 0;
    }
    dp.allowsMultipleSelection = multiple;
    ShimPickerDelegate *del = [ShimPickerDelegate new];
    del.wait = wait;
    dp.delegate = del;
    gShimPickerWait = wait;
    gShimPickerVC = dp;
    gShimPickerDelegate = del;
    dispatch_async(dispatch_get_main_queue(), ^{ [presenter presentViewController:dp animated:YES completion:nil]; });
    if ([NSThread isMainThread]) {
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 120;
        while (!wait.done && CFAbsoluteTimeGetCurrent() < deadline) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, true);
            ShimPollInputFile();
        }
    } else {
        dispatch_semaphore_wait(wait.sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)));
    }
    gShimPickerWait = nil;
    gShimPickerVC = nil;
    gShimPickerDelegate = nil;
    if (!wait.done) {
        SHIMLog(@"SHIM panel: wait timed out — returning NSModalResponseCancel");
        [dp dismissViewControllerAnimated:YES completion:nil];
        return 0;
    }
    *outURLs = wait.urls ?: @[];
    NSInteger r = (wait.urls.count && !wait.cancelled) ? 1 : 0;  // NSModalResponseOK / NSModalResponseCancel
    SHIMLog(@"SHIM panel: response %ld urls=%@", (long)r, *outURLs);
    return r;
}

@interface NSOpenPanel : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *messageText;
@property (nonatomic, copy) NSString *prompt;
@property (nonatomic, assign) BOOL allowsMultipleSelection;
@property (nonatomic, assign) BOOL canChooseFiles;
@property (nonatomic, assign) BOOL canChooseDirectories;
@property (nonatomic, assign) BOOL canCreateDirectories;
@property (nonatomic, copy) NSArray<NSString *> *allowedFileTypes;
@property (nonatomic, copy) NSArray *allowedContentTypes;
@property (nonatomic, copy) NSArray<NSURL *> *URLs;
@property (nonatomic, strong) NSURL *URL;
@property (nonatomic, strong) NSURL *directoryURL;
@end

@implementation NSOpenPanel
SHIM_RESOLVE
- (NSInteger)runModal {
    SHIMLog(@"SHIM NSOpenPanel runModal: title=%@ types=%@ multiple=%d dirs=%d",
           self.title, self.allowedFileTypes, self.allowsMultipleSelection, self.canChooseDirectories);
    NSArray<NSURL *> *urls = nil;
    NSInteger r = ShimRunDocumentPicker(self.title, self.messageText ?: self.prompt, self.allowedFileTypes,
                                        self.allowedContentTypes, self.allowsMultipleSelection, &urls);
    self.URLs = urls;
    self.URL = urls.firstObject;
    if (r == 1 && self.canChooseDirectories) self.directoryURL = urls.firstObject;
    return r;
}
@end

@interface NSSavePanel : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *messageText;
@property (nonatomic, copy) NSString *prompt;
@property (nonatomic, copy) NSString *nameFieldStringValue;
@property (nonatomic, assign) BOOL canCreateDirectories;
@property (nonatomic, copy) NSArray<NSString *> *allowedFileTypes;
@property (nonatomic, copy) NSArray *allowedContentTypes;
@property (nonatomic, copy) NSArray<NSURL *> *URLs;
@property (nonatomic, strong) NSURL *URL;
@property (nonatomic, strong) NSURL *directoryURL;
@end

@implementation NSSavePanel
SHIM_RESOLVE
- (NSInteger)runModal {
    SHIMLog(@"SHIM NSSavePanel runModal: title=%@ name=%@ types=%@ (name/canCreateDirectories are best-effort: the iOS picker cannot pre-name)",
           self.title, self.nameFieldStringValue, self.allowedFileTypes);
    NSArray<NSURL *> *urls = nil;
    NSInteger r = ShimRunDocumentPicker(self.title, self.messageText ?: self.prompt, self.allowedFileTypes,
                                        self.allowedContentTypes, NO, &urls);
    self.URLs = urls;
    self.URL = urls.firstObject;
    if (r == 1) self.directoryURL = urls.firstObject;
    return r;
}
@end

// MARK: System-integration debug channel (shim_input commands)
// Debug-only commands for deterministic on-device verification of the bridges
// above; product behaviour is unaffected (without these commands the classes
// behave exactly as defined above). This device cannot inject taps into system
// sheets, so alertok/pbdismiss/pickcancel/pickok end the surfaces
// programmatically.

static void ShimPickerEndDebug(NSString *how) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIDocumentPickerViewController *dp = gShimPickerVC;
        ShimPickerDelegate *del = gShimPickerDelegate;
        if (!dp || !del) { SHIMLog(@"SHIM %@: no picker on screen", how); return; }
        if ([how isEqualToString:@"pickok"]) {
            // Stage a selection: prefer an existing file under Documents
            // (hello.txt first), else create a small one, so runModal returns
            // NSModalResponseOK with a real URL through the real delegate path.
            NSFileManager *fm = NSFileManager.defaultManager;
            NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
            NSURL *pick = nil;
            NSString *pref = [docs stringByAppendingPathComponent:@"hello.txt"];
            if ([fm fileExistsAtPath:pref]) pick = [NSURL fileURLWithPath:pref];
            else {
                for (NSString *n in [fm contentsOfDirectoryAtPath:docs error:nil]) {
                    NSString *p = [docs stringByAppendingPathComponent:n];
                    BOOL isDir = NO;
                    if ([fm fileExistsAtPath:p isDirectory:&isDir] && !isDir) { pick = [NSURL fileURLWithPath:p]; break; }
                }
            }
            if (!pick) {
                NSString *p = [docs stringByAppendingPathComponent:@"shim_pick_ok.txt"];
                if ([@"" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil])
                    pick = [NSURL fileURLWithPath:p];
            }
            if (!pick) { SHIMLog(@"SHIM pickok: no file to stage — leaving picker up"); return; }
            SHIMLog(@"SHIM pickok: staging selection %@", pick);
            [del documentPicker:dp didPickDocumentsAtURLs:@[pick]];
        } else {
            SHIMLog(@"SHIM %@: cancelling picker", how);
            [del documentPickerWasCancelled:dp];
        }
    });
}

static void ShimSystemIntegrationOp(NSString *cmd, NSString *body) {
    if ([cmd isEqualToString:@"pbwrite"]) {
        NSString *s = body ?: @"";
        [UIPasteboard.generalPasteboard setStrings:s.length ? @[s] : @[]];
        gShimPasteboardChangeCount++;
        SHIMLog(@"SHIM pbwrite: wrote %lu chars (changeCount=%lld)", (unsigned long)s.length, gShimPasteboardChangeCount);
        return;
    }
    if ([cmd isEqualToString:@"pbread"]) {
        NSString *s = UIPasteboard.generalPasteboard.string;
        SHIMLog(@"SHIM pbread: len=%lu content=%@", (unsigned long)s.length, s ?: @"");
        return;
    }
    if ([cmd isEqualToString:@"alert"]) {
        NSString *title = @"SHIM alert", *msg = body ?: @"";
        NSRange bar = [msg rangeOfString:@"|"];
        if (bar.location != NSNotFound) {
            title = [msg substringToIndex:bar.location];
            msg = [msg substringFromIndex:bar.location + 1];
        }
        NSAlert *a = [NSAlert new];
        a.messageText = title;
        a.informativeText = msg;
        [a addButtonWithTitle:@"OK"];
        [a addButtonWithTitle:@"Cancel"];
        NSInteger r = [a runModal];
        SHIMLog(@"SHIM alert debug: runModal returned %ld", (long)r);
        return;
    }
    if ([cmd isEqualToString:@"alertok"] || [cmd isEqualToString:@"pbdismiss"]) {
        BOOL firstButton = [cmd isEqualToString:@"alertok"];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gShimAlertVC) {
                [gShimAlertVC dismissViewControllerAnimated:YES completion:nil];
                SHIMLog(@"SHIM %@: alert dismissed", cmd);
            }
            if (gShimAlertWait && !gShimAlertWait.done) {
                if (firstButton) gShimAlertWait.result = 1000;  // NSAlertFirstButtonReturn
                gShimAlertWait.done = YES;
                dispatch_semaphore_signal(gShimAlertWait.sem);
                SHIMLog(@"SHIM %@: alert wait ended, result=%ld", cmd, (long)gShimAlertWait.result);
            }
            if (!gShimAlertVC && gShimPickerVC) ShimPickerEndDebug(@"pbdismiss");
        });
        return;
    }
    if ([cmd isEqualToString:@"pick"]) {
        NSOpenPanel *p = [NSOpenPanel new];
        p.title = @"SHIM pick";
        p.canChooseFiles = YES;
        NSInteger r = [p runModal];
        SHIMLog(@"SHIM pick debug: runModal returned %ld urls=%@", (long)r, p.URLs);
        return;
    }
    if ([cmd isEqualToString:@"pickok"] || [cmd isEqualToString:@"pickcancel"]) {
        ShimPickerEndDebug(cmd);
        return;
    }
    SHIMLog(@"SHIM sysint debug: unknown command %@", cmd);
}

// MARK: NSBitmapImageRep
// SDL's Cocoa_CreateCursor builds a bitmap rep, then memcpy's the surface into
// [rep bitmapData]. Generated stub returned nil, so SDL wrote to NULL (test35 crash).
@interface NSBitmapImageRep : NSObject
@property (nonatomic, assign) unsigned char *bitmapData;
@property (nonatomic, assign) NSInteger pixelsWide, pixelsHigh, bytesPerRow, bitsPerPixel, samplesPerPixel;
@property (nonatomic, assign) BOOL hasAlpha, isPlanar;
@end

@implementation NSBitmapImageRep
SHIM_RESOLVE
- (instancetype)initWithBitmapDataPlanes:(unsigned char **)planes pixelsWide:(NSInteger)w pixelsHigh:(NSInteger)h
    bitsPerSample:(NSInteger)bps samplesPerPixel:(NSInteger)spp hasAlpha:(BOOL)alpha isPlanar:(BOOL)planar
    colorSpaceName:(NSString *)csn bytesPerRow:(NSInteger)bpr bitsPerPixel:(NSInteger)bpp {
    if ((self = [super init])) {
        _pixelsWide = w; _pixelsHigh = h; _samplesPerPixel = spp; _hasAlpha = alpha; _isPlanar = planar;
        _bitsPerPixel = bpp ?: (bps * spp);
        _bytesPerRow = bpr ?: (_bitsPerPixel * w + 7) / 8;
        size_t size = (size_t)_bytesPerRow * (size_t)(h > 0 ? h : 1);
        _bitmapData = (unsigned char *)calloc(1, size ?: 1);
        if (!_bitmapData) return nil;
        if (planes) planes[0] = _bitmapData;
        SHIMLog(@"SHIM NSBitmapImageRep %ldx%ld bpr=%ld bpp=%ld", (long)w, (long)h, (long)_bytesPerRow, (long)_bitsPerPixel);
    }
    return self;
}
- (unsigned char *)bitmapData { return _bitmapData; }
- (void)dealloc { free(_bitmapData); }
@end

// MARK: NSCursor (the Win32 cursor path hides/shows and asks for system cursors)
@interface NSCursor : NSObject
@end

@implementation NSCursor
SHIM_RESOLVE
+ (NSCursor *)arrowCursor { static NSCursor *c; if (!c) c = [self new]; return c; }
+ (NSCursor *)currentCursor { return [self arrowCursor]; }
+ (NSCursor *)openHandCursor { return [self arrowCursor]; }
+ (NSCursor *)closedHandCursor { return [self arrowCursor]; }
+ (NSCursor *)pointingHandCursor { return [self arrowCursor]; }
+ (NSCursor *)IBeamCursor { return [self arrowCursor]; }
+ (NSCursor *)crosshairCursor { return [self arrowCursor]; }
+ (NSCursor *)resizeLeftRightCursor { return [self arrowCursor]; }
+ (NSCursor *)resizeUpDownCursor { return [self arrowCursor]; }
+ (NSCursor *)contextualMenuCursor { return [self arrowCursor]; }
+ (NSCursor *)disappearingItemCursor { return [self arrowCursor]; }
+ (void)hide {}
+ (void)unhide {}
- (void)set {}
- (void)push {}
- (void)pop {}
@end

// MARK: AGXG17GDevice / MTLDevice macOS-only properties
// DoGraphicsDeviceSelection asks for these; iOS MTLDevice/AGX device doesn't implement them.
@implementation NSObject (ShimMTLDeviceMacOnly)
- (BOOL)isHeadless { return NO; }
- (BOOL)isLowPower { return NO; }
- (BOOL)isRemovable { return NO; }
- (BOOL)hasUnifiedMemory { return YES; }
- (uint64_t)recommendedMaxWorkingSetSize { return 4ULL * 1024 * 1024 * 1024; }
@end

// ---------------------------------------------------------------------------
// Debug helper: dump another app's bundle files into this app's Documents.
// Create <home>/Documents/shim_dumpnative.txt containing one "src|dst" per line
// (src = absolute source path, dst = path relative to Documents). Each src tree is
// copied recursively into Documents/<dst>; on completion Documents/shim_dumpnative.done
// is written and Documents/shim_dumpnative.txt is removed. Generic, no game knowledge.
// ---------------------------------------------------------------------------
static void ShimDumpTree(NSString *src, NSString *dst) {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:src isDirectory:&isDir]) {
        NSLog(@"SHIM dump: missing %@", src);
        return;
    }
    if (!isDir) {
        NSData *d = [NSData dataWithContentsOfFile:src];
        if (!d) { NSLog(@"SHIM dump: cannot read %@", src); return; }
        [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        [d writeToFile:dst atomically:NO];
        return;
    }
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:src];
    NSString *rel;
    int ok = 0, bad = 0;
    while ((rel = [en nextObject])) {
        NSString *s = [src stringByAppendingPathComponent:rel];
        NSString *d = [dst stringByAppendingPathComponent:rel];
        BOOL dir = NO;
        [fm fileExistsAtPath:s isDirectory:&dir];
        if (dir) { [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil]; continue; }
        NSData *data = [NSData dataWithContentsOfFile:s];
        if (!data) { bad++; continue; }
        [fm createDirectoryAtPath:[d stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        if ([data writeToFile:d atomically:NO]) ok++; else bad++;
    }
    NSLog(@"SHIM dump: %@ -> %@ ok=%d bad=%d", src, dst, ok, bad);
}

__attribute__((constructor)) static void ShimDumpNativeInit(void) {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *marker = [docs stringByAppendingPathComponent:@"shim_dumpnative.txt"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:marker]) return;
    NSString *spec = [NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:nil];
    if (!spec) return;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray *lines = [spec componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        for (NSString *line in lines) {
            if (line.length == 0) continue;
            NSRange bar = [line rangeOfString:@"|"];
            if (bar.location == NSNotFound) continue;
            NSString *src = [line substringToIndex:bar.location];
            NSString *dst = [docs stringByAppendingPathComponent:[line substringFromIndex:bar.location + 1]];
            ShimDumpTree(src, dst);
        }
        [[NSFileManager defaultManager] createFileAtPath:[docs stringByAppendingPathComponent:@"shim_dumpnative.done"]
                                               contents:[NSData data] attributes:nil];
        [[NSFileManager defaultManager] removeItemAtPath:marker error:nil];
        NSLog(@"SHIM dump: done");
    });
}
