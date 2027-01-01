# Examples

The apps that validated MachPad on an iPad Pro 13" M5 (iPadOS 27.4) from Linux, no Mac.
Paths assume the toolchain layout in [`../docs/LINUX.md`](../docs/LINUX.md):

```bash
SWIFT=~/toolchain/swift-6.4.3/usr/bin/clang
BUNDLE=~/.swiftpm/swift-sdks/darwin.artifactbundle
LD=$BUNDLE/toolset/bin/ld64.lld
IOS_SDK=$BUNDLE/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk
MACOS_SDK=$BUNDLE/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
```

## hello-uikit — minimal UIKit app (UIScene required on iOS 27)

`main.m` uses a `SceneDelegate` + `UIApplicationSceneManifest`; the old window-only AppDelegate crashes on iPadOS 27.

```bash
cd examples/hello-uikit
mkdir -p Payload/HelloUIKit.app
$SWIFT -target arm64-apple-ios17.0 -isysroot "$IOS_SDK" -fobjc-arc \
  -framework UIKit -framework Foundation \
  main.m -o Payload/HelloUIKit.app/HelloUIKit \
  -fuse-ld="$LD" -Wl,-arch,arm64 -Wl,-platform_version,ios,17.0,27.3
cp Info.plist Payload/HelloUIKit.app/Info.plist
printf 'APPL????' > Payload/HelloUIKit.app/PkgInfo
python3 - <<'PY'
import os, zipfile
with zipfile.ZipFile("HelloUIKit.ipa", "w", zipfile.ZIP_DEFLATED) as z:
    for root, _, files in os.walk("Payload"):
        for f in files:
            p = os.path.join(root, f)
            z.write(p, p)
PY
```

This produces a blue screen with white "Hello UIKit". Its bundle id is `local.hellouikit`
(xtool installs it as `XTL-<TEAM>.local.hellouikit`). It needs no shim and no JIT.

## mini-appkit — a small Cocoa app run through the Linux converter

This is the reference check for `tools-linux/convert_app.py`: an AppKit window with a
`CATextLayer` (the shim's `NSButton`/`NSTextField` are stubs, so we draw with layers).

```bash
cd examples/mini-appkit
python3 mkplist.py                      # writes Mini.app/Contents/Info.plist
mkdir -p Mini.app/Contents/MacOS
$SWIFT -target arm64-apple-macosx14.0 -isysroot "$MACOS_SDK" -fobjc-arc \
  -framework Cocoa -framework QuartzCore -framework CoreGraphics \
  mini.m -o Mini.app/Contents/MacOS/Mini \
  -fuse-ld="$LD" -Wl,-arch,arm64 -Wl,-platform_version,macos,14.0,27.3 \
  -Wl,-rpath,@executable_path/Frameworks
python3 ../../tools-linux/convert_app.py Mini.app out/Mini-ios.app com.example.mini --ipa
```

The converter generates `libShim_Cocoa.dylib`, `libShim_AppKit.dylib` and `libShim_libSystem.dylib`,
rewrites the load commands and produces `out/Mini-ios.app.ipa`.

## probe-linux — AppKit + Metal probe built with a Linux script

Self-contained: builds the AppKit/Cocoa shims, the macOS probe (compiled against the macOS SDK on
Linux), retags it with `macho_patch.py`, and packages the IPA. It does **not** use the converter.

```bash
cd examples/probe-linux
SWIFT_ROOT=~/toolchain/swift-6.4.3 \
DARWIN_ARTIFACTBUNDLE=~/.swiftpm/swift-sdks/darwin.artifactbundle \
bash build.sh                            # -> out/MacProbe-unsigned.ipa
```

The probe compiles its Metal shader at runtime with `newLibraryWithSource:` because the slim SDK has
no Metal compiler. Expected syslog: `PROBE device OK queue OK layer OK`, `PROBE runtime shader OK`,
`PROBE pipeline OK`, `PROBE window shown OK`; the screen shows a gradient triangle on pink.

## metal4-pilot — native Metal 4 compilation-stage pilot

A native UIKit app (no shims) for iOS 26+ that exercises the Metal 4 command model's
compilation API and falls back to a Metal 3 triangle for regression:

- `MTL4Compiler` + `MTL4LibraryDescriptor` runtime MSL compilation (no offline Metal compiler)
- asynchronous `MTL4CompilerTask` completion handlers
- unspecialized (flexible) render pipeline state, specialized at runtime
- logical-to-physical color-attachment mapping, verified by texture readback
- `MTL4PipelineDataSetSerializer` archive flushed to `Documents/` and reused on the next launch
- classic Metal 3 offscreen triangle render + readback (PASS/FAIL from pixels)

```bash
cd examples/metal4-pilot
SWIFT_ROOT=~/toolchain/swift-6.4.3 \
DARWIN_ARTIFACTBUNDLE=~/.swiftpm/swift-sdks/darwin.artifactbundle \
bash build.sh                            # -> out/MachPad-unsigned.ipa
```

Requires a device that reports `MTLGPUFamilyMetal4`; syslog lines are prefixed
`METAL4PILOT` and the app logs `FAIL metal4_not_supported` when the device has no Metal 4
family. `BUNDLE_ID` overrides the default `com.machpad.app`.

## Install & launch

```bash
yes yes | timeout 150 xtool install --udid <UDID> --usb <path>.ipa
P=~/ipad-poc/pmd3/bin/pymobiledevice3
$P developer dvt launch 'XTL-<TEAM>.<bundle-id>'
$P developer dvt screenshot shot.png
```

Free Apple IDs: at most 3 sideloaded apps per device and 7-day profiles — uninstall an old test app first
(`xtool uninstall --udid <UDID> --usb <bundle-id>`). `xtool install` hangs after `[Installing] 100%` when
replacing a running app; `timeout` handles it. `xtool launch` does not work on Linux.
