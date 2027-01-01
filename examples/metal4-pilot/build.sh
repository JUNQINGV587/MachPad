#!/usr/bin/env bash
# Build the native Metal 4 compilation-stage pilot app for iPadOS on a Linux host.
#
# Needs a Swift toolchain (clang), the Xcode SDK bundle produced by
# `xtool sdk install`, and python3. Override the paths below with env vars if
# your layout differs (see docs/LINUX.md).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SWIFT_ROOT=${SWIFT_ROOT:-$HOME/toolchain/swift-6.4.3}
BUNDLE=${DARWIN_ARTIFACTBUNDLE:-$HOME/.swiftpm/swift-sdks/darwin.artifactbundle}
CLANG=${CLANG:-$SWIFT_ROOT/usr/bin/clang}
LD64_LLD=${LD64_LLD:-$BUNDLE/toolset/bin/ld64.lld}
IOS_SDK=${IOS_SDK:-$BUNDLE/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk}
OUT=${OUT:-$HERE/out}
BUNDLE_ID=${BUNDLE_ID:-com.machpad.app}
APP_NAME=MachPad

# The Metal 4 compilation API is iOS 26+; the host toolchain target is ios26.0.
IOS_MIN=26.0
IOS_SDK_VERSION=27.3

for f in "$CLANG" "$LD64_LLD" "$IOS_SDK"; do
  [ -e "$f" ] || { echo "missing: $f (see docs/LINUX.md)" >&2; exit 1; }
done

rm -rf "$OUT"
APP=$OUT/$APP_NAME.app
mkdir -p "$APP"

echo "== build $APP_NAME (iOS, native, no shim) =="
"$CLANG" -target "arm64-apple-ios$IOS_MIN" -isysroot "$IOS_SDK" -fobjc-arc \
  -framework UIKit -framework QuartzCore -framework Metal -framework Foundation \
  "$HERE/main.m" -o "$APP/$APP_NAME" \
  -fuse-ld="$LD64_LLD" -Wl,-arch,arm64 -Wl,-platform_version,ios,$IOS_MIN,$IOS_SDK_VERSION

python3 - "$HERE/Info.plist" "$APP/Info.plist" "$BUNDLE_ID" <<'PY'
import plistlib, sys
src, dst, bid = sys.argv[1:4]
with open(src, 'rb') as f:
    pl = plistlib.load(f)
pl['CFBundleIdentifier'] = bid
with open(dst, 'wb') as f:
    plistlib.dump(pl, f, fmt=plistlib.FMT_XML)
PY
printf 'APPL????' > "$APP/PkgInfo"

rm -rf "$OUT/Payload"
mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
python3 - "$OUT" <<'PY'
import os, sys, zipfile
out = sys.argv[1]
ipa = os.path.join(out, "MachPad-unsigned.ipa")
payload = os.path.join(out, "Payload")
with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED) as z:
    for root, _, files in os.walk(payload):
        for f in files:
            p = os.path.join(root, f)
            z.write(p, os.path.relpath(p, out))
print("IPA:", ipa)
PY

echo BUILD_DONE