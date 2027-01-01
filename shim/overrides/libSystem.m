// libSystem on iOS: path redirects, case-insensitive paths, crash-site logging.
#import "shimlog.h"
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <copyfile.h>
#import <mach-o/dyld.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <fts.h>
#import <pthread.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/mount.h>
#import <sys/time.h>
#import <signal.h>
#import <objc/runtime.h>
#import <sys/ucontext.h>
#import <time.h>
#import <unistd.h>

static void *RealLibc(const char *name) {
    static void *h;
    if (!h) h = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY);
    return dlsym(h, name);
}

// MARK: Shim config, read once from the app's Info.plist (the converter writes SHIMMacRoot /
// SHIMPathRedirects / SHIMAppParentRedirect / SHIMReportedMemoryGB there).
//
// The redirect chain below runs from stat/open/access during dyld initialization, and
// NSBundle.mainBundle initialization itself calls stat -- so anything that touches NSBundle
// here re-enters the same os_unfair_lock and aborts the process (Abort Cause 259, recursive
// lock). Everything in this section is pure C + CoreFoundation + the real libc (via RealLibc);
// it never calls NSBundle/NSString and never any symbol this shim exports.
typedef struct { const char *key, *value; } ShimRedirect;

static struct {
    const char *macRoot;            // SHIMMacRoot
    const char *appParentRedirect;  // SHIMAppParentRedirect
    ShimRedirect *redirects;        // SHIMPathRedirects (string -> string)
    size_t redirectCount;
    double reportedMemoryGB;        // SHIMReportedMemoryGB (0 when absent)
    const char *migrate;            // SHIMMigrateResources ("<srcRel>=<dstRel>", NULL when absent)
    const char *link;               // SHIMLinkResources ("<srcRel>=<dstRel>", NULL when absent)
    const char *dlsymSlot;          // SHIMDlsymSlot ("0x<offset from main executable base>")
} gShimCfg;

static _Thread_local int gShimCfgLoading;  // same-thread re-entry guard (never recurses)
static dispatch_once_t gShimCfgOnce;

// Read a whole file with the real libc (never the shim's open/stat).
static char *SlurpFile(const char *path) {
    int (*realOpen)(const char *, int, ...) = RealLibc("open");
    int (*realClose)(int) = RealLibc("close");
    int (*realFstat)(int, struct stat *) = RealLibc("fstat");
    ssize_t (*realRead)(int, void *, size_t) = RealLibc("read");
    if (!realOpen || !realClose || !realFstat || !realRead) return NULL;
    int fd = realOpen(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    if (realFstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > (16 << 20)) {
        realClose(fd);
        return NULL;
    }
    size_t cap = (size_t)st.st_size + 1;
    char *buf = malloc(cap);
    if (!buf) { realClose(fd); return NULL; }
    size_t got = 0;
    while (got + 1 < cap) {
        ssize_t n = realRead(fd, buf + got, cap - 1 - got);
        if (n <= 0) break;
        got += (size_t)n;
    }
    realClose(fd);
    buf[got] = '\0';
    return buf;
}

// Copy a CFString into process-lifetime malloc'd storage; NULL for non-strings.
static const char *PlistCopyString(CFTypeRef v) {
    if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return NULL;
    CFStringRef s = (CFStringRef)v;
    CFIndex maxB = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
    char *buf = malloc((size_t)maxB);
    if (!buf) return NULL;
    if (!CFStringGetCString(s, buf, maxB, kCFStringEncodingUTF8)) { free(buf); return NULL; }
    return buf;
}

static const char *PlistString(CFDictionaryRef dict, const char *key) {
    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!k) return NULL;
    const char *v = PlistCopyString(CFDictionaryGetValue(dict, k));
    CFRelease(k);
    return v;
}

static CFStringRef PlistKey(const char *key) {
    return CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
}

static void ParseShimConfig(void) {
    // The converted binary sits at the bundle root: <bundle>/<exe>; Info.plist sits beside it.
    char exe[PATH_MAX];
    uint32_t n = sizeof exe;
    int (*realNSGEP)(char *, uint32_t *) = RealLibc("_NSGetExecutablePath");
    if (!realNSGEP || realNSGEP(exe, &n) != 0) return;
    char bundle[PATH_MAX];
    strlcpy(bundle, exe, sizeof bundle);
    char *slash = strrchr(bundle, '/');
    if (!slash) return;
    if (slash == bundle) bundle[1] = '\0'; else *slash = '\0';   // dirname(exe)
    char plistPath[PATH_MAX];
    snprintf(plistPath, sizeof plistPath, "%s/Info.plist", bundle);
    char *bytes = SlurpFile(plistPath);
    if (!bytes) return;
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)bytes, (CFIndex)strlen(bytes));
    free(bytes);
    if (!data) return;
    CFPropertyListRef pl = CFPropertyListCreateWithData(kCFAllocatorDefault, data, kCFPropertyListImmutable, NULL, NULL);
    CFRelease(data);
    if (!pl) return;
    if (CFGetTypeID(pl) != CFDictionaryGetTypeID()) { CFRelease(pl); return; }
    CFDictionaryRef dict = (CFDictionaryRef)pl;
    gShimCfg.macRoot = PlistString(dict, "SHIMMacRoot");
    gShimCfg.appParentRedirect = PlistString(dict, "SHIMAppParentRedirect");
    gShimCfg.migrate = PlistString(dict, "SHIMMigrateResources");
    gShimCfg.link = PlistString(dict, "SHIMLinkResources");
    gShimCfg.dlsymSlot = PlistString(dict, "SHIMDlsymSlot");
    CFStringRef redKey = PlistKey("SHIMPathRedirects");
    CFTypeRef red = redKey ? CFDictionaryGetValue(dict, redKey) : NULL;
    if (redKey) CFRelease(redKey);
    if (red && CFGetTypeID(red) == CFDictionaryGetTypeID()) {
        CFDictionaryRef rd = (CFDictionaryRef)red;
        CFIndex cnt = CFDictionaryGetCount(rd);
        if (cnt > 0) {
            const void **keys = calloc((size_t)cnt, sizeof(void *));
            const void **vals = calloc((size_t)cnt, sizeof(void *));
            gShimCfg.redirects = calloc((size_t)cnt, sizeof(ShimRedirect));
            if (keys && vals && gShimCfg.redirects) {
                CFDictionaryGetKeysAndValues(rd, keys, vals);
                size_t k = 0;
                for (CFIndex i = 0; i < cnt; i++) {
                    const char *ck = PlistCopyString((CFTypeRef)keys[i]);
                    const char *cv = PlistCopyString((CFTypeRef)vals[i]);
                    if (ck && cv) { gShimCfg.redirects[k].key = ck; gShimCfg.redirects[k].value = cv; k++; }
                    else { free((void *)ck); free((void *)cv); }
                }
                gShimCfg.redirectCount = k;
            }
            free(keys); free(vals);
        }
    }
    CFStringRef memKey = PlistKey("SHIMReportedMemoryGB");
    CFTypeRef mem = memKey ? CFDictionaryGetValue(dict, memKey) : NULL;
    if (memKey) CFRelease(memKey);
    if (mem && CFGetTypeID(mem) == CFNumberGetTypeID()) {
        double d = 0;
        if (CFNumberGetValue((CFNumberRef)mem, kCFNumberDoubleType, &d) && d > 0) gShimCfg.reportedMemoryGB = d;
    }
    CFRelease(pl);
}

// Load the config once. Safe from anywhere, including dyld initialization; a same-thread
// re-entry (which cannot happen now that nothing here touches Foundation) keeps the empty
// config instead of recursing or deadlocking.
static void ShimConfigLoad(void) {
    if (gShimCfgLoading) return;
    gShimCfgLoading = 1;
    dispatch_once(&gShimCfgOnce, ^{ ParseShimConfig(); });
    gShimCfgLoading = 0;
}

// MARK: Home directory (the app's data container). NSHomeDirectory() == $HOME for iOS app
// processes; read it with pure C so the redirect chain never calls Foundation. Cached once.
static const char *ShimHome(void) {
    static char home[PATH_MAX];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *h = getenv("HOME");
        if (!h || !*h) {
            // Fallback when HOME is unset: launchd also exports TMPDIR=<container>/tmp for
            // app processes, so recover the container from it; /var/mobile is the last resort
            // (a real directory, but the sandbox blocks writes outside the container).
            static char tmpHome[PATH_MAX];
            const char *t = getenv("TMPDIR");
            size_t tn = t ? strlen(t) : 0;
            if (t && tn > 4 && !strcmp(t + tn - 4, "/tmp")) {
                strlcpy(tmpHome, t, sizeof tmpHome);
                tmpHome[tn - 4] = '\0';
                h = tmpHome;
            } else {
                h = "/var/mobile";
            }
        }
        strlcpy(home, h, sizeof home);
    });
    return home;
}

// MARK: One-shot resource migration (Info.plist SHIMMigrateResources, "<srcRel>=<dstRel>").
// A full install keeps its game data inside the (read-only) app bundle, which every reinstall
// replaces; a later "small IPA" points the game at the same data under Documents instead. On
// first launch copy <bundle-root>/<srcRel> to <home>/<dstRel> so the data survives reinstalls.
// A sibling marker file <dst>.shim_migrated records that the copy happened; later launches skip.
//
// The copy can be tens of GB, far too slow to do inline: the constructor below only validates
// the config and spawns a detached thread, everything happens there. Pure C + real libc
// (RealLibc) + write(2) -- never Foundation/NSLog and never this file's own redirecting
// open/stat/access/unlink/rmdir/opendir/mkdir/rename exports.

#define SHIM_MIGRATE_MARKER ".shim_migrated"

// stderr log line (snprintf + write). Only the migration thread logs here; no lock needed.
__attribute__((format(printf, 1, 2)))
static void ShimMigrateLog(const char *fmt, ...) {
    char line[2304];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    if (n > 0) {
        if (n > (int)sizeof line) n = (int)sizeof line;
        write(2, line, (size_t)n);
    }
}

