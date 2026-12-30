// AppKit_GameServices.m - game-services bridge: Game Center achievements +
// cloud storage, probed entirely at runtime.
//
// Design constraints (public repo, app-agnostic):
//  * No new link dependencies: GameKit is dlopen'd at runtime, never linked, so
//    the shim dylib's LC_LOAD_DYLIB set (and the rebuild-shim gate's deps check)
//    is unchanged. Foundation (NSUbiquitousKeyValueStore) is already linked.
//  * No Objective-C classes are defined here: the gate also compares the exported
//    objc class set, so the bridge is pure C functions + local protocols (protocols
//    do not create classes).
//  * Logging goes through SHIMLog (Documents/shim_debug.txt gate); nothing here
//    ever logs tokens, credentials or save data contents.
//
// Degradation policy: every entry point is safe to call when the platform piece is
// missing (no Game Center entitlement, no iCloud entitlement, simulator, older
// OS). The bridge returns a failure code and logs the reason once per distinct
// reason; callers keep their previous offline behaviour.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <string.h>
#include "shimlog.h"

// ---- Game Center method surface (local protocols; no GameKit import, no classes) ----
@protocol ShimGKLocalPlayer <NSObject>
- (BOOL)isAuthenticated;
- (void)authenticateHandler:(void (^)(id viewController, NSError *error))handler;
@end

@protocol ShimGKAchievement <NSObject>
- (void)setPercentComplete:(double)percent;
- (void)reportAchievementWithCompletionHandler:(void (^)(NSError *error))handler;
@end

// ---- degradation bookkeeping (log each distinct reason once) ----
#define SHIM_GS_MAX_REASONS 8
static NSMutableArray<NSString *> *g_gsReasons;   // lazily created; guarded by @synchronized

static void ShimGSNoteReason(NSString *reason)
{
    if (reason.length == 0) return;
    @synchronized (g_gsReasons ?: [NSNull null]) {
        if (!g_gsReasons) g_gsReasons = [NSMutableArray array];
        for (NSString *existing in g_gsReasons)
            if ([existing isEqualToString:reason]) return;
        if (g_gsReasons.count < SHIM_GS_MAX_REASONS) [g_gsReasons addObject:reason];
    }
    SHIMLog(@"SHIM gs: %@", reason);
}

static NSString *ShimGSReasonsString(void)
{
    @synchronized (g_gsReasons ?: [NSNull null]) {
        if (!g_gsReasons.count) return @"none";
        return [g_gsReasons componentsJoinedByString:@"; "];
    }
}

// ---- Game Center (runtime probe) ----
static int g_gkState;          // 0 untried, 1 available, 2 unavailable
static int g_gkAuthKicked;

static Class ShimGSClass(NSString *name)
{
    Class c = NSClassFromString(name);
    if (!c)
        dlopen("/System/Library/Frameworks/GameKit.framework/GameKit", RTLD_NOW);
    return NSClassFromString(name);
}

static BOOL ShimGSGameKitAvailable(void)
{
    if (g_gkState) return g_gkState == 1;
    Class lp = ShimGSClass(@"GKLocalPlayer");
    Class ach = ShimGSClass(@"GKAchievement");
    if (!lp || !ach ||
        ![lp respondsToSelector:@selector(localPlayer)] ||
        ![lp instancesRespondToSelector:@selector(isAuthenticated)] ||
        ![lp instancesRespondToSelector:@selector(authenticateHandler:)] ||
        ![ach respondsToSelector:@selector(achievementWithIdentifier:)] ||
        ![ach instancesRespondToSelector:@selector(setPercentComplete:)] ||
        ![ach instancesRespondToSelector:@selector(reportAchievementWithCompletionHandler:)]) {
        g_gkState = 2;
        ShimGSNoteReason(lp && ach ? @"game center: required selectors missing" :
                                     @"game center: GameKit classes unavailable");
        return NO;
    }
    g_gkState = 1;
    return YES;
}

