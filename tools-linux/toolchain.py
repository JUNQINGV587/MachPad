"""Toolchain discovery for the Linux port (no macOS host tools required).

Environment overrides (all optional):
  DARWIN_ARTIFACTBUNDLE  directory with toolset/ and Developer/Platforms/...
  IPHONE_SDK / MACOS_SDK explicit SDK directories
  SWIFT_BIN              directory containing clang / llvm-nm
  CLANG / LLVM_NM / LD64_LLD  explicit tool paths

Importing this module never fails on a machine without the SDKs or the Swift
toolchain: the constants below fall back to the default paths they would have
(convert_app's preflight reports a missing toolchain, and main()'s early check
turns a missing iOS SDK into one clear error naming IPHONE_SDK). Callers that
must fail hard on a missing SDK use require_sdk().
"""
import glob
import os
import shutil

HOME = os.path.expanduser("~")
ART = os.environ.get("DARWIN_ARTIFACTBUNDLE") or os.path.join(
    HOME, ".swiftpm", "swift-sdks", "darwin.artifactbundle")


def _sdk_base(platform):
    return os.path.join(ART, "Developer", "Platforms", platform + ".platform",
                        "Developer", "SDKs")


def _sdk(platform, env):
    value = os.environ.get(env)
    if value:
        return value
    base = _sdk_base(platform)
    exact = os.path.join(base, platform + ".sdk")
    if os.path.isdir(exact):
        return exact
    candidates = sorted(glob.glob(os.path.join(base, platform + "*.sdk")))
    if candidates:
        return candidates[-1]
    raise RuntimeError("no %s SDK under %s (set %s)" % (platform, base, env))


def require_sdk(platform, env):
    """Strict SDK lookup: the SDK directory, or RuntimeError whose message
    names the env var to set (for callers where a missing SDK must stop it)."""
    return _sdk(platform, env)


def _sdk_or_default(platform, env):
    """_sdk, but returning the default expected path instead of raising when
    nothing is found, so importing this module (and gap.py's / objc_classes'
    `from toolchain import ...`) never fails on a machine without the SDK."""
    try:
        return _sdk(platform, env)
    except RuntimeError:
        return os.path.join(_sdk_base(platform), platform + ".sdk")


IPHONE_SDK = _sdk_or_default("iPhoneOS", "IPHONE_SDK")
MACOS_SDK = _sdk_or_default("MacOSX", "MACOS_SDK")


def _swift_bin(strict=True):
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
    if strict:
        raise RuntimeError("Swift toolchain not found (set SWIFT_BIN)")
    return candidates[0]  # reported as missing by callers that check isfile(CLANG)


SWIFT_BIN = _swift_bin(strict=False)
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