// Recursive delete with the real libc (the shim's opendir/unlink/rmdir exports redirect).
static int ShimMigrateRmrf(const char *path) {
    static int (*realStat)(const char *, struct stat *);
    static int (*realUnlink)(const char *);
    static int (*realRmdir)(const char *);
    static DIR *(*realOpendir)(const char *);
    static struct dirent *(*realReaddir)(DIR *);
    static void (*realClosedir)(DIR *);
    if (!realStat) {
        realStat = RealLibc("stat");
        realUnlink = RealLibc("unlink");
        realRmdir = RealLibc("rmdir");
        realOpendir = RealLibc("opendir");
        realReaddir = RealLibc("readdir");
        realClosedir = RealLibc("closedir");
    }
    if (!realStat || !realUnlink || !realRmdir || !realOpendir || !realReaddir || !realClosedir) return -1;
    struct stat st;
    if (realStat(path, &st) != 0) return 0;                        // already gone
    if (!S_ISDIR(st.st_mode)) return realUnlink(path) == 0 ? 0 : -1;
    DIR *d = realOpendir(path);
    if (!d) return -1;
    int rc = 0;
    struct dirent *e;
    while ((e = realReaddir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char child[PATH_MAX];
        snprintf(child, sizeof child, "%s/%s", path, e->d_name);
        if (ShimMigrateRmrf(child) != 0) rc = -1;
    }
    realClosedir(d);
    if (realRmdir(path) != 0) rc = -1;
    return rc;
}

// Create a directory and missing parents with the real mkdir (EEXIST is fine).
static void ShimMigrateMkdirp(const char *path) {
    int (*realMkdir)(const char *, mode_t) = RealLibc("mkdir");
    if (!realMkdir || !path || !*path) return;
    char buf[PATH_MAX];
    strlcpy(buf, path, sizeof buf);
    for (char *p = buf + 1; *p; p++)
        if (*p == '/') { *p = '\0'; realMkdir(buf, 0755); *p = '/'; }
    realMkdir(buf, 0755);
}

// Log the free space of the filesystem holding dst, walking up until an existing ancestor
// answers (dst itself usually does not exist yet). Best effort: no statfs symbol, just skip.
static void ShimMigrateLogFree(const char *dst) {
    int (*realStatfs)(const char *, struct statfs *) = RealLibc("statfs");
    if (!realStatfs) return;
    char probe[PATH_MAX];
    strlcpy(probe, dst, sizeof probe);
    for (;;) {
        struct statfs sb;
        if (realStatfs(probe, &sb) == 0) {
            unsigned long long freeBytes = (unsigned long long)sb.f_bavail * (unsigned long long)sb.f_bsize;
            ShimMigrateLog("SHIM migrate FREE %llu\n", freeBytes);
            return;
        }
        char *slash = strrchr(probe, '/');
        if (!slash || slash == probe) return;
        *slash = '\0';
    }
}

// The whole migration, off the launch path. arg = the SHIMMigrateResources value (config
// storage lives for the whole process). Every file operation goes through RealLibc.
static void *ShimMigrateThread(void *arg) {
    const char *spec = (const char *)arg;
    ShimConfigLoad();
    if (!spec) return NULL;
    // "<srcRel>=<dstRel>": split on the first '=' only; both halves must be non-empty.
    const char *eq = strchr(spec, '=');
    if (!eq || eq == spec || eq[1] == '\0') return NULL;
    size_t srcLen = (size_t)(eq - spec);
    const char *dstRel = eq + 1;
    if (srcLen >= PATH_MAX) return NULL;
    char srcRel[PATH_MAX];
    memcpy(srcRel, spec, srcLen);
    srcRel[srcLen] = '\0';

    // The real app bundle root: dirname of the real executable path, like ParseShimConfig.
    char exe[PATH_MAX];
    uint32_t n = sizeof exe;
    int (*realNSGEP)(char *, uint32_t *) = RealLibc("_NSGetExecutablePath");
    if (!realNSGEP || realNSGEP(exe, &n) != 0) return NULL;
    char bundle[PATH_MAX];
    strlcpy(bundle, exe, sizeof bundle);
    char *slash = strrchr(bundle, '/');
    if (!slash) return NULL;
    if (slash == bundle) bundle[1] = '\0'; else *slash = '\0';   // dirname(exe)

    char src[PATH_MAX], dst[PATH_MAX];
    if (snprintf(src, sizeof src, "%s/%s", bundle, srcRel) >= (int)sizeof src) return NULL;
    if (snprintf(dst, sizeof dst, "%s/%s", ShimHome(), dstRel) >= (int)sizeof dst) return NULL;
    char marker[PATH_MAX + sizeof SHIM_MIGRATE_MARKER];
    if (snprintf(marker, sizeof marker, "%s%s", dst, SHIM_MIGRATE_MARKER) >= (int)sizeof marker) return NULL;
    char tmp[PATH_MAX + 32];
    if (snprintf(tmp, sizeof tmp, "%s.shimtmp-%d", dst, (int)getpid()) >= (int)sizeof tmp) return NULL;

    int (*realAccess)(const char *, int) = RealLibc("access");
    int (*realOpen)(const char *, int, ...) = RealLibc("open");
    int (*realClose)(int) = RealLibc("close");
    int (*realRename)(const char *, const char *) = RealLibc("rename");
    int (*realCopyfile)(const char *, const char *, copyfile_state_t, copyfile_flags_t) = RealLibc("copyfile");
    if (!realAccess || !realOpen || !realClose || !realRename || !realCopyfile) {
        ShimMigrateLog("SHIM migrate FAIL init\n");
        return NULL;
    }

    ShimMigrateLog("SHIM migrate start pid=%d %s -> %s\n", (int)getpid(), src, dst);
    if (realAccess(marker, F_OK) == 0) {                          // migrated on an earlier launch
        ShimMigrateLog("SHIM migrate skip marker\n");
        return NULL;
    }
    if (realAccess(src, F_OK) != 0) {
        ShimMigrateLog("SHIM migrate skip no src\n");
        return NULL;
    }
    // dst is migration-managed: drop a stale copy (present without a marker) before re-copying.
    if (realAccess(dst, F_OK) == 0 && ShimMigrateRmrf(dst) != 0) {
        ShimMigrateLog("SHIM migrate FAIL rmtree errno=%d\n", errno);
        return NULL;
    }
    // Drop a leftover temp dir from an earlier run that was killed mid-copy.
    if (realAccess(tmp, F_OK) == 0 && ShimMigrateRmrf(tmp) != 0) {
        ShimMigrateLog("SHIM migrate FAIL rmtmp errno=%d\n", errno);
        return NULL;
    }
    // copyfile may not create missing parents; make sure dst's directory exists.
    char dir[PATH_MAX];
    strlcpy(dir, dst, sizeof dir);
    char *dslash = strrchr(dir, '/');
    if (dslash && dslash != dir) *dslash = '\0';
    if (dir[0]) ShimMigrateMkdirp(dir);

    ShimMigrateLogFree(dst);
    int r = realCopyfile(src, tmp, NULL, COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE);
    if (r != 0) {
        ShimMigrateLog("SHIM migrate FAIL copy errno=%d\n", errno);
        ShimMigrateRmrf(tmp);
        return NULL;
    }
    // Atomic publish: tmp and dst share a parent, so rename() cannot cross filesystems.
    if (realRename(tmp, dst) != 0) {
        ShimMigrateLog("SHIM migrate FAIL rename errno=%d\n", errno);
        ShimMigrateRmrf(tmp);
        return NULL;
    }
    int fd = realOpen(marker, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        // Data is migrated but unmarked; the next launch would re-copy. Log and carry on.
        ShimMigrateLog("SHIM migrate FAIL marker errno=%d\n", errno);
    } else {
        ssize_t (*realWrite)(int, const void *, size_t) = RealLibc("write");
        if (realWrite) realWrite(fd, "1", 1);
        realClose(fd);
    }
    ShimMigrateLog("SHIM migrate ok %s\n", dst);
    return NULL;
}

// Launch the migration off the startup path (the copy can be tens of GB and would trip the
// iOS launch watchdog). Invalid configs (no '=', or an empty side) are silently no-ops.
__attribute__((constructor))
static void ShimMigrateResources(void) {
    ShimConfigLoad();
    const char *spec = gShimCfg.migrate;
    if (!spec || !*spec) return;
    const char *eq = strchr(spec, '=');
    if (!eq || eq == spec || eq[1] == '\0') return;
    pthread_attr_t attr;
    pthread_t th;
    if (pthread_attr_init(&attr) != 0) return;
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&th, &attr, ShimMigrateThread, (void *)spec);
    pthread_attr_destroy(&attr);
    if (rc != 0) ShimMigrateLog("SHIM migrate FAIL thread errno=%d\n", rc);
}

// MARK: One-shot resource link (Info.plist SHIMLinkResources, "<srcRel>=<dstRel>").
// Same job as SHIMMigrateResources for read-only data whose copy is too large to finish
// before the game exits or the launch watchdog fires: symlink <home>/<dstRel> to
// <bundle-root>/<srcRel> instead of copying it. Instant and needs no extra space; the
// bundle copy is replaced by every reinstall, so the link is refreshed only when the
// destination does not exist yet (a launch after reinstall drops/recreates it if stale).
// Pure C + real libc, runs in a constructor before main() like the migration start.
__attribute__((constructor))
static void ShimLinkResources(void) {
    ShimConfigLoad();
    const char *spec = gShimCfg.link;
    if (!spec || !*spec) return;
    const char *eq = strchr(spec, '=');
    if (!eq || eq == spec || eq[1] == '\0') return;
    size_t srcLen = (size_t)(eq - spec);
    const char *dstRel = eq + 1;
    if (srcLen >= PATH_MAX) return;
    char srcRel[PATH_MAX];
    memcpy(srcRel, spec, srcLen);
    srcRel[srcLen] = '\0';
    char exe[PATH_MAX]; uint32_t n = sizeof exe;
    int (*realNSGEP)(char *, uint32_t *) = RealLibc("_NSGetExecutablePath");
    if (!realNSGEP || realNSGEP(exe, &n) != 0) return;
    char bundle[PATH_MAX];
    strlcpy(bundle, exe, sizeof bundle);
    char *slash = strrchr(bundle, '/');
    if (!slash) return;
    if (slash == bundle) bundle[1] = '\0'; else *slash = '\0';
    char src[PATH_MAX], dst[PATH_MAX];
    if (snprintf(src, sizeof src, "%s/%s", bundle, srcRel) >= (int)sizeof src) return;
    if (snprintf(dst, sizeof dst, "%s/%s", ShimHome(), dstRel) >= (int)sizeof dst) return;
    int (*realAccess)(const char *, int) = RealLibc("access");
    int (*realLstat)(const char *, struct stat *) = RealLibc("lstat");
    int (*realReadlink)(const char *, char *, size_t) = RealLibc("readlink");
    int (*realUnlink)(const char *) = RealLibc("unlink");
    int (*realSymlink)(const char *, const char *) = RealLibc("symlink");
    if (!realAccess || !realLstat || !realUnlink || !realSymlink) return;
    if (realAccess(src, F_OK) != 0) { ShimMigrateLog("SHIM link skip no src\n"); return; }
    struct stat st;
    if (realLstat(dst, &st) == 0) {
        // Already there: keep it while it still points at this bundle's copy; a link left
        // by a previous install names a dead bundle path, so replace it.
        char cur[PATH_MAX];
        ssize_t len = (S_ISLNK(st.st_mode) && realReadlink) ? realReadlink(dst, cur, sizeof cur - 1) : -1;
        if (len > 0) {
            cur[len] = '\0';
            if (strcmp(cur, src) == 0) return;
        }
        if (S_ISLNK(st.st_mode) && realUnlink(dst) == 0) { /* stale link removed */ }
        else { ShimMigrateLog("SHIM link skip exists\n"); return; }
    }
    char dir[PATH_MAX];
    strlcpy(dir, dst, sizeof dir);
    char *dslash = strrchr(dir, '/');
    if (dslash && dslash != dir) *dslash = '\0';
    if (dir[0]) ShimMigrateMkdirp(dir);
    if (realSymlink(src, dst) != 0) {
        ShimMigrateLog("SHIM link FAIL errno=%d\n", errno);
        return;
    }
    ShimMigrateLog("SHIM link ok %s\n", dstRel);
}

