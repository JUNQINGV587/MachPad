# MachPad

> Run native Apple-silicon macOS apps on iPad — converted from Linux, with no Mac.

MachPad is a community fork of [zorrobyte/macos-on-ios-public](https://github.com/zorrobyte/macos-on-ios-public) (MIT) that moves the conversion toolchain off macOS. It retags arm64 macOS binaries as iOS, generates UIKit-backed shims for AppKit/Foundation, packages an unsigned IPA, and lets [xtool](https://github.com/xtool-org/xtool) sign and install it with a free Apple ID.

**Status (2026-12-29):** the no-Mac path is proven end-to-end on an iPad Pro 13" M5 (iPadOS 27.4) from a Linux host and a Bazzite handheld. Verified: HelloUIKit (UIKit + Scene lifecycle), an AppKit+Metal probe, a small Cocoa app converted by `tools-linux/convert_app.py`, and a full-size commercial app (own arm64 macOS copy, converted by the Linux toolchain, signed with xtool and installed with `pymobiledevice3 apps install --streaming`). Details in `docs/LINUX.md`.

| AppKit + Metal probe | Converted Cocoa app | HelloUIKit |
| --- | --- | --- |
| ![probe](docs/images/probe-metal.png) | ![mini](docs/images/mini-appkit.png) | ![hello](docs/images/hello-uikit.png) |

## What MachPad adds over upstream

- **`tools-linux/`** — the conversion pipeline without any macOS-only tool (no `vtool`/`otool`/`install_name_tool`/`codesign`/`xcrun`). It uses [LIEF](https://lief.re/) and Python to retag Mach-Os, rewrite load commands and read imports; reads the iPhoneOS SDK `.tbd` files for gap analysis; derives ObjC superclasses from the MacOSX SDK headers; and compiles shims with clang 21 + the Xcode SDK installed by xtool. Signing is delegated to `xtool install`.
- **`docs/LINUX.md`** (English) / **`docs/LINUX.zh.md`** (中文) — toolchain setup, conversion steps, and everything that bit us.
- **`examples/`** — the three validated apps: `hello-uikit` (UIKit + Scene lifecycle), `mini-appkit` (converted with `tools-linux/convert_app.py`), `probe-linux` (AppKit shim + CAMetalLayer + runtime-compiled Metal shader, built by a script that runs on Linux).
- Rebuilt upstream fixes that are still needed on Linux: Linux-compatible `gap.py`/`macho.py`, iOS 27 `UIScene` manifest handling, and a `compat.c` for `__isPlatformVersionAtLeast`/`__isOSVersionAtLeast`.

## Requirements

- A Linux host (x86_64) with clang 21 / Swift 6.4 toolchain, `usbmuxd` + libimobiledevice, Python 3.11+, and a USB connection to the iPad.
- [xtool](https://github.com/xtool-org/xtool) 1.26+ and the Xcode 27.x `Xcode.xip` (free Apple ID is enough to download it) to produce the iOS/macOS SDKs; see [docs/LINUX.md](docs/LINUX.md).
- An iPad running iPadOS 17+ in Developer Mode, trusted for this host, with the DDI mounted (`pymobiledevice3 mounter auto-mount`).
- `pymobiledevice3` for launching/screenshots/logs (xtool's `launch` does not work on Linux).
- An app you legally own; MachPad never ships game files or bypasses DRM.

## Quick start

```bash
# 1. Convert a macOS arm64 app to an unsigned iOS IPA (see docs/LINUX.md for env vars)
python3 tools-linux/convert_app.py /path/My.app out/My-ios.app com.example.my --ipa

# 2. Sign + install with xtool (free Apple ID: 3 apps max, 7-day profiles)
yes yes | timeout 150 xtool install --udid <UDID> --usb out/My-ios.app.ipa

# 3. Launch and capture a screenshot (xtool rewritten bundle id: XTL-<TEAM>.<bundle>)
pymobiledevice3 developer dvt launch 'XTL-<TEAM>.com.example.my'
pymobiledevice3 developer dvt screenshot shot.png
```

Or build and install the probe with no Mac at all:

```bash
SWIFT_ROOT=$HOME/toolchain/swift-6.4.3 \
DARWIN_ARTIFACTBUNDLE=$HOME/.swiftpm/swift-sdks/darwin.artifactbundle \
bash examples/probe-linux/build.sh
```

## Repository layout

| Path | What |
| --- | --- |
| `tools-linux/` | Linux port of the converter (`convert_app.py`, `gap.py`, `macho.py`, `objc_classes.py`, `toolchain.py`, `shim/`) |
| `examples/` | hello-uikit, mini-appkit, probe-linux (sources + Linux build script) |
| `docs/` | Linux toolchain guide (EN / 中文) and screenshots |
| `probe/`, `shim/`, `tools/` | Upstream Mac-side probe, shims and tooling (kept for reference) |
| `games/` | Upstream game notes; your game files live here untracked |

## Known limits

- A real game must be an arm64 macOS build of a copy you own; 32-bit/Intel-only, Mono/JIT, and DRM/store-client checks remain out of scope.
- Free Apple ID profiles only get free entitlements; `com.apple.developer.kernel.increased-memory-limit` / extended address space need a paid team (or pre-signed entitlements).
- AppKit shim gaps: root view is black by default and many controls (e.g. `NSButton`, `NSTextField`) are stubs — self-drawn layers work, and games that render themselves are the target.
- `xtool install` can hang after `[Installing] 100%` when replacing a running app; uninstall first and wrap it in `timeout`.
- On Linux `xtool launch` fails (no DDI support); use `pymobiledevice3 developer dvt`.
- Using the Xcode SDKs outside macOS/Apple hardware is a grey area under Apple's license terms. Use your own devices and copies only; don't redistribute IPAs.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Public content (docs, code, commits, issues, PRs) must stay app-agnostic: keep app-specific names, notes, logs, screenshots and archives out of the repository, and make sure the tree builds from a clean clone.

## Credits & license

MIT. Upstream: [zorrobyte/macos-on-ios-public](https://github.com/zorrobyte/macos-on-ios-public), Copyright (c) 2026 Ross Fisher (commit `c2562a33`, preserved in this repository's history). MachPad is not affiliated with or endorsed by Apple, Valve, CD PROJEKT or Sony.