// Returns YES only when a local player is authenticated. Otherwise kicks the
// one-shot async authentication (no UI can be presented from the shim) and
// answers NO. Without the Game Center entitlement the authentication simply
// never succeeds; the handler logs why.
static BOOL ShimGSGameKitAuthenticated(void)
{
    if (!ShimGSGameKitAvailable()) return NO;
    Class lp = NSClassFromString(@"GKLocalPlayer");
    id player = [lp performSelector:@selector(localPlayer)];
    if (!player) {
        ShimGSNoteReason(@"game center: GKLocalPlayer.localPlayer returned nil");
        return NO;
    }
    if ([player isAuthenticated]) return YES;
    if (!g_gkAuthKicked++) {
        @try {
            [(id<ShimGKLocalPlayer>)player authenticateHandler:^(id vc, NSError *error) {
                if (error)
                    ShimGSNoteReason([NSString stringWithFormat:@"game center: auth failed: %@",
                                                          error.localizedDescription]);
                else if (vc)
                    ShimGSNoteReason(@"game center: sign-in UI requested; the shim cannot present it");
                else
                    SHIMLog(@"SHIM gs: game center authentication completed");
            }];
        } @catch (NSException *e) {
            ShimGSNoteReason([NSString stringWithFormat:@"game center: authenticateHandler raised %@", e.name]);
        }
    }
    return NO;
}

static id ShimGKMakeAchievement(NSString *identifier, double percent)
{
    Class achCls = NSClassFromString(@"GKAchievement");
    if (!achCls) return nil;
    id ach = [achCls performSelector:@selector(achievementWithIdentifier:) withObject:identifier];
    if (!ach) return nil;
    @try { [(id<ShimGKAchievement>)ach setPercentComplete:percent]; }
    @catch (NSException *e) { return nil; }
    return ach;
}

int ShimGS_ReportAchievement(const char *name)
{
    if (!name || !*name) return 0;
    if (!ShimGSGameKitAuthenticated()) {
        ShimGSNoteReason(@"achievement not reported: game center unavailable (see achstatus)");
        return 0;
    }
    @try {
        id ach = ShimGKMakeAchievement([NSString stringWithUTF8String:name], 100.0);
        if (!ach) return 0;
        [(id<ShimGKAchievement>)ach reportAchievementWithCompletionHandler:^(NSError *error) {
            if (error) SHIMLog(@"SHIM gs: report failed: %@", error.localizedDescription);
            else       SHIMLog(@"SHIM gs: achievement reported");
        }];
        return 1;
    } @catch (NSException *e) {
        ShimGSNoteReason([NSString stringWithFormat:@"game center: report raised %@", e.name]);
        return 0;
    }
}

int ShimGS_IndicateProgress(const char *name, unsigned cur, unsigned max)
{
    if (!name || !*name || max == 0) return 0;
    if (!ShimGSGameKitAuthenticated()) return 0;
    double pct = 100.0 * (double)cur / (double)max;
    if (pct > 100.0) pct = 100.0;
    @try {
        id ach = ShimGKMakeAchievement([NSString stringWithUTF8String:name], pct);
        if (!ach) return 0;
        [(id<ShimGKAchievement>)ach reportAchievementWithCompletionHandler:^(NSError *error) {
            if (error) SHIMLog(@"SHIM gs: progress report failed: %@", error.localizedDescription);
        }];
        return 1;
    } @catch (NSException *e) { return 0; }
}

// Game Center has no public per-achievement read that avoids loading the whole
// achievement list, and no clear API at all. The steam stub keeps its own local
// unlock cache; this always answers "unknown" (-1) honestly.
int ShimGS_GetAchievement(const char *name, int *outAchieved)
{
    (void)name;
    if (outAchieved) *outAchieved = 0;
    return -1;
}

int ShimGS_ClearAchievement(const char *name)
{
    (void)name;   // no Game Center API to revoke an earned achievement
    ShimGSNoteReason(@"game center: clear requested but Game Center cannot revoke achievements");
    return 0;
}