// MARK: Synthetic project descriptor for a *.uproject the package never shipped.
// A packaged UE build opens its descriptor file at startup and stops with "Failed to open
// descriptor file ..." when it is absent -- a cooked depot does not carry one. Serve any
// *.uproject that is not on disk from a small descriptor written once into the app container
// (Documents), so the engine's descriptor gate passes. The content is the minimal project
// description: a monolithic build reads the Modules/Plugins lists for information only, so
// FileVersion 3 with empty association/category/description is enough. The file name is
// generic and the location is built at runtime from ShimHome(), so nothing here names a
// game or bakes in an install directory.
//
// Like the redirect chain below this runs from open/stat/access during dyld initialization:
// pure C + RealLibc + write(2) -- never Foundation/NSLog and never this file's own
// redirecting open/stat/access/mkdir exports.

#define SHIM_UPROJECT_REL "Documents/shim_ue_project.uproject"

static const char SHIM_UPROJECT_JSON[] =
    "{\n\t\"FileVersion\": 3,\n\t\"EngineAssociation\": \"\",\n\t\"Category\": \"\",\n\t\"Description\": \"\"\n}\n";

// True only for a path whose last component ends in .uproject (case-insensitive, as on
// macOS) and which the real file system does not have. A descriptor that really exists is
// left alone and read as shipped.
static int ShimUProjectMissing(const char *path) {
    if (!path) return 0;
    size_t n = strlen(path);
    const size_t ext = sizeof ".uproject" - 1;
    if (n < ext || strcasecmp(path + n - ext, ".uproject") != 0) return 0;
    int (*realAccess)(const char *, int) = RealLibc("access");
    if (!realAccess) return 0;
    return realAccess(path, F_OK) != 0;
}

