// Minimal compiler-rt availability builtins for the Linux port.
//
// The Swift Linux toolchain ships no Darwin compiler-rt, so clang's lowering of
// @available(...) references ___isPlatformVersionAtLeast, which normally comes
// from libclang_rt.ios.a.  We read the real OS version with sysctl instead.
#include <stdio.h>
#include <sys/sysctl.h>

static int shim_os_version(int *major, int *minor, int *patch) {
    static int ready = 0;
    static int cur_major = 0, cur_minor = 0, cur_patch = 0;
    if (!ready) {
        char buf[64] = {0};
        size_t len = sizeof(buf);
        if (sysctlbyname("kern.osproductversion", buf, &len, NULL, 0) == 0) {
            sscanf(buf, "%d.%d.%d", &cur_major, &cur_minor, &cur_patch);
        }
        if (!cur_major) {
            char v[64] = {0};
            size_t vl = sizeof(v);
            if (sysctlbyname("kern.osrelease", v, &vl, NULL, 0) == 0) {
                sscanf(v, "%d", &cur_major);
            }
        }
        ready = 1;
    }
    *major = cur_major;
    *minor = cur_minor;
    *patch = cur_patch;
    return cur_major;
}

int __isPlatformVersionAtLeast(int platform, int major, int minor, int patch) {
    (void)platform;
    int cmaj, cmin, cpatch;
    if (!shim_os_version(&cmaj, &cmin, &cpatch)) {
        return 1; // unknown OS version: assume "new enough"
    }
    if (cmaj != major) return cmaj > major;
    if (cmin != minor) return cmin > minor;
    return cpatch >= patch;
}

int __isOSVersionAtLeast(int major, int minor, int patch) {
    return __isPlatformVersionAtLeast(2, major, minor, patch);
}
