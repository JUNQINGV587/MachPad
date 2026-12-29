#!/usr/bin/env bash
# Build the AppKit + Metal probe for iPadOS on a Linux host (no Mac required).
#
# Needs a Swift toolchain (clang), the Xcode SDK bundle produced by
# `xtool sdk install`, and python3. Override the paths below with env vars if
# your layout differs (see docs/LINUX.md).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)

SWIFT_ROOT=${SWIFT_ROOT:-$HOME/toolchain/swift-6.4.3}
BUNDLE=${DARWIN_ARTIFACTBUNDLE:-$HOME/.swiftpm/swift-sdks/darwin.artifactbundle}
CLANG=${CLANG:-$SWIFT_ROOT/usr/bin/clang}
LD64_LLD=${LD64_LLD:-$BUNDLE/toolset/bin/ld64.lld}
IOS_SDK=${IOS_SDK:-$BUNDLE/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk}
MACOS_SDK=${MACOS_SDK:-$BUNDLE/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk}
OUT=${OUT:-$HERE/out}
BUNDLE_ID=${BUNDLE_ID:-com.example.macprobe}

IOS_MIN=17.0
IOS_SDK_VERSION=27.3
MACOS_MIN=14.0

for f in "$CLANG" "$LD64_LLD" "$IOS_SDK" "$MACOS_SDK"; do
  [ -e "$f" ] || { echo "missing: $f (see docs/LINUX.md)" >&2; exit 1; }
done

rm -rf "$OUT"
mkdir -p "$OUT/AppKitShim.framework" "$OUT/CocoaShim.framework"

echo "== build AppKitShim (iOS) =="
"$CLANG" -target "arm64-apple-ios$IOS_MIN" -isysroot "$IOS_SDK" -fobjc-arc -dynamiclib \
  -install_name @rpath/AppKitShim.framework/AppKitShim \
  -framework UIKit -framework QuartzCore -framework CoreGraphics -framework Foundation -framework GameController \
  "$REPO/shim/overrides/AppKit.m" -o "$OUT/AppKitShim.framework/AppKitShim" \
  -fuse-ld="$LD64_LLD" -Wl,-arch,arm64 -Wl,-platform_version,ios,$IOS_MIN,$IOS_SDK_VERSION

cat > "$OUT/AppKitShim.framework/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>AppKitShim</string>
<key>CFBundleIdentifier</key><string>${BUNDLE_ID}.appkitshim</string>
<key>CFBundleName</key><string>AppKitShim</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>17.0</string>
</dict></plist>
PLIST

echo "== build CocoaShim (iOS, reexports AppKitShim) =="
: > "$OUT/empty.c"
"$CLANG" -target "arm64-apple-ios$IOS_MIN" -isysroot "$IOS_SDK" -dynamiclib \
  -install_name @rpath/CocoaShim.framework/CocoaShim \
  -Wl,-reexport_library,"$OUT/AppKitShim.framework/AppKitShim" \
  "$OUT/empty.c" -o "$OUT/CocoaShim.framework/CocoaShim" \
  -fuse-ld="$LD64_LLD" -Wl,-arch,arm64 -Wl,-platform_version,ios,$IOS_MIN,$IOS_SDK_VERSION

cat > "$OUT/CocoaShim.framework/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CocoaShim</string>
<key>CFBundleIdentifier</key><string>${BUNDLE_ID}.cocoashim</string>
<key>CFBundleName</key><string>CocoaShim</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>17.0</string>
</dict></plist>
PLIST

echo "== build MacProbe (macOS arm64) =="
"$CLANG" -target "arm64-apple-macosx$MACOS_MIN" -isysroot "$MACOS_SDK" -fobjc-arc \
  -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore \
  "$HERE/main.m" -o "$OUT/MacProbe" \
  -fuse-ld="$LD64_LLD" -Wl,-arch,arm64 -Wl,-platform_version,macos,$MACOS_MIN,$IOS_SDK_VERSION

echo "== patch MacProbe (macOS -> iOS, dylib paths) =="
python3 "$HERE/macho_patch.py" "$OUT/MacProbe"

echo "== bundle =="
APP=$OUT/MacProbe-ios.app
mkdir -p "$APP/Frameworks"
cp "$OUT/MacProbe" "$APP/MacProbe"
cp -R "$OUT/AppKitShim.framework" "$OUT/CocoaShim.framework" "$APP/Frameworks/"
sed "s/BID/${BUNDLE_ID}/g" "$HERE/Info-ios.plist" > "$APP/Info.plist"

rm -rf "$OUT/Payload"
mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
python3 - "$OUT" <<'PY'
import os, sys, zipfile
out = sys.argv[1]
ipa = os.path.join(out, "MacProbe-unsigned.ipa")
payload = os.path.join(out, "Payload")
with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED) as z:
    for root, _, files in os.walk(payload):
        for f in files:
            p = os.path.join(root, f)
            z.write(p, os.path.relpath(p, out))
print("IPA:", ipa)
PY

echo BUILD_DONE