// Write the container copy with the real libc. Returns 1 once the descriptor is readable.
static int ShimUProjectCreate(void) {
    int (*realOpen)(const char *, int, ...) = RealLibc("open");
    int (*realClose)(int) = RealLibc("close");
    ssize_t (*realWrite)(int, const void *, size_t) = RealLibc("write");
    if (!realOpen || !realClose || !realWrite) return 0;
    char path[PATH_MAX];
    int n = snprintf(path, sizeof path, "%s/%s", ShimHome(), SHIM_UPROJECT_REL);
    if (n <= 0 || (size_t)n >= sizeof path) return 0;
    char dir[PATH_MAX];                                    // <home>/Documents
    strlcpy(dir, path, sizeof dir);
    char *slash = strrchr(dir, '/');
    if (!slash || slash == dir) return 0;
    *slash = '\0';
    ShimMigrateMkdirp(dir);                                // Documents always exists; be safe
    int fd = realOpen(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return 0;
    size_t len = strlen(SHIM_UPROJECT_JSON);
    ssize_t w = realWrite(fd, SHIM_UPROJECT_JSON, len);
    realClose(fd);
    return w == (ssize_t)len;
}

// Hand back the container path, creating the descriptor on first use in this process.
// Returns 0 and leaves buf untouched when it could not be written: the caller then keeps
// the original path, which fails exactly as it did before this hook existed.
static int ShimUProjectPath(char *buf, size_t size) {
    static dispatch_once_t once;
    static int ready;
    dispatch_once(&once, ^{ ready = ShimUProjectCreate(); });
    if (!ready) return 0;
    char path[PATH_MAX];
    int n = snprintf(path, sizeof path, "%s/%s", ShimHome(), SHIM_UPROJECT_REL);
    if (n <= 0 || (size_t)n >= sizeof path || (size_t)n >= size) return 0;
    strlcpy(buf, path, size);
    return 1;
}

// MARK: UE packaged layout redirect. A cooked UE build reaches its engine and project trees
// through "../../../" walks (relative to its working directory, which the bundle-path hooks
// place at <bundle>/<macRoot>) and through absolute paths carrying the same "/../../../"
// tail. In the converted package those trees live under <bundle>/<macRoot>/Contents/UE
// (Engine/ and <Project>/), so rewrite the walks to that root:
//   ../../../<parentOfBundle>...  -> <ueRoot>/<project>...   (Saved/ goes to the container)
// It only fires when <ueRoot> really exists as a directory (every other app is untouched)
// and only for paths the real file system does not have -- anything that resolves passes
// through. The project name is the basename of the most recent synthetic *.uproject request
// (captured in Redirect below); before one arrives it is the first non-Engine subdirectory
// of ueRoot. The package is read-only, so <ueRoot>/<project>/Saved... is moved to
// <home>/Library/Application Support/shim_ue/<project>/Saved... with the directory created.
// Like the rest of the redirect chain: pure C + RealLibc + write(2), never Foundation/NSLog,
// and diagnostics only while <home>/Documents/shim_debug.txt exists.

static char gUELayoutRoot[PATH_MAX];        // <bundle>/<macRoot>/Contents/UE; empty = disabled
static char gUELayoutParent[NAME_MAX + 1];  // real bundle's parent directory name (per-install)
static char gUEProjectName[NAME_MAX + 1];   // captured from the latest synthetic .uproject request
static char gUEProjectFound[NAME_MAX + 1];  // fallback: first non-Engine subdirectory of ueRoot
static pthread_mutex_t gUEProjectLock = PTHREAD_MUTEX_INITIALIZER;
static int gUEProjectScanned;

static int ShimUEDebugOn(void) {
    static int state = -1;
    if (state >= 0) return state;
    int (*realAccess)(const char *, int) = RealLibc("access");
    char path[PATH_MAX];
    if (!realAccess || snprintf(path, sizeof path, "%s/Documents/shim_debug.txt", ShimHome()) >= (int)sizeof path) {
        state = 0;
        return 0;
    }
    state = realAccess(path, F_OK) == 0;
    return state;
}

// write(2) diagnostics, gated on <home>/Documents/shim_debug.txt existing (dyld-init safe).
__attribute__((format(printf, 1, 2)))
static void ShimUELog(const char *fmt, ...) {
    if (!ShimUEDebugOn()) return;
    char line[2304];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    if (n > 0) {
        if (n > (int)sizeof line) n = (int)sizeof line;
        write(2, line, (size_t)n);
    }
}

// One-time detection: ueRoot must be a real directory; the bundle's parent directory name is
// read at runtime (it changes per install -- never bake it in).
static int ShimUELayoutReady(void) {
    static dispatch_once_t once;
    static int ready;
    dispatch_once(&once, ^{
        ShimConfigLoad();
        const char *macRoot = gShimCfg.macRoot;
        if (!macRoot || !*macRoot) return;
        char exe[PATH_MAX];
        uint32_t n = sizeof exe;
        int (*realNSGEP)(char *, uint32_t *) = RealLibc("_NSGetExecutablePath");
        if (!realNSGEP || realNSGEP(exe, &n) != 0) return;
        char bundle[PATH_MAX];
        strlcpy(bundle, exe, sizeof bundle);
        char *slash = strrchr(bundle, '/');
        if (!slash) return;
        if (slash == bundle) bundle[1] = '\0'; else *slash = '\0';   // dirname(exe): the .app directory
        char root[PATH_MAX];
        if (snprintf(root, sizeof root, "%s/%s/Contents/UE", bundle, macRoot) >= (int)sizeof root) return;
        int (*realStat)(const char *, struct stat *) = RealLibc("stat");
        struct stat st;
        if (!realStat || realStat(root, &st) != 0 || !S_ISDIR(st.st_mode)) return;
        char parent[PATH_MAX];
        strlcpy(parent, bundle, sizeof parent);
        slash = strrchr(parent, '/');
        if (!slash || slash == parent) return;                       // .app at the filesystem root
        *slash = '\0';                                               // dirname(bundle): its parent
        slash = strrchr(parent, '/');
        strlcpy(gUELayoutParent, slash ? slash + 1 : parent, sizeof gUELayoutParent);
        strlcpy(gUELayoutRoot, root, sizeof gUELayoutRoot);
        ready = 1;
        ShimUELog("SHIM UE layout root %s (bundle parent %s)\n", gUELayoutRoot, gUELayoutParent);
    });
    return ready;
}

// Project directory name: the captured *.uproject basename wins; otherwise the first
// non-Engine subdirectory of ueRoot, scanned once with the real opendir. Returns 1 on success.
static int ShimUEProjectName(char *out, size_t size) {
    pthread_mutex_lock(&gUEProjectLock);
    if (!gUEProjectName[0] && !gUEProjectScanned) {
        gUEProjectScanned = 1;
        DIR *(*realOpendir)(const char *) = RealLibc("opendir");
        struct dirent *(*realReaddir)(DIR *) = RealLibc("readdir");
        void (*realClosedir)(DIR *) = RealLibc("closedir");
        int (*realStat)(const char *, struct stat *) = RealLibc("stat");
        if (realOpendir && realReaddir && realClosedir && realStat) {
            DIR *d = realOpendir(gUELayoutRoot);
            struct dirent *e;
            char probe[PATH_MAX];
            struct stat st;
            while (d && (e = realReaddir(d)) != NULL) {
                if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || !strcmp(e->d_name, "Engine")) continue;
                if (snprintf(probe, sizeof probe, "%s/%s", gUELayoutRoot, e->d_name) >= (int)sizeof probe) continue;
                if (realStat(probe, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
                strlcpy(gUEProjectFound, e->d_name, sizeof gUEProjectFound);
                break;
            }
            if (d) realClosedir(d);
        }
    }
    const char *src = gUEProjectName[0] ? gUEProjectName : gUEProjectFound;
    int ok = *src != '\0';
    if (ok) strlcpy(out, src, size);
    pthread_mutex_unlock(&gUEProjectLock);
    return ok;
}

// Capture the project name from a synthetic *.uproject request (basename without the
// extension); the layout redirect above prefers it over the directory scan.
static void ShimUEProjectCapture(const char *request) {
    const char *base = strrchr(request, '/');
    base = base ? base + 1 : request;
    size_t n = strlen(base);
    const size_t ext = sizeof ".uproject" - 1;
    if (n <= ext || strcasecmp(base + n - ext, ".uproject") != 0) return;
    size_t len = n - ext;
    if (len > NAME_MAX) len = NAME_MAX;
    pthread_mutex_lock(&gUEProjectLock);
    memcpy(gUEProjectName, base, len);
    gUEProjectName[len] = '\0';
    pthread_mutex_unlock(&gUEProjectLock);
}

// Match a UE marker at the start of path (relative form) or after a "/" inside an absolute
// path (interior "/../../../..." form). On a match *rest points just past the marker -- ""
// when the marker ends the path. Component boundaries are respected on both sides.
static int ShimUEMatch(const char *path, const char *marker, const char **rest) {
    size_t ml = strlen(marker);
    size_t plen = strlen(path);
    if (plen >= ml && !strncmp(path, marker, ml) && (plen == ml || path[ml] == '/')) {
        *rest = path + ml;
        return 1;
    }
    const char *hit = path;
    while ((hit = strstr(hit, marker)) != NULL) {
        if (hit > path && hit[-1] == '/' && (hit[ml] == '\0' || hit[ml] == '/')) {
            *rest = hit + ml;
            return 1;
        }
        hit++;
    }
    return 0;
}

static const char *ShimUERedirect(const char *path, char *buf, size_t size) {
    if (!path || !*path || !ShimUELayoutReady()) return path;
    const char *rest = NULL;
    char target[PATH_MAX];
    char proj[NAME_MAX + 1];
    int isProject = 0;
    if (ShimUEMatch(path, "../../../Engine", &rest)) {
        if (snprintf(target, sizeof target, "%s/Engine%s", gUELayoutRoot, rest) >= (int)sizeof target) return path;
    } else {
        char marker[PATH_MAX];
        snprintf(marker, sizeof marker, "../../../%s", gUELayoutParent);
        if (!ShimUEMatch(path, marker, &rest)) return path;
        if (!ShimUEProjectName(proj, sizeof proj)) return path;
        if (snprintf(target, sizeof target, "%s/%s%s", gUELayoutRoot, proj, rest) >= (int)sizeof target) return path;
        isProject = 1;
    }
    // Only rewrite what the real file system does not have; anything that resolves stays put.
    int (*realAccess)(const char *, int) = RealLibc("access");
    if (!realAccess || realAccess(path, F_OK) == 0) return path;
    // Saved/ under the project tree is what the engine writes to and the package is read-only:
    // move it into the container and create the directory the engine will use.
    if (isProject) {
        char savedAt[PATH_MAX];
        if (snprintf(savedAt, sizeof savedAt, "%s/%s/Saved", gUELayoutRoot, proj) < (int)sizeof savedAt) {
            size_t spl = strlen(savedAt);
            if (!strncmp(target, savedAt, spl) && (target[spl] == '\0' || target[spl] == '/')) {
                char home[PATH_MAX];
                int hn = snprintf(home, sizeof home, "%s/Library/Application Support/shim_ue/%s%s",
                                  ShimHome(), proj, target + spl);
                if (hn > 0 && (size_t)hn < sizeof home) {
                    char dir[PATH_MAX];
                    strlcpy(dir, home, sizeof dir);
                    size_t dl = strlen(dir);
                    if (dl > 1 && dir[dl - 1] == '/') dir[--dl] = '\0';   // the path names a directory
                    else {
                        char *dslash = strrchr(dir, '/');
                        if (dslash && dslash != dir) *dslash = '\0';      // file: create its parent
                    }
                    if (dir[0]) ShimMigrateMkdirp(dir);
                    snprintf(buf, size, "%s", home);
                    ShimUELog("SHIM UE redirect %s -> %s\n", path, buf);
                    return buf;
                }
            }
        }
    }
    snprintf(buf, size, "%s", target);
    ShimUELog("SHIM UE redirect %s -> %s\n", path, buf);
    return buf;
}

// MARK: Path redirects (Info.plist SHIMPathRedirects: {"/Resources/Packages": "Documents/packages"})
// Big game data lives in the app's Documents (pushed once, survives reinstalls) instead of
// the bundle. Any path containing a key (case-insensitive) is rewritten from that point to
// <home>/<value>. Covers the libc file calls Mac games use.

static const char *FixCase(const char *path, char *buf, size_t size);

// Returns path itself, or a rewritten copy in buf (redirects, then case-insensitive matching).
static const char *RedirectOnly(const char *path, char *buf, size_t size);
static const char *Redirect(const char *path, char *buf, size_t size) {
    if (!path) return path;
    char tmp[PATH_MAX];
    const char *p = RedirectOnly(path, tmp, sizeof tmp);
    const char *f = FixCase(p, buf, size);
    if (f == p && p == tmp) { strlcpy(buf, tmp, size); f = buf; }
    // A virtual-root prefix (SHIMPathRedirects key) may be followed by an already-resolved
    // absolute path: the engine built the request from a root this chain rewrote earlier, so
    // the suffix is a real container path. When that suffix really exists, honour it as-is;
    // keeping the prefix would make the loader look for <prefix><real path> and fail.
    if (f != path && f[0] == '/') {
        for (size_t i = 0; i < gShimCfg.redirectCount; i++) {
            const char *hit = strcasestr(f, gShimCfg.redirects[i].key);
            if (!hit) continue;
            const char *rest = hit + strlen(gShimCfg.redirects[i].key);
            if (rest[0] != '/') continue;
            static int (*realAccess)(const char *, int);
            if (!realAccess) realAccess = RealLibc("access");
            if (realAccess && realAccess(rest, F_OK) == 0) {
                strlcpy(buf, rest, size);
                f = buf;
                break;
            }
        }
    }
    // Last link of the chain: a UE descriptor that is still missing after every redirect is
    // served from the synthetic container copy (see above). ShimUProjectMissing reads f
    // before anything writes buf, so f aliasing buf here is safe. The request's basename
    // doubles as the UE project name for the layout redirect (captured before buf is reused).
    if (!ShimUProjectMissing(f)) return f;
    ShimUEProjectCapture(f);
    return ShimUProjectPath(buf, size) ? buf : f;
}

static void *ShimDlopen(const char *path, int flags);
static int ShimDlopenPreflight(const char *path);

// MARK: Dynamic-library loading (dlopen / dlopen_preflight interpose).
// The libc file-call redirects above cover open/stat/access/..., but a game that dlopen()s a
// library by absolute path never passes through them: dyld resolves the path itself. Engines
// that were built for a virtualised file system hand dlopen() the same prefixed paths they use
// for data (see SHIMPathRedirects). The interposed entries below run the path through the same
// Redirect() chain as the libc file calls, then hand the rewritten path to the real loader;
// any path the redirects do not recognise passes through untouched.
struct shim_interpose { const void *replacement; const void *replacee; };
__attribute__((used, section("__DATA,__interpose"))) static const struct shim_interpose gShimDlInterpose[] = {
    {(const void *)ShimDlopen, (const void *)dlopen},
    {(const void *)ShimDlopenPreflight, (const void *)dlopen_preflight},
};

// Info.plist SHIMAppParentRedirect = "Documents/<game>": games that keep data next to their .app
// (Cyberpunk: archive/, engine/, r6/) see the iOS install folder there, which is read-only and
// changes per install. Paths in the app's parent folder (other than the app) go to <home>/<value>.
static const char *AppParentRedirect(const char *path, char *buf, size_t size) {
    static char parent[PATH_MAX], privParent[PATH_MAX], app[NAME_MAX + 1];
    static size_t parentLen, privLen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ShimConfigLoad();
        if (!gShimCfg.appParentRedirect) return;
        char exe[PATH_MAX]; uint32_t n = sizeof exe;
        int (*realNSGEP)(char *, uint32_t *) = RealLibc("_NSGetExecutablePath");
        if (!realNSGEP || realNSGEP(exe, &n)) return;
        char bundle[PATH_MAX];                                   // .../<UUID>/X.app
        strlcpy(bundle, exe, sizeof bundle);
        char *slash = strrchr(bundle, '/');
        if (!slash) return;
        if (slash == bundle) bundle[1] = '\0'; else *slash = '\0';   // dirname(exe)
        const char *dot = strrchr(bundle, '/');                  // the .app directory name
        strlcpy(app, dot ? dot + 1 : bundle, sizeof app);
        slash = strrchr(bundle, '/');
        if (!slash) return;                                      // bundle at the filesystem root
        if (slash == bundle) bundle[1] = '\0'; else *slash = '\0';   // dirname(bundle)
        strlcpy(parent, bundle, sizeof parent);
        if (!strncmp(parent, "/private/", 9)) strlcpy(privParent, parent + 8, sizeof privParent);
        else snprintf(privParent, sizeof privParent, "/private%s", parent);
        parentLen = strlen(parent); privLen = strlen(privParent);
    });
    if (!parentLen || !path) return path;
    const char *rest = NULL;
    if (!strncmp(path, parent, parentLen) && path[parentLen] == '/') rest = path + parentLen + 1;
    else if (!strncmp(path, privParent, privLen) && path[privLen] == '/') rest = path + privLen + 1;
    if (!rest || (!strncmp(rest, app, strlen(app)) && (rest[strlen(app)] == '/' || !rest[strlen(app)]))) return path;
    snprintf(buf, size, "%s/%s/%s", ShimHome(), gShimCfg.appParentRedirect, rest);
    return buf;
}

// Bundle dir = dirname of the main executable (the converted app root). Pure C.
static const char *ShimBundleDir(void) {
    static char bundle[PATH_MAX];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char exe[PATH_MAX]; uint32_t n = sizeof exe;
        int (*realNSGEP)(char *, uint32_t *) = RealLibc("_NSGetExecutablePath");
        if (!realNSGEP || realNSGEP(exe, &n) != 0) return;
        char *slash = strrchr(exe, '/');
        if (!slash) return;
        if (slash == exe) exe[1] = '\0'; else *slash = '\0';
        strlcpy(bundle, exe, sizeof bundle);
    });
    return bundle[0] ? bundle : NULL;
}