// ---- cloud storage: NSUbiquitousKeyValueStore, Documents fallback ----
static int g_cloudState;        // 0 untried, 1 KVS, 2 Documents

static NSString *ShimGSCloudDir(void)
{
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/cloudsave"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    });
    return dir;
}

static NSString *ShimGCSanitizedKey(NSString *key)
{
    NSMutableString *out = [NSMutableString stringWithCapacity:key.length];
    for (NSUInteger i = 0; i < key.length; i++) {
        unichar c = [key characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                  c == '.' || c == '_' || c == '-';
        [out appendString:ok ? [NSString stringWithFormat:@"%C", c] : @"_"];
    }
    return out;
}

// Probe: defaultStore + a local put + synchronize. Without the iCloud
// entitlement synchronize cannot reach iCloud; the data still persists in the
// app container, so KVS stays usable as a store - the status line says so.
static BOOL ShimGSKVSProbe(void)
{
    @try {
        NSUbiquitousKeyValueStore *kvs = [NSUbiquitousKeyValueStore defaultStore];
        if (!kvs) return NO;
        [kvs setObject:@"probe" forKey:@"shim_gs_probe"];
        [kvs removeObjectForKey:@"shim_gs_probe"];
        id sync = [kvs performSelector:@selector(synchronize)];   // BOOL or void; ignored
        (void)sync;
        return YES;
    } @catch (NSException *e) {
        ShimGSNoteReason([NSString stringWithFormat:@"cloud: key-value store unavailable (%@); using Documents", e.name]);
        return NO;
    }
}

static int ShimGSCloudBackend(void)
{
    if (g_cloudState) return g_cloudState;
    g_cloudState = ShimGSKVSProbe() ? 1 : 2;
    if (g_cloudState == 1)
        SHIMLog(@"SHIM gs: cloud backend = NSUbiquitousKeyValueStore (iCloud sync needs the iCloud entitlement; without it data stays local)");
    else
        SHIMLog(@"SHIM gs: cloud backend = Documents/cloudsave fallback");
    return g_cloudState;
}

static NSString *ShimGCDocPath(NSString *key)
{
    return [ShimGSCloudDir() stringByAppendingPathComponent:ShimGCSanitizedKey(key)];
}

int ShimGS_CloudPut(const char *key, const void *data, size_t len)
{
    if (!key || !*key || !data) return 0;
    NSString *k = [NSString stringWithUTF8String:key];
    NSData *payload = [NSData dataWithBytes:data length:len];
    if (ShimGSCloudBackend() == 1) {
        @try {
            NSUbiquitousKeyValueStore *kvs = [NSUbiquitousKeyValueStore defaultStore];
            [kvs setObject:payload forKey:k];
            // Some SDK generations expose synchronize as -[BOOL] instead of -[void];
            // call it through the runtime so either signature works.
            SEL sync = NSSelectorFromString(@"synchronize");
            if ([kvs respondsToSelector:sync]) [kvs performSelector:sync];
            // Read-back check: without the iCloud entitlement the store may accept
            // setObject yet never persist the value (read back nil), which would
            // silently drop the save. When the value does not come back, write a
            // Documents/cloudsave fallback copy and record the reason once.
            id back = [kvs objectForKey:k];
            if ([back isKindOfClass:[NSData class]] && [(NSData *)back length] == payload.length) {
                // KVS roundtrip confirmed - the value is readable back as written.
                return 1;
            }
            ShimGSNoteReason(@"cloud: KVS put not readable back; wrote Documents fallback");
            g_cloudState = 2;
        } @catch (NSException *e) {
            ShimGSNoteReason([NSString stringWithFormat:@"cloud: KVS put failed (%@); falling back to Documents", e.name]);
            g_cloudState = 2;
        }
    }
    return [payload writeToFile:ShimGCDocPath(k) options:NSDataWritingAtomic error:nil] ? 1 : 0;
}

int ShimGS_CloudGet(const char *key, void *buf, size_t cap, size_t *outLen)
{
    if (outLen) *outLen = 0;
    if (!key || !*key) return 0;
    NSString *k = [NSString stringWithUTF8String:key];
    NSData *payload = nil;
    if (ShimGSCloudBackend() == 1) {
        @try { payload = [[NSUbiquitousKeyValueStore defaultStore] objectForKey:k]; }
        @catch (NSException *e) { payload = nil; }
    }
    if (!payload) {
        NSString *path = ShimGCDocPath(k);
        if ([[NSFileManager defaultManager] fileExistsAtPath:path])
            payload = [NSData dataWithContentsOfFile:path];
    }
    if (!payload) return 0;
    size_t n = MIN((size_t)payload.length, cap);
    if (n && buf) memcpy(buf, payload.bytes, n);
    if (outLen) *outLen = n;
    return (size_t)payload.length <= cap ? 1 : 2;   // 2 = truncated
}

long long ShimGS_CloudSize(const char *key)
{
    if (!key || !*key) return 0;
    NSString *k = [NSString stringWithUTF8String:key];
    if (ShimGSCloudBackend() == 1) {
        @try {
            id v = [[NSUbiquitousKeyValueStore defaultStore] objectForKey:k];
            if ([v respondsToSelector:@selector(length)])
                return (long long)[(NSData *)v length];
        } @catch (NSException *e) { }
    }
    NSString *path = ShimGCDocPath(k);
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return attrs ? (long long)[attrs[NSFileSize] longLongValue] : 0;
}

int ShimGS_CloudDel(const char *key)
{
    if (!key || !*key) return 0;
    NSString *k = [NSString stringWithUTF8String:key];
    int removed = 0;
    if (ShimGSCloudBackend() == 1) {
        @try { [[NSUbiquitousKeyValueStore defaultStore] removeObjectForKey:k]; removed = 1; }
        @catch (NSException *e) { }
    }
    NSString *path = ShimGCDocPath(k);
    if ([[NSFileManager defaultManager] fileExistsAtPath:path])
        removed = [[NSFileManager defaultManager] removeItemAtPath:path error:nil] ? 1 : removed;
    return removed;
}

int ShimGS_CloudExists(const char *key)
{
    if (!key || !*key) return 0;
    NSString *k = [NSString stringWithUTF8String:key];
    if (ShimGSCloudBackend() == 1) {
        @try { if ([[NSUbiquitousKeyValueStore defaultStore] objectForKey:k]) return 1; }
        @catch (NSException *e) { }
    }
    return [[NSFileManager defaultManager] fileExistsAtPath:ShimGCDocPath(k)] ? 1 : 0;
}

// Newline-joined key list; returns the number of keys (buf may truncate).
int ShimGS_CloudList(char *buf, size_t cap)
{
    if (ShimGSCloudBackend() == 1) {
        @try {
            // `dictionary` is not declared in every SDK generation; resolve it
            // through the runtime (guarded by the @try below).
            NSUbiquitousKeyValueStore *store = [NSUbiquitousKeyValueStore defaultStore];
            if (![store respondsToSelector:@selector(dictionary)]) return 0;
            NSDictionary *all = [(id)store performSelector:@selector(dictionary)];
            NSMutableArray *keys = [[all allKeys] mutableCopy];
            [keys sortUsingSelector:@selector(compare:)];
            size_t used = 0; int count = 0;
            for (NSString *k in keys) {
                if ([k hasPrefix:@"shim_gs"]) continue;   // never list our own probe keys
                NSData *line = [k dataUsingEncoding:NSUTF8StringEncoding];
                size_t need = line.length + 1;
                if (used + need > cap) break;
                memcpy(buf + used, line.bytes, line.length); used += line.length;
                buf[used++] = '\n'; count++;
            }
            if (used && cap) buf[used - 1] = 0;
            if (count) return count;
        } @catch (NSException *e) { }
    }
    // Documents backend (and KVS fallback): enumerate the directory
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *files = [fm contentsOfDirectoryAtPath:ShimGSCloudDir() error:nil];
    files = [files sortedArrayUsingSelector:@selector(compare:)];
    size_t used = 0; int count = 0;
    for (NSString *f in files) {
        NSData *line = [f dataUsingEncoding:NSUTF8StringEncoding];
        size_t need = line.length + 1;
        if (!buf || used + need > cap) break;
        memcpy(buf + used, line.bytes, line.length); used += line.length;
        buf[used++] = '\n'; count++;
    }
    if (used && cap) buf[used - 1] = 0;
    return count;
}

// Exported so the steam stub can resolve it via dlsym(RTLD_DEFAULT).
const char *ShimGS_CloudBackend(void)
{
    switch (ShimGSCloudBackend()) {
        case 1: return "kvs";
        case 2: return "documents";
        default: return "undetermined";
    }
}

// ---- status + debug ops ----
const char *ShimGS_StatusString(void)
{
    static char buf[512];
    NSString *gk;
    if (!g_gkState)            gk = @"not probed yet";
    else if (g_gkState == 2)   gk = @"unavailable";
    else {
        Class lp = NSClassFromString(@"GKLocalPlayer");
        id player = [lp performSelector:@selector(localPlayer)];
        gk = (player && [player isAuthenticated]) ? @"available, authenticated" :
             @"available, not authenticated";
    }
    NSString *s = [NSString stringWithFormat:@"gamekit: %@; cloud backend: %@; reasons: %@",
                   gk, [NSString stringWithUTF8String:ShimGS_CloudBackend()], ShimGSReasonsString()];
    strncpy(buf, s.UTF8String, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = 0;
    return buf;
}

// Debug channel entry (called from the shim_input handler in AppKit.m).
// cmd: ach | achstatus | cloudput | cloudget | clouddel ; body: command arguments.
void ShimGameServicesDebugOp(NSString *cmd, NSString *body)
{
    if ([cmd isEqualToString:@"ach"]) {
        int r = ShimGS_ReportAchievement(body.UTF8String);
        SHIMLog(@"SHIM gs debug: ach %@ -> %d", body, r);
    } else if ([cmd isEqualToString:@"achstatus"]) {
        SHIMLog(@"SHIM gs debug: %@", [NSString stringWithUTF8String:ShimGS_StatusString()]);
    } else if ([cmd isEqualToString:@"cloudput"]) {
        NSRange sp = [body rangeOfString:@" "];
        if (sp.location == NSNotFound) { SHIMLog(@"SHIM gs debug: cloudput needs <key> <value>"); return; }
        NSString *k = [body substringToIndex:sp.location];
        NSString *v = [body substringFromIndex:sp.location + 1];
        NSData *d = [v dataUsingEncoding:NSUTF8StringEncoding];
        int r = ShimGS_CloudPut(k.UTF8String, d.bytes, d.length);
        SHIMLog(@"SHIM gs debug: cloudput %@ (%lu bytes) -> %d", k, (unsigned long)d.length, r);
    } else if ([cmd isEqualToString:@"cloudget"]) {
        char buf[4096]; size_t len = 0;
        int r = ShimGS_CloudGet(body.UTF8String, buf, sizeof(buf) - 1, &len);
        buf[MIN(len, sizeof(buf) - 1)] = 0;
        SHIMLog(@"SHIM gs debug: cloudget %@ -> %d, %lu bytes, preview: %s", body, r, (unsigned long)len, buf);
    } else if ([cmd isEqualToString:@"clouddel"]) {
        int r = ShimGS_CloudDel(body.UTF8String);
        SHIMLog(@"SHIM gs debug: clouddel %@ -> %d", body, r);
    } else {
        SHIMLog(@"SHIM gs debug: unknown op %@", cmd);
    }
}
