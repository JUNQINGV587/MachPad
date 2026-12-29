"""Toolchain discovery for the Linux port (no macOS host tools required).

Environment overrides (all optional):
  DARWIN_ARTIFACTBUNDLE  directory with toolset/ and Developer/Platforms/...
  IPHONE_SDK / MACOS_SDK explicit SDK directories
  SWIFT_BIN              directory containing clang / llvm-nm
  CLANG / LLVM_NM / LD64_LLD  explicit tool paths
"""
import glob
import os
import shutil

HOME = os.path.expanduser("~")
ART = os.environ.get("DARWIN_ARTIFACTBUNDLE") or os.path.join(
    HOME, ".swiftpm", "swift-sdks", "darwin.artifactbundle")


def _sdk(platform, env):
    value = os.environ.get(env)
    if value:
        return value
    base = os.path.join(ART, "Developer", "Platforms", platform + ".platform",
                        "Developer", "SDKs")
    exact = os.path.join(base, platform + ".sdk")
    if os.path.isdir(exact):
        return exact
    candidates = sorted(glob.glob(os.path.join(base, platform + "*.sdk")))
    if candidates:
        return candidates[-1]
    raise RuntimeError("no %s SDK under %s (set %s)" % (platform, base, env))


IPHONE_SDK = _sdk("iPhoneOS", "IPHONE_SDK")
MACOS_SDK = _sdk("MacOSX", "MACOS_SDK")


def _swift_bin():
    value = os.environ.get("SWIFT_BIN")
    if value:
        return value
    candidates = [
        os.path.join(HOME, "ipad-poc", "toolchain", "swift-6.4.3", "usr", "bin"),
        "/opt/swift-6.4.3/usr/bin",
    ]
    which = shutil.which("swift")
    if which:
        candidates.insert(0, os.path.dirname(which))
    for cand in candidates:
        if os.path.exists(os.path.join(cand, "clang")):
            return cand
    raise RuntimeError("Swift toolchain not found (set SWIFT_BIN)")


SWIFT_BIN = _swift_bin()
CLANG = os.environ.get("CLANG") or os.path.join(SWIFT_BIN, "clang")
LLVM_NM = os.environ.get("LLVM_NM") or os.path.join(SWIFT_BIN, "llvm-nm")
LD64_LLD = os.environ.get("LD64_LLD") or os.path.join(ART, "toolset", "bin", "ld64.lld")

# The Swift Linux toolchain's own ld64.lld cannot read Xcode 27 SDK .tbd files
# (they contain arm64e.x1-ios targets); the artifact bundle ships a patched
# ld64.lld which handles them.
IOS_LINK = [
    "-fuse-ld=" + LD64_LLD,
    "-Wl,-arch,arm64",
    "-Wl,-platform_version,ios,17.0,27.1",
]
MAC_LINK = [
    "-fuse-ld=" + LD64_LLD,
    "-Wl,-arch,arm64",
    "-Wl,-platform_version,macos,14.0,27.3",
]