// Virtual-root mapping for engines whose Win32 layer addresses the asset tree as "/": an
// absolute path like "/Assets/..." (any top-level asset directory) names the root of the
// original machine, not anything on disk here. Each candidate is probed against the data container and the bundle
// (Documents, Documents/Assets, and the bundle's platform-root subdirectories under
// <bundle>/<macRoot>/Contents); the first that exists wins, and nothing matches falls back to
// a writable default inside the container. Real system roots and paths that already exist are
// passed through untouched, so the mapping only fires for the virtual layout.
static const char *VirtualRootMap(const char *path, char *buf, size_t size) {
    if (!path || path[0] != '/' || path[1] == '\0') return path;
    static const char *realRoots[] = { "/var/", "/private/", "/tmp/", "/usr/", "/System/", "/Library/",
        "/Applications/", "/dev/", "/etc/", "/bin/", "/sbin/", "/opt/", "/cores/", NULL };
    for (int i = 0; realRoots[i]; i++)
        if (!strncmp(path, realRoots[i], strlen(realRoots[i]))) return path;
    static int (*realAccess)(const char *, int);
    if (!realAccess) realAccess = RealLibc("access");
    if (!realAccess) return path;
    if (realAccess(path, F_OK) == 0) return path;        // a real path that happens to exist
    char roots[8][PATH_MAX]; int nr = 0;
    const char *home = ShimHome();
    snprintf(roots[nr++], PATH_MAX, "%s/Documents", home);
    snprintf(roots[nr++], PATH_MAX, "%s/Documents/Assets", home);
    const char *b = ShimBundleDir();
    if (b) {
        ShimConfigLoad();
        const char *mac = gShimCfg.macRoot ? gShimCfg.macRoot : "Mac";
        // Platform-specific asset subdirectories live under the bundle's platform root;
        // probe the candidate layouts the converter may produce, most specific first.
        const char *sub[] = { "Contents/Resources", "Contents/Assets", "Contents" };
        for (size_t i = 0; i < sizeof sub / sizeof sub[0]; i++)
            snprintf(roots[nr++], PATH_MAX, "%s/%s/%s", b, mac, sub[i]);
    }
    char probe[PATH_MAX];
    for (int i = 0; i < nr; i++) {
        if (snprintf(probe, sizeof probe, "%s%s", roots[i], path) >= (int)sizeof probe) continue;
        if (realAccess(probe, F_OK) == 0) { strlcpy(buf, probe, size); return buf; }
    }
    snprintf(buf, size, "%s/Documents%s", home, path);   // writable default in the data container
    return buf;
}

static const char *RedirectOnly(const char *path, char *buf, size_t size) {
    const char *u = ShimUERedirect(path, buf, size);
    if (u != path) return u;
    const char *a = AppParentRedirect(path, buf, size);
    if (a != path) return a;
    ShimConfigLoad();
    if (!path || gShimCfg.redirectCount == 0) return path;
    for (size_t i = 0; i < gShimCfg.redirectCount; i++) {
        const ShimRedirect *r = &gShimCfg.redirects[i];
        const char *hit = strcasestr(path, r->key);
        if (!hit) continue;
        const char *rest = hit + strlen(r->key);
        // A virtual-root prefix may already be followed by a fully resolved absolute
        // path (the engine built it from a root this chain already rewrote). When that
        // suffix is a real path on disk, honour it as-is instead of re-prefixing it --
        // re-prefixing would double the container root and the load would fail.
        if (rest[0] == '/') {
            static int (*realAccess)(const char *, int);
            if (!realAccess) realAccess = RealLibc("access");
            if (realAccess && realAccess(rest, F_OK) == 0) {
                strlcpy(buf, rest, size);
                return buf;
            }
        }
        snprintf(buf, size, "%s/%s%s", ShimHome(), r->value, rest);
        return buf;
    }
    return VirtualRootMap(path, buf, size);
}

// Mac file systems ignore case and Mac games rely on it (Crimson Desert lowercases its whole
// save path). For paths inside the app container, match each component case-insensitively
// against the disk, like macOS. Only runs when the exact path doesn't exist.
static const char *FixCase(const char *path, char *buf, size_t size) {
    static char home[PATH_MAX], privHome[PATH_MAX];
    static size_t homeLen, privLen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strlcpy(home, ShimHome(), sizeof home);  // /private/var/mobile/... or /var/...
        if (!strncmp(home, "/private/", 9)) strlcpy(privHome, home + 8, sizeof privHome);       // /var/...
        else snprintf(privHome, sizeof privHome, "/private%s", home);
        homeLen = strlen(home); privLen = strlen(privHome);
    });
    size_t prefix = 0;
    if (!strncasecmp(path, home, homeLen)) prefix = homeLen;
    else if (!strncasecmp(path, privHome, privLen)) prefix = privLen;
    else return path;
    static int (*realAccess)(const char *, int);
    if (!realAccess) realAccess = RealLibc("access");
    if (realAccess(path, F_OK) == 0) return path;
    static DIR *(*realOpendir)(const char *);
    if (!realOpendir) realOpendir = RealLibc("opendir");
    char out[PATH_MAX];
    strlcpy(out, home, sizeof out);
    const char *rest = path + prefix;
    while (*rest == '/') rest++;
    while (*rest) {
        const char *slash = strchr(rest, '/');
        size_t len = slash ? (size_t)(slash - rest) : strlen(rest);
        char comp[NAME_MAX + 1];
        snprintf(comp, sizeof comp, "%.*s", (int)len, rest);
        char probe[PATH_MAX];
        snprintf(probe, sizeof probe, "%s/%s", out, comp);
        if (realAccess(probe, F_OK) != 0) {
            DIR *d = realOpendir(out);
            struct dirent *e;
            while (d && (e = readdir(d))) if (!strcasecmp(e->d_name, comp)) { strlcpy(comp, e->d_name, sizeof comp); break; }
            if (d) closedir(d);
        }
        strlcat(out, "/", sizeof out);
        strlcat(out, comp, sizeof out);
        rest += len;
        while (*rest == '/') rest++;
    }
    strlcpy(buf, out, size);
    return buf;
}

#define REAL(ret, name, ...) static ret (*real)(__VA_ARGS__); if (!real) real = RealLibc(name)

// First 40 distinct paths the app looks for and doesn't find (where does it expect its data?).
// Pure C + write(2): this runs from stat/open/access during dyld initialization, where
// NSLog/NSMutableSet are not usable (they would re-enter the very locks that abort startup).
static void LogMissing(const char *call, const char *path, int r) {
    int saved = errno;                                      // save before anything can clobber errno
    if (r != -1 || saved != ENOENT || !path) return;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static char *seen[40];
    static int n;
    int fresh = 0;
    pthread_mutex_lock(&lock);
    if (n < 40) {
        int dup = 0;
        for (int i = 0; i < n; i++) if (!strcmp(seen[i], path)) { dup = 1; break; }
        if (!dup) {
            size_t len = strlen(path) + 1;                  // process-lifetime cache, never freed
            char *copy = malloc(len);
            if (copy) { memcpy(copy, path, len); seen[n++] = copy; fresh = 1; }
        }
    }
    pthread_mutex_unlock(&lock);
    if (!fresh) return;
    char line[512];
    int len = snprintf(line, sizeof line, "SHIM missing file (%s): %s\n", call, path);
    if (len > 0) {
        if (len > (int)sizeof line) len = (int)sizeof line;
        write(2, line, (size_t)len);
    }
    errno = saved;
}
#define EXPORT __attribute__((visibility("default")))

EXPORT int open(const char *path, int flags, ...) {
    REAL(int, "open", const char *, int, ...);
    int mode = 0;
    if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
    char buf[PATH_MAX]; int r = real(Redirect(path, buf, sizeof buf), flags, mode);
    LogMissing("open", path, r); return r;
}
EXPORT FILE *fopen(const char *path, const char *m) { REAL(FILE *, "fopen", const char *, const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf), m); }
EXPORT int stat(const char *path, struct stat *st) {
    REAL(int, "stat", const char *, struct stat *); char buf[PATH_MAX];
    int r = real(Redirect(path, buf, sizeof buf), st); LogMissing("stat", path, r); return r;
}
EXPORT int access(const char *path, int m) {
    REAL(int, "access", const char *, int); char buf[PATH_MAX];
    int r = real(Redirect(path, buf, sizeof buf), m); LogMissing("access", path, r); return r;
}
EXPORT DIR *opendir(const char *path) { REAL(DIR *, "opendir", const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf)); }
EXPORT int mkdir(const char *path, mode_t m) { REAL(int, "mkdir", const char *, mode_t); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf), m); }
EXPORT int rmdir(const char *path) { REAL(int, "rmdir", const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf)); }
EXPORT int unlink(const char *path) { REAL(int, "unlink", const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf)); }
EXPORT int remove(const char *path) { REAL(int, "remove", const char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf)); }
EXPORT int chdir(const char *path) {
    REAL(int, "chdir", const char *);
    char buf[PATH_MAX];
    const char *p = Redirect(path, buf, sizeof buf);
    int r = real(p);
    SHIMLog(@"SHIM chdir \"%s\" (as %s) -> %d", path, p, r);
    return r;
}
// Mac games derive their folders from the executable path; report the Mac layout like
// -[NSBundle executablePath] does (the real binary sits at the bundle root, see convert_app.py).
EXPORT int _NSGetExecutablePath(char *out, uint32_t *size) {
    REAL(int, "_NSGetExecutablePath", char *, uint32_t *);
    char exe[PATH_MAX]; uint32_t n = sizeof exe;
    if (real(exe, &n) != 0) return real(out, size);
    ShimConfigLoad();
    char path[PATH_MAX];
    const char *root = gShimCfg.macRoot;
    if (!root) {
        strlcpy(path, exe, sizeof path);
    } else {
        char dir[PATH_MAX];                                   // the bundle root
        strlcpy(dir, exe, sizeof dir);
        char *slash = strrchr(dir, '/');
        if (!slash) dir[0] = '\0';
        else if (slash == dir) dir[1] = '\0';
        else *slash = '\0';
        const char *name = strrchr(exe, '/');
        name = name ? name + 1 : exe;
        snprintf(path, sizeof path, "%s/%s/Contents/MacOS/%s", dir, root, name);
    }
    if (strlen(path) + 1 > *size) { *size = (uint32_t)(strlen(path) + 1); return -1; }
    strlcpy(out, path, *size);
    return 0;
}

// MARK: Image-name APIs: _dyld_get_image_name(0) / proc_pidpath(self) / dladdr(main image).
// The engine also locates its executable through these three (the real binary imports all of
// them), and the iOS layout (<bundle>/<exe>) leaks into every path-derived name. Report the
// same Mac-layout fake path the _NSGetExecutablePath hook above builds --
// <real bundle dir>/<macRoot>/Contents/MacOS/<exe basename> -- cached once for the process
// (static storage, so the returned const char* stays valid). Without SHIMMacRoot, or when the
// real exe path cannot be read, nothing is replaced and the real functions answer as before.
// Pure C + RealLibc, like the config section above: these can run during dyld initialization
// (no Foundation/NSLog), and RealLibc resolves the real implementations from libSystem's own
// image -- never this shim's exports, so there is no recursion.
static char gFakeExe[PATH_MAX];    // the fake path; "" when unavailable
static char gRealExe[PATH_MAX];    // the real exe path (dladdr comparison); "" when unavailable
static void ShimFakeExeInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ShimConfigLoad();
        const char *root = gShimCfg.macRoot;
        if (!root) return;                                     // no macRoot: keep the real paths
        char exe[PATH_MAX]; uint32_t n = sizeof exe;
        int (*realNSGEP)(char *, uint32_t *) = RealLibc("_NSGetExecutablePath");
        if (!realNSGEP || realNSGEP(exe, &n) != 0) return;     // keep the real paths
        strlcpy(gRealExe, exe, sizeof gRealExe);
        char dir[PATH_MAX];                                    // dirname(exe) = the real bundle dir
        strlcpy(dir, exe, sizeof dir);
        char *slash = strrchr(dir, '/');
        if (!slash) dir[0] = '\0';
        else if (slash == dir) dir[1] = '\0';
        else *slash = '\0';
        if (!dir[0]) return;
        const char *name = strrchr(exe, '/');
        name = name ? name + 1 : exe;
        snprintf(gFakeExe, sizeof gFakeExe, "%s/%s/Contents/MacOS/%s", dir, root, name);
    });
}
static const char *ShimFakeExePath(void) {
    ShimFakeExeInit();
    return gFakeExe[0] ? gFakeExe : NULL;
}

EXPORT const char *_dyld_get_image_name(uint32_t index) {
    REAL(const char *, "_dyld_get_image_name", uint32_t);
    if (index == 0) {                                          // index 0 is the main executable
        const char *fake = ShimFakeExePath();
        if (fake) return fake;
    }
    return real(index);
}

// The iOS SDK ships no <libproc.h>; declare the prototype here (same signature as macOS).
int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
EXPORT int proc_pidpath(int pid, void *buffer, uint32_t buffersize) {
    REAL(int, "proc_pidpath", int, void *, uint32_t);
    if (pid == getpid()) {
        const char *fake = ShimFakeExePath();
        size_t len = fake ? strlen(fake) + 1 : 0;
        if (len && buffersize >= len) { memcpy(buffer, fake, len); return (int)len; }
        // Too small for the fake path: fall through to the real function, which writes the real
        // path -- the caller still gets a valid answer instead of a failure code.
    }
    return real(pid, buffer, buffersize);
}

EXPORT int dladdr(const void *addr, Dl_info *info) {
    REAL(int, "dladdr", const void *, Dl_info *);
    int r = real(addr, info);
    if (r != 0 || !info) return r;
    // Swap only the main executable's dli_fname for the fake path; dli_fbase/dli_sname/
    // dli_saddr keep the real values. The SHIM FAULT logging below calls dladdr and prints the
    // basename, which is unchanged (the fake path ends in the same basename).
    const char *fake = ShimFakeExePath();
    if (fake && gRealExe[0] && info->dli_fname && !strcmp(info->dli_fname, gRealExe))
        info->dli_fname = fake;
    return r;
}
// Foundation's chdir doesn't come through the export above (No Man's Sky: changeCurrentDirectoryPath:
// <bundle>/Contents/Resources/GAMEDATA, then opens gpu.cfg relative to it).
static BOOL ShimChangeDir(id self, SEL _cmd, NSString *path) { return chdir(path.fileSystemRepresentation) == 0; }
// Same for existence checks (No Man's Sky tests Contents/Resources/GAMEDATA before changing into it).
static BOOL ShimExistsDir(id self, SEL _cmd, NSString *path, BOOL *isDir) {
    struct stat st;
    if (!path || stat(path.fileSystemRepresentation, &st) != 0) return NO;  // our stat redirects
    if (isDir) *isDir = S_ISDIR(st.st_mode);
    return YES;
}
static BOOL ShimExists(id self, SEL _cmd, NSString *path) { return ShimExistsDir(self, _cmd, path, NULL); }
__attribute__((constructor)) static void HookChangeDir(void) {
    class_replaceMethod(NSFileManager.class, @selector(changeCurrentDirectoryPath:), (IMP)ShimChangeDir, "c@:@");
    class_replaceMethod(NSFileManager.class, @selector(fileExistsAtPath:), (IMP)ShimExists, "c@:@");
    class_replaceMethod(NSFileManager.class, @selector(fileExistsAtPath:isDirectory:), (IMP)ShimExistsDir, "c@:@^c");
}
EXPORT int rename(const char *a, const char *b) {
    REAL(int, "rename", const char *, const char *);
    char b1[PATH_MAX], b2[PATH_MAX]; return real(Redirect(a, b1, sizeof b1), Redirect(b, b2, sizeof b2));
}

// MARK: dlopen / dlopen_preflight interpose implementations (see the table above).
// The real loader is resolved through the real libc, so the shim never re-enters its own
// interposed entry. A NULL or empty path passes through untouched; the redirected path is
// rebuilt in a thread-local buffer so concurrent loads on different threads do not collide.
// The interposed dlopen can also be called by dyld itself while the process is still
// initializing (a dependent library's load-command resolution); Redirect() reads config and
// walks the file system, which is not safe in that window, so during it the path passes
// through untouched. The flag flips at the first post-dyld call, so normal loads are
// redirected as usual.
static int ShimDyldInitDone;
__attribute__((constructor)) static void ShimMarkDyldInitDone(void) { ShimDyldInitDone = 1; }
// Re-entrancy guard: the redirect chain itself loads libraries (RealLibc, dispatch_once, ...),
// so a Redirect() call can land back here. While inside the loader the path is passed through
// untouched instead of recursing.
static _Thread_local int tInLoader;
static void *ShimRealDlopen(const char *path, int flags) {
    // Direct call: dyld interpose does not apply to bindings inside the interposing image
    // itself, so this binds to the real libSystem dlopen (standard __interpose usage).
    return dlopen(path, flags);
}
static int ShimRealDlopenPreflight(const char *path) {
    return dlopen_preflight(path);
}
// Whitelist gate: only paths the redirect chain could rewrite ever enter Redirect().
// Interposing dlopen is global (every image's bindings resolve through these entries), so
// passing every load through the redirect chain changes behaviour for loads the chain knows
// nothing about. Cheap test first: SHIMPathRedirects keys (case-insensitive), UE markers,
// app-parent redirect. Everything else goes straight to the real loader untouched.
static int ShimDlShouldRedirect(const char *path) {
    if (!path || !*path) return 0;
    // Absolute paths are already resolved: the engine hands dlopen() a full path it
    // built from its own (already redirected) root. Rewriting those again double-prefixes
    // them, so only relative / virtual-root paths may enter the redirect chain.
    if (path[0] == '/') return 0;
    ShimConfigLoad();
    if (gShimCfg.appParentRedirect && *gShimCfg.appParentRedirect) {
        const char *slash = strrchr(path, '/');
        if (slash && slash[1]) return 1;   // inside the app folder: AppParentRedirect may rewrite it
    }
    for (size_t i = 0; i < gShimCfg.redirectCount; i++) {
        if (strcasestr(path, gShimCfg.redirects[i].key)) return 1;
    }
    if (strstr(path, "../../../") || strstr(path, "..%2F")) return 1;   // UE packaged-layout markers
    return 0;
}
static void *ShimDlopen(const char *path, int flags);
static int ShimDlopenPreflight(const char *path);

// Diagnostics: log every dlopen/dlopen_preflight entry and outcome while
// <home>/Documents/shim_debug.txt exists (ShimUELog is gated; paths only,
// no sensitive data). Gives a trace for loads that end up failing silently.
static void ShimDlTraceDlopen(const char *path, const char *stage, const char *detail) {
    ShimUELog("SHIM dlopen %s: in=%s %s\n", stage, path ? path : "(null)", detail ? detail : "");
}

// Bundle-internal fallback for a failed redirected dlopen. A redirect may point at a copy
// the loader refuses to load (iOS rejects code-signature-invalid images that live outside
// the signed bundle), while the bundle still carries a copy of the same library that is
// signed and loadable. On failure, retry the basename inside the bundle: Frameworks/ first,
// then the bundle root. The bundle paths are loaded directly, so they never re-enter the
// redirect chain (no recursion); the re-entrancy guard stays up around every attempt.
// The fallback applies to EVERY failed dlopen/dlopen_preflight, not only redirected
// paths: an engine can hand dlopen() a library name or path the redirect chain does
// not know, and a bare failure there leaves a silently missing module. The guard
// still skips the dyld-init and re-entrancy windows, where touching config or the
// file system is not safe; those calls pass through exactly as before.
static void *ShimDlopenFallback(const char *p, int flags) {
    static _Thread_local char buf[PATH_MAX];
    const char *base = strrchr(p, '/');
    base = base ? base + 1 : p;                     // basename: works for any library suffix
    if (!base || !*base) return NULL;
    const char *bundle = ShimBundleDir();
    if (!bundle) return NULL;
    static const char *const subdirs[] = { "Frameworks", NULL };
    for (int i = 0; subdirs[i]; i++) {
        if (snprintf(buf, sizeof buf, "%s/%s/%s", bundle, subdirs[i], base) >= (int)sizeof buf)
            continue;                               // candidate too long: skip, not fatal
        void *r = ShimRealDlopen(buf, flags);
        if (r) {
            ShimDlTraceDlopen(p, "fallback-hit", buf);
            return r;
        }
    }
    if (snprintf(buf, sizeof buf, "%s/%s", bundle, base) < (int)sizeof buf) {
        void *r = ShimRealDlopen(buf, flags);
        if (r) {
            ShimDlTraceDlopen(p, "fallback-hit", buf);
            return r;
        }
    }
    ShimDlTraceDlopen(p, "fallback-miss", "");
    return NULL;                                    // every candidate failed: caller reports NULL
}
static void *ShimDlopen(const char *path, int flags) {
    if (!path || !*path) return ShimRealDlopen(path, flags);
    // dyld-init window: config and file-system access are not safe, pass through.
    if (tInLoader || !ShimDyldInitDone) {
        void *r = ShimRealDlopen(path, flags);
        ShimDlTraceDlopen(path, "pass", r ? "ok" : "fail");
        return r;
    }
    int redirected = ShimDlShouldRedirect(path);
    void *r;
    if (redirected) {
        tInLoader = 1;
        static _Thread_local char buf[PATH_MAX];
        const char *p = Redirect(path, buf, sizeof buf);
        r = ShimRealDlopen(p, flags);
        if (!r) r = ShimDlopenFallback(p, flags);   // redirected load failed: bundle copy
        tInLoader = 0;
    } else {
        // Not redirectable: try the real loader first; on failure retry inside the bundle.
        r = ShimRealDlopen(path, flags);
        if (!r) r = ShimDlopenFallback(path, flags);
    }
    ShimDlTraceDlopen(path, redirected ? "redirected" : "direct", r ? "ok" : "fail");
    return r;
}
// Preflight counterpart of ShimDlopenFallback: same bundle candidates, same order, same
// gate; preflight only answers whether the candidate would load (never loads it).
static int ShimDlopenPreflightFallback(const char *p) {
    static _Thread_local char buf[PATH_MAX];
    const char *base = strrchr(p, '/');
    base = base ? base + 1 : p;
    if (!base || !*base) return 0;
    const char *bundle = ShimBundleDir();
    if (!bundle) return 0;
    static const char *const subdirs[] = { "Frameworks", NULL };
    for (int i = 0; subdirs[i]; i++) {
        if (snprintf(buf, sizeof buf, "%s/%s/%s", bundle, subdirs[i], base) >= (int)sizeof buf)
            continue;
        int r = ShimRealDlopenPreflight(buf);
        if (r) {
            ShimDlTraceDlopen(p, "preflight-fallback-hit", buf);
            return r;
        }
    }
    if (snprintf(buf, sizeof buf, "%s/%s", bundle, base) < (int)sizeof buf) {
        int r = ShimRealDlopenPreflight(buf);
        if (r) {
            ShimDlTraceDlopen(p, "preflight-fallback-hit", buf);
            return r;
        }
    }
    ShimDlTraceDlopen(p, "preflight-fallback-miss", "");
    return 0;
}
static int ShimDlopenPreflight(const char *path) {
    if (!path || !*path) return ShimRealDlopenPreflight(path);
    // dyld-init window: config and file-system access are not safe, pass through.
    if (tInLoader || !ShimDyldInitDone) {
        int r = ShimRealDlopenPreflight(path);
        ShimDlTraceDlopen(path, "pass", r ? "ok" : "fail");
        return r;
    }
    int redirected = ShimDlShouldRedirect(path);
    int r;
    if (redirected) {
        tInLoader = 1;
        static _Thread_local char buf[PATH_MAX];
        const char *p = Redirect(path, buf, sizeof buf);
        r = ShimRealDlopenPreflight(p);
        if (!r) r = ShimDlopenPreflightFallback(p); // preflight failed: bundle copy
        tInLoader = 0;
    } else {
        r = ShimRealDlopenPreflight(path);
        if (!r) r = ShimDlopenPreflightFallback(path);
    }
    ShimDlTraceDlopen(path, redirected ? "redirected" : "direct", r ? "ok" : "fail");
    return r;
}

EXPORT char *shim_realpath(const char *path, char *out) __asm__("_realpath$DARWIN_EXTSN");
char *shim_realpath(const char *path, char *out) {
    REAL(char *, "realpath$DARWIN_EXTSN", const char *, char *); char buf[PATH_MAX]; return real(Redirect(path, buf, sizeof buf), out);
}

// MARK: dlsym interception (Win32-emulation engines resolve libc by name with
// dlsym(RTLD_NEXT, "chdir"/"open"/...); the real libSystem is earlier in the load order
// than the shim, so those calls would bypass the path redirects). The converter stores the
// main executable's _dlsym lazy-pointer offset in Info.plist (SHIMDlsymSlot); at load time
// the slot is rewritten to shim_dlsym, which answers the file functions from this dylib and
// forwards everything else to the real dlsym. Other images are untouched.
EXPORT void *shim_dlsym(void *handle, const char *name);
void *shim_dlsym(void *handle, const char *name) {
    if (name && handle == RTLD_NEXT) {
        static const struct { const char *n; void *f; } tab[] = {
            {"open", (void *)open}, {"fopen", (void *)fopen}, {"stat", (void *)stat},
            {"lstat", (void *)lstat}, {"access", (void *)access}, {"chdir", (void *)chdir},
            {"mkdir", (void *)mkdir}, {"rmdir", (void *)rmdir}, {"unlink", (void *)unlink},
            {"remove", (void *)remove}, {"rename", (void *)rename}, {"readlink", (void *)readlink},
            {"realpath", (void *)shim_realpath}, {"statfs", (void *)statfs},
            {"opendir", (void *)opendir}, {"freopen", (void *)freopen}, {"utimes", (void *)utimes},
        };
        for (size_t i = 0; i < sizeof tab / sizeof tab[0]; i++)
            if (!strcmp(tab[i].n, name)) return tab[i].f;
    }
    static void *(*real)(void *, const char *);
    if (!real) real = RealLibc("dlsym");
    return real(handle, name);
}
__attribute__((constructor))
static void ShimPatchGameDlsym(void) {
    ShimConfigLoad();
    if (!gShimCfg.dlsymSlot || !*gShimCfg.dlsymSlot) return;
    uintptr_t off = (uintptr_t)strtoull(gShimCfg.dlsymSlot, NULL, 0);
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr) return;
    void **slot = (void **)((const char *)hdr + off);
    *slot = (void *)&shim_dlsym;
    char line[256];
    int n = snprintf(line, sizeof line, "SHIM dlsym slot patched: main=%s off=0x%lx\n",
                     _dyld_get_image_name(0), (unsigned long)off);
    if (n > 0) write(2, line, (size_t)n);
}

// MARK: Path hooks beyond open/stat/access. Some games fail during localization setup after the access()
// redirect succeeds: BasicDatabase::Bootstrap then enumerates the schema folders with the
// imported fts_open, which without a hook still names the (moved) Mac bundle layout, so the
// enumeration comes back empty and the localization database has no tables. Engines also touch
// data paths through lstat/statfs/readlink/utimes/freopen; redirect them all. fts_read/fts_close
// /fts_set need no hook -- they only ever see the FTS handle, never a path.
EXPORT FTS *fts_open(char *const *path_argv, int options, int (*compar)(const FTSENT **, const FTSENT **)) {
    REAL(FTS *, "fts_open", char *const *, int, int (*)(const FTSENT **, const FTSENT **));
    if (!path_argv) return real(path_argv, options, compar);
    // A failed allocation below must stay invisible to the caller: the fallback paths restore
    // this value when the real call succeeds; a failed real() call always keeps its own errno.
    int entry_errno = errno;
    size_t n = 0;
    while (path_argv[n]) n++;
    char **new_argv = calloc(n + 1, sizeof(char *));
    if (!new_argv) {                              // no room to redirect: pass the original list
        FTS *f = real(path_argv, options, compar);
        if (f) errno = entry_errno;
        return f;
    }
    for (size_t i = 0; i < n; i++) {
        char buf[PATH_MAX];
        char *copy = strdup(Redirect(path_argv[i], buf, sizeof buf));
        if (!copy) {                              // allocation failed: fall back to the original list
            while (i-- > 0) free(new_argv[i]);
            free(new_argv);
            FTS *f = real(path_argv, options, compar);
            if (f) errno = entry_errno;
            return f;
        }
        new_argv[i] = copy;
    }
    // Darwin/BSD fts copies each path into its FTSENT record at open time and does not keep
    // the caller's array or strings, so release both once real() has returned -- success or
    // NULL alike. The real call's errno survives the frees.
    FTS *f = real(new_argv, options, compar);
    int call_errno = errno;
    for (size_t i = 0; i < n; i++) free(new_argv[i]);
    free(new_argv);
    errno = call_errno;
    return f;
}
EXPORT int lstat(const char *path, struct stat *st) {
    REAL(int, "lstat", const char *, struct stat *); char buf[PATH_MAX];
    int r = real(Redirect(path, buf, sizeof buf), st); LogMissing("lstat", path, r); return r;
}
EXPORT int statfs(const char *path, struct statfs *buf) {
    REAL(int, "statfs", const char *, struct statfs *); char p[PATH_MAX];
    return real(Redirect(path, p, sizeof p), buf);
}
EXPORT ssize_t readlink(const char *path, char *buf, size_t bufsiz) {
    REAL(ssize_t, "readlink", const char *, char *, size_t); char p[PATH_MAX];
    return real(Redirect(path, p, sizeof p), buf, bufsiz);
}
EXPORT int utimes(const char *path, const struct timeval times[2]) {
    REAL(int, "utimes", const char *, const struct timeval *); char p[PATH_MAX];
    return real(Redirect(path, p, sizeof p), times);
}
EXPORT FILE *freopen(const char *path, const char *mode, FILE *stream) {
    REAL(FILE *, "freopen", const char *, const char *, FILE *); char buf[PATH_MAX];
    return real(Redirect(path, buf, sizeof buf), mode, stream);
}

// MARK: Case-sensitivity probe. Mac engines ask whether the filesystem is case-sensitive with
// pathconf(_PC_CASE_SENSITIVE) before loading and refuse to run on a case-sensitive volume; the
// iPad app container's APFS is case-sensitive, so the engine aborts with a "case-sensitive file
// systems" alert. The shim already presents a case-insensitive view of the bundle (Redirect /
// FixCase), so report 1 (case-insensitive) for that name and pass every other name through to
// the real pathconf untouched. Pure C on purpose: pathconf can be called during dyld
// initialization, where Foundation must not run (see the config section above).
#ifndef _PC_CASE_SENSITIVE
#define _PC_CASE_SENSITIVE 11  // iOS SDK sys/unistd.h; fallback if a toolchain hides the define
#endif
EXPORT long pathconf(const char *path, int name) {
    REAL(long, "pathconf", const char *, int);
    if (name == _PC_CASE_SENSITIVE) return 1;  // report case-insensitive
    return real(path, name);
}

// MARK: reported RAM (Info.plist SHIMReportedMemoryGB). Some engines size their address-space
// reservations from RAM; a constrained device may need to report less.
// NSProcessInfo.physicalMemory is handled in RuntimeHooks.
#import <sys/sysctl.h>
uint64_t ShimReportedMemory(void) {
    static uint64_t v = UINT64_MAX;
    if (v == UINT64_MAX) {
        ShimConfigLoad();
        v = (uint64_t)(gShimCfg.reportedMemoryGB * 1073741824.0);
    }
    return v;
}
EXPORT int sysctlbyname(const char *name, void *old, size_t *oldlen, void *newp, size_t newlen) {
    REAL(int, "sysctlbyname", const char *, void *, size_t *, void *, size_t);
    int r = real(name, old, oldlen, newp, newlen);
    if (r == 0 && name && ShimReportedMemory() && (!strcmp(name, "hw.memsize") || !strcmp(name, "hw.physmem"))
        && old && oldlen && *oldlen >= sizeof(uint64_t)) {
        uint64_t realV = *(uint64_t *)old;
        *(uint64_t *)old = ShimReportedMemory();
        SHIMLog(@"SHIM sysctl %s override: reporting %.0f GB (real %.0f GB)", name, ShimReportedMemory() / 1073741824.0, realV / 1073741824.0);
    }
    return r;
}
EXPORT int sysctl(int *mib, u_int n, void *old, size_t *oldlen, void *newp, size_t newlen) {
    REAL(int, "sysctl", int *, u_int, void *, size_t *, void *, size_t);
    int r = real(mib, n, old, oldlen, newp, newlen);
    if (r == 0 && n >= 2 && mib[0] == CTL_HW && mib[1] == HW_MEMSIZE && ShimReportedMemory() && old && oldlen && *oldlen >= 8) {
        uint64_t realV = *(uint64_t *)old;
        *(uint64_t *)old = ShimReportedMemory();
        SHIMLog(@"SHIM sysctl hw.memsize (mib) override: reporting %.0f GB (real %.0f GB)", ShimReportedMemory() / 1073741824.0, realV / 1073741824.0);
    }
    return r;
}

// MARK: Crash handlers
// Games install their own SIGSEGV/SIGBUS handlers, which swallow crashes (no iOS crash report;
// No Man's Sky prints "Caught SIGSEGV" and spins). Log where the fault is, then run theirs.
static struct sigaction gGameAction[NSIG];

static void ShimLogAddr(const char *what, uintptr_t a) {
    Dl_info d = {0};
    char line[400];
    if (dladdr((void *)a, &d) && d.dli_fname) {
        const char *base = strrchr(d.dli_fname, '/');
        snprintf(line, sizeof line, "SHIM FAULT %s 0x%lx = %s+0x%lx (%s)\n", what, (unsigned long)a,
                 base ? base + 1 : d.dli_fname, (unsigned long)(a - (uintptr_t)d.dli_fbase), d.dli_sname ?: "?");
    } else {
        snprintf(line, sizeof line, "SHIM FAULT %s 0x%lx\n", what, (unsigned long)a);
    }
    write(2, line, strlen(line));
}

static void ShimFault(int sig, siginfo_t *si, void *ctx) {
    static int logged;
    if (logged++ < 3) {
        ucontext_t *uc = ctx;
        char line[120];
        snprintf(line, sizeof line, "SHIM FAULT signal %d address 0x%lx\n", sig, (unsigned long)si->si_addr);
        write(2, line, strlen(line));
        ShimLogAddr("pc", (uintptr_t)arm_thread_state64_get_pc(uc->uc_mcontext->__ss));
        ShimLogAddr("lr", (uintptr_t)arm_thread_state64_get_lr(uc->uc_mcontext->__ss));
    }
    struct sigaction *g = &gGameAction[sig];
    if (g->sa_flags & SA_SIGINFO) g->sa_sigaction(sig, si, ctx);
    else if (g->sa_handler != SIG_DFL && g->sa_handler != SIG_IGN) g->sa_handler(sig);
    else signal(sig, SIG_DFL);  // returns and re-faults with the default action
}

EXPORT int sigaction(int sig, const struct sigaction *act, struct sigaction *old) {
    REAL(int, "sigaction", int, const struct sigaction *, struct sigaction *);
    BOOL fault = sig == SIGSEGV || sig == SIGBUS || sig == SIGILL || sig == SIGABRT;
    if (!fault || !act || act->sa_handler == SIG_DFL || act->sa_handler == SIG_IGN) return real(sig, act, old);
    struct sigaction prev = gGameAction[sig], mine = *act;
    mine.sa_sigaction = ShimFault;
    mine.sa_flags |= SA_SIGINFO;
    int r = real(sig, &mine, old);
    if (r == 0) {
        if (old && old->sa_sigaction == ShimFault) *old = prev;
        gGameAction[sig] = *act;
    }
    return r;
}

EXPORT void (*signal(int sig, void (*h)(int)))(int) {
    struct sigaction act = {0}, old = {0};
    act.sa_handler = h;
    sigemptyset(&act.sa_mask);
    return sigaction(sig, &act, &old) == 0 ? old.sa_handler : SIG_ERR;
}

// MARK: Default crash reporting
// Games often install their own SIGSEGV/SIGBUS handlers (the shim's sigaction hook above
// wraps them as ShimFault and still lets the fault through). When NO handler is installed,
// the signal falls through to SIG_DFL silently — the only trace is the system .ips report.
// The constructor below installs a last-resort handler for the six fatal signals: it prints
// a shim crash line (signal, si_addr, pc/lr, up to 32 dladdr-symbolised frames) to stderr,
// appends the same report to Documents/shim_crash.log inside the app container, then restores
// SIG_DFL and re-raises so iOS still writes its .ips report. A crash is never swallowed and
// the normal execution path is unchanged: the handler is async-signal-safe (write(2), no
// malloc/locks), runs on its own signal stack, and does nothing until a fault actually hits.
static int gShimCrashSig[NSIG];   // 1 where the shim installed the default handler

static const char *ShimSigName(int sig) {
    switch (sig) {
    case SIGSEGV: return "SIGSEGV";
    case SIGBUS: return "SIGBUS";
    case SIGABRT: return "SIGABRT";
    case SIGILL: return "SIGILL";
    case SIGFPE: return "SIGFPE";
    case SIGTRAP: return "SIGTRAP";
    default: return "SIG?";
    }
}

// Report destination: <app container>/Documents/shim_crash.log (fixed name, append).
// Resolved lazily at first crash — no filesystem touch during normal operation.
// HOME is read through the real libc (getenv) so the shim's Redirect never runs
// inside the handler; NSHomeDirectory() == getenv("HOME") on iOS.
static void ShimCrashReportPath(char *out, size_t cap) {
    const char *(*realGetenv)(const char *) = RealLibc("getenv");
    const char *home = realGetenv ? realGetenv("HOME") : NULL;
    if (home && home[0]) {
        snprintf(out, cap, "%s/Documents/shim_crash.log", home);
        return;
    }
    strlcpy(out, "Documents/shim_crash.log", cap);
}

static void ShimCrashEmit(const char *line) {
    int (*realWrite)(int, const void *, size_t) = RealLibc("write");
    int (*realOpen)(const char *, int, ...) = RealLibc("open");
    int (*realClose)(int) = RealLibc("close");
    if (!realWrite) return;
    size_t len = strlen(line);
    if (len > 0) {
        if (len > 4096) len = 4096;
        realWrite(2, line, len);
    }
    if (!realOpen || !realClose) return;
    char path[PATH_MAX];
    ShimCrashReportPath(path, sizeof path);
    int fd = realOpen(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    realWrite(fd, line, len);
    realClose(fd);
}

// One dladdr-symbolised frame line (module basename + relative offset + symbol).
static int ShimCrashFrameLine(char *buf, size_t cap, int idx, uintptr_t a) {
    Dl_info d = {0};
    int (*realDladdr)(const void *, Dl_info *) = RealLibc("dladdr");
    if (!realDladdr || !realDladdr((void *)a, &d) || !d.dli_fname) {
        return snprintf(buf, cap, "  #%d 0x%lx\n", idx, (unsigned long)a);
    }
    const char *base = strrchr(d.dli_fname, '/');
    base = base ? base + 1 : d.dli_fname;
    return snprintf(buf, cap, "  #%d %s+0x%lx (%s)\n", idx, base,
                   (unsigned long)(a - (uintptr_t)d.dli_fbase), d.dli_sname ?: "?");
}

static void ShimDefaultCrash(int sig, siginfo_t *si, void *ctx) {
    static char inHandler;   // crash inside the crash handler: stop, let the kernel act
    if (inHandler++) return;
    ucontext_t *uc = ctx;
    char line[512];
    uintptr_t pc = (uintptr_t)arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
    uintptr_t lr = (uintptr_t)arm_thread_state64_get_lr(uc->uc_mcontext->__ss);
    int tid = (int)pthread_mach_thread_np(pthread_self());
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    snprintf(line, sizeof line, "SHIM CRASH signal %d (%s) si_addr=0x%lx tid=%d time=%lld.%03ld pc=0x%lx lr=0x%lx\n",
             sig, ShimSigName(sig), (unsigned long)si->si_addr, tid,
             (long long)ts.tv_sec, ts.tv_nsec / 1000000, (unsigned long)pc, (unsigned long)lr);
    ShimCrashEmit(line);
    // Up to 32 frames: the faulting pc/lr, then the frame-pointer chain
    // (frame-pointer walking is async-signal-safe on arm64; backtrace(3) is
    // not guaranteed to be and is deliberately not used here). Each frame
    // record is [saved-lr, saved-fp, ...]: the link register of frame i is
    // *fp, the next frame's fp is fp[1].
    // dladdr is called through the real libc pointer so the shim's own dladdr
    // override (fake exe path) is bypassed.
    uintptr_t frames[32];
    int n = 0;
    frames[n++] = pc;
    frames[n++] = lr;
    uintptr_t fp = (uintptr_t)uc->uc_mcontext->__ss.__fp;
    uintptr_t sp = (uintptr_t)uc->uc_mcontext->__ss.__sp;
    while (n < 32 && fp > sp && fp < (uintptr_t)-4096) {
        uintptr_t *chain = (uintptr_t *)fp;
        uintptr_t nextLink = chain[0];
        uintptr_t nextFp = chain[1];
        if (!nextLink) break;
        frames[n++] = nextLink;
        if (nextFp <= fp || nextFp > sp) break;   // sanity: chain must move up-stack
        fp = nextFp;
    }
    for (int i = 0; i < n; i++) {
        char fl[256];
        ShimCrashFrameLine(fl, sizeof fl, i, frames[i]);
        ShimCrashEmit(fl);
    }
    // Never swallow the crash: restore the default action so the kernel's
    // default disposition (core/terminating .ips report) runs when the signal
    // is re-raised — the handler must not stay installed, or the re-raise
    // would re-enter us and exit silently.
    struct sigaction dfl = {0};
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    int (*realSigaction)(int, const struct sigaction *, struct sigaction *) = RealLibc("sigaction");
    if (realSigaction) realSigaction(sig, &dfl, NULL);
    raise(sig);
}

__attribute__((constructor)) static void ShimInstallDefaultCrashHandlers(void) {
    // Own signal stack so a stack-overflow SIGSEGV still reaches the handler.
    // malloc in a constructor is fine (dyld has finished rebase/bind by then);
    // the pointer lives for the process lifetime.
    static char altStack[SIGSTKSZ];
    stack_t alt = {0};
    alt.ss_size = sizeof altStack;
    alt.ss_sp = altStack;
    sigaltstack(&alt, NULL);   // failure is non-fatal: the handler still runs on the fault stack
    const int sigs[] = {SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP};
    for (size_t i = 0; i < sizeof sigs / sizeof sigs[0]; i++) {
        int sig = sigs[i];
        struct sigaction act = {0};
        act.sa_sigaction = ShimDefaultCrash;
        act.sa_flags = SA_SIGINFO | SA_ONSTACK;
        sigemptyset(&act.sa_mask);
        struct sigaction prev = {0};
        if (sigaction(sig, &act, &prev) == 0 && prev.sa_handler == SIG_DFL) gShimCrashSig[sig] = 1;
    }
}

