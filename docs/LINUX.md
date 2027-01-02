# Linux toolchain — macOS arm64 apps on iPad without a Mac

Status: **PoC validated** (2026-12-22) on an iPad Pro 13" M5 (iPadOS 27.4) driven from Linux.
Verified: HelloUIKit (UIKit + Scene lifecycle), an AppKit+Metal probe, a small Cocoa app converted by
`tools-linux/convert_app.py`, and a full-size commercial app (own arm64 macOS copy, converted by the
Linux toolchain, signed with xtool and installed with `pymobiledevice3 apps install --streaming`).

## 1. Host prerequisites

- Linux x86_64 with enough disk (toolchains + SDK ≈ 8–10 GB; apps/games need much more).
- **Swift 6.4.x toolchain** (provides clang 21 and `llvm-nm`, `llvm-objdump`, …). Download the tarball from
  <https://www.swift.org/install/linux/>, extract to `~/toolchain/swift-6.4.3`, add `usr/bin` to `PATH` (or set `SWIFT_BIN`).
  There is no `llvm-lipo`, `otool`, `install_name_tool`, `vtool` or `dyld_info` — MachPad replaces them with Python + LIEF.
- **usbmuxd + libimobiledevice tools** (`idevicepair`, `ideviceinfo`, `idevicesyslog`, …).
  Debian: `apt install usbmuxd libimobiledevice-utils`; Fedora/Bazzite: `dnf install usbmuxd libimobiledevice-utils`.
  (Debian's usbmuxd is USB-only; see §7.)
- **Python 3.11+** and a venv:
  ```bash
  python3 -m venv ~/ipad-poc/pmd3
  ~/ipad-poc/pmd3/bin/pip install pymobiledevice3 lief
  ```
  (validated with pymobiledevice3 11.81.0 and LIEF 1.0.0).
- **xtool 1.26+** (<https://github.com/xtool-org/xtool>). Download the `xtool-x86_64.AppImage`; if FUSE is
  unavailable, `chmod +x xtool-*.AppImage && ./xtool-*.AppImage --appimage-extract` and symlink
  `squashfs-root/AppRun` as `xtool`.
- **Xcode 27.x `.xip`** (e.g. Xcode 27.3) from <https://developer.apple.com/download/all/?q=Xcode> — log in with any
  (free) Apple ID in a browser. Do not unpack it.

## 2. SDKs and device setup

```bash
# Xcode.xip -> Darwin SDK bundle (iOS + macOS + simulator SDKs and the patched ld64.lld)
xtool sdk install /path/Xcode_27.3.xip --slim
xtool sdk status        # -> darwin.artifactbundle installed
swift sdk list          # -> darwin

# iPad: USB, unlocked, Developer Mode on, "Trust This Computer"
idevicepair validate
~/ipad-poc/pmd3/bin/pymobiledevice3 mounter auto-mount          # mount the Developer Disk Image
~/ipad-poc/pmd3/bin/pymobiledevice3 mounter query-developer-mode-status   # true

# Sign in for signing/installing (free Apple ID works; 2FA; it may ask to revoke an old dev cert)
xtool auth login        # mode 1 = password / mode 0 = API key (paid)
```

The SDK lands in `~/.swiftpm/swift-sdks/darwin.artifactbundle` with
`Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk`,
`MacOSX.platform/Developer/SDKs/MacOSX.sdk` and `toolset/bin/ld64.lld`.

Notes:
- `xtool auth`'s anisette server occasionally returns HTTP 503 (`ani.sidestore.io`). Re-run with
  `XTL_OMNISETTE_URL=https://ani.sidestore.app xtool auth login ...`.
- A free team can sideload **3 apps** per device (error `ApplicationVerificationFailed … code 3892346913`);
  uninstall an old test app first: `xtool uninstall --udid <UDID> --usb <bundle-id>`.
- Profiles expire after 7 days (re-install to renew). `xtool install` **rewrites the bundle id** to
  `XTL-<TEAM>.<original-id>` — use that when launching.
- `xtool launch` does not work on Linux (DDI/debugserver unsupported). Use pymobiledevice3:
  ```bash
  P=~/ipad-poc/pmd3/bin/pymobiledevice3
  $P developer dvt launch '<bundle-id>'            # prints the pid
  $P developer dvt process-id-for-bundle-id <id>
  $P developer dvt screenshot shot.png
  idevicesyslog -u <UDID> | grep -E 'PROBE|SHIM'
  ```

## 3. Environment for `tools-linux/`

`tools-linux/toolchain.py` discovers everything automatically if you keep the layout above. Optional overrides:

| Variable | Meaning | Default |
| --- | --- | --- |
| `DARWIN_ARTIFACTBUNDLE` | dir with `toolset/` and `Developer/Platforms/…` | `~/.swiftpm/swift-sdks/darwin.artifactbundle` |
| `IPHONE_SDK` / `MACOS_SDK` | explicit SDK dirs | derived from the bundle |
| `SWIFT_BIN` | dir with `clang`, `llvm-nm` | `~/ipad-poc/toolchain/swift-6.4.3/usr/bin`, `/opt/swift-6.4.3/usr/bin`, or `dirname $(which swift)` |
| `CLANG` / `LLVM_NM` / `LD64_LLD` | explicit tools | from `SWIFT_BIN` / the bundle's `toolset/bin/ld64.lld` |

Always link with the SDK bundle's `toolset/bin/ld64.lld` (a wrapper around `orig/ld64.lld`): the Swift
toolchain's own `ld64.lld` rejects the Xcode 27 `.tbd` files (`unknown target arm64e.x1-ios`).
`tools-linux` uses `-Wl,-arch,arm64 -Wl,-platform_version,ios,17.0,27.1` (and `macos,14.0,27.3` for Mac bins).

## 4. Converting an app

```bash
python3 tools-linux/convert_app.py /path/My.app out/My-ios.app com.example.my --ipa
```

Options (same semantics as upstream): `--ipa`, `--exclude PATH`, `--allow-network`,
`--no-controller-replay`, `--no-metal-hud`, `--trace CLASS.SELECTOR`, `--redirect-app-parent HOME_REL`,
`--report-memory-gb N`, `--bounded-reservations`, `--keep-original LIB`, `--entitlement KEY`,
`--redirect PATH_PART=HOME_REL`, `--touch-gestures native|map`, `--engine-touch`, `--main-executable NAME`
(use `Contents/MacOS/NAME` as the bundle main executable when `CFBundleExecutable` is a launcher).
(`--profile/--identity/--team` of upstream are gone — signing is xtool's job.)

The pipeline:

1. **Layout** — `Contents/` → `out/Mac/Contents`; frameworks flattened to `out/Frameworks`; main executable
   moved to the bundle root; `Contents/Info.plist` and `_CodeSignature` dropped. `Info.plist` is merged from
   the Mac plist and `tools-linux/shim/Info-ios.plist` (adds `UIApplicationSceneManifest`, memory/network/
   trace switches).
2. **Mach-O** — take the arm64 slice with a small fat parser (no `llvm-lipo`); LIEF retags
   `LC_BUILD_VERSION` to iOS 17.0 / SDK 27.1 and strips the signature.
3. **Gap analysis** — parse the iPhoneOS SDK `.tbd` files (`gap.py`), read imports with
   `lief.MachO.Binary.bindings` (symbol, library, weak), and decide which libraries need a shim or re-export
   (`AudioUnit → AudioToolbox`, `Cocoa → libShim_AppKit`).
4. **Classify** — ObjC superclasses come from the MacOSX SDK headers (`objc_classes.py`, `@interface X : Y`);
   classes not found default to `NSObject`. Functions/data are classified by name heuristics.
5. **Stubs & shims** — generate ObjC stubs for missing symbols (`resolveInstanceMethod:` logs
   `SHIM MISSING`), add hand-written overrides from `tools-linux/shim/overrides/`, compile each shim as
   `libShim_<Name>.dylib` with clang 21 (`-target arm64-apple-ios17.0 -isysroot iPhoneOS.sdk -fobjc-arc`,
   `-framework Foundation UIKit QuartzCore CoreGraphics Metal GameController`, re-exports, and `compat.c`).
6. **Load commands** — LIEF rewrites dylib paths (`@rpath/libShim_<Name>.dylib`, iOS system paths, flattened
   framework paths), adds `LC_RPATH @executable_path/Frameworks` if missing, and re-writes the main binary.
   LIEF rebuilds `__LINKEDIT` and can leave `LC_SYMTAB.stroff` unaligned, so `align_string_pool` runs again
   after this write (it grows the unsigned file by 0-7 bytes and updates `__LINKEDIT` when the string pool
   ends the file).
7. **IPA** — zip `Payload/<App>.app` into `<out>.ipa` (unsigned). Before packing, the converter turns the
   Mac `.icns` (`CFBundleIconFile` / `CFBundleIconName`) into PNGs at the bundle root and writes
   `CFBundleIcons` / `CFBundleIcons~ipad` (needs Pillow in the converter's Python; without it the app still
  installs, with a blank icon). `xtool install` signs and installs it.

Rebuilding one shim into a known-good IPA is a subcommand of the same script:

```bash
python3 tools-linux/convert_app.py rebuild-shim <Name> --ipa <known-good.ipa> [--mac-app <path.app>] ...
```

The gap step has two sources. `--mac-app <path.app>` runs the same gap analysis as the full
conversion (every Mach-O in the .app), and gap symbols are matched to the shim by library name:
the install path a binary records for a framework need not use the same version folder as the
canonical one (e.g. `Versions/C` vs `Versions/A`), and an exact-path lookup would silently drop
the whole gap. `--ipa` alone scans only the symbols the converted binaries bind to the shim
dylib, which can understate the full conversion's gap surface; use `--mac-app` whenever the
shim's exported class surface must match the full conversion. The pre-sign gate rejects a
rebuilt dylib that lost objc classes relative to the known-good package. It also checks
exported-symbol type consistency: every symbol both dylibs define must keep the same
function/data kind, so a constant re-emitted as a function (or a function as data) fails
the gate.

### Signing: offline rcodesign first, xtool fallback

`rebuild-shim` signs with `rcodesign` (the apple-codesign Rust tool) whenever it can resolve the
material, so signing needs no USB connection and no paired device: with `--no-install` the whole
sign step runs without any iPad. `--signer auto` (default) picks offline when rcodesign, the
key/cert pair, the provisioning profile and the entitlements all resolve, and falls back to the
legacy `xtool install` path otherwise; `--signer offline` / `--signer xtool` force one path (an
explicit offline that lacks material fails with a precise list instead of falling back).

Material resolution under `auto`/`offline`:

- **rcodesign**: `--rcodesign PATH`, else `PATH`, else the first match (sorted) of
  `~/ipad-poc/tools/apple-codesign-*/rcodesign`.
- **key/cert**: `--sign-key` (PEM) + `--sign-cert` (DER) when given; otherwise the single file
  under the `data` subdirectory of `~/.config/xtool` that plistlib can parse and that carries both
  `privateKey.data`
  (PEM bytes) and `certificate` (DER bytes) — unparsable files are skipped, several matches is an
  error asking for explicit flags. Materialized into `<out>/signing/` (0600) before use.
- **profile**: `--sign-profile`, else the `embedded.mobileprovision` inside `--ipa`
  (`Payload/<App>.app/embedded.mobileprovision`), written to `<out>/signing/`.
- **entitlements**: `--sign-entitlements`, else the `Entitlements` dict inside the profile (the
  XML plist between `<?xml` and `</plist>`), written to `<out>/signing/entitlements.plist`.

The sign step unpacks the IPA into `<out>/sign-<label>-staging/`, injects the profile, runs
`rcodesign sign <App>.app --pem-file ... --certificate-der-file ... --entitlements-xml-file ...
--timestamp-url none` (log: `<out>/sign-<label>.log`), verifies `_CodeSignature/CodeResources`
exists, and repacks the `Payload/` tree into the destination IPA. Offline signing peaks at about
4x the IPA size on disk (original + working copy + staging + signed); xtool stays at 2.2x.

### Wireless device discovery

`rebuild-shim --udid` accepts an explicit UDID. Without it the preflight first tries
`pmd3 usbmux list` (USB); when that yields nothing — or under `--dry-run`, which never touches a
device — it falls back to the `PYMOBILEDEVICE3_UDID` environment variable (an 8-hex-dash-16-hex
UDID). If `PYMOBILEDEVICE3_REMOTEPAIRING` is not `1`, the preflight prints a reminder to set it
(needed for RemotePairing over Wi-Fi; it is never set for you). A device is only required when
an install step will run: offline signing plus `--no-install` needs no device at all.
## 5. Build & run the probe (no Mac, from scratch)

```bash
SWIFT_ROOT=$HOME/toolchain/swift-6.4.3 \
DARWIN_ARTIFACTBUNDLE=$HOME/.swiftpm/swift-sdks/darwin.artifactbundle \
bash examples/probe-linux/build.sh          # -> examples/probe-linux/out/MacProbe-unsigned.ipa

yes yes | timeout 150 xtool install --udid <UDID> --usb examples/probe-linux/out/MacProbe-unsigned.ipa
P=~/ipad-poc/pmd3/bin/pymobiledevice3
$P developer dvt launch 'XTL-<TEAM>.com.example.macprobe'
$P developer dvt screenshot probe.png
idevicesyslog -u <UDID> | grep PROBE
```

Expected log: `PROBE device OK queue OK layer OK`, `PROBE runtime shader OK`, `PROBE pipeline OK`,
`PROBE window shown OK`; the screenshot shows a colour-gradient triangle on a pink background.

## 6. Pitfalls (learned the hard way)

- **iOS 27 requires UIScene.** A pre-scene `AppDelegate` window crashes at launch with `EXC_BREAKPOINT`
  (`___UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption_block_invoke`). Add
  `UIApplicationSceneManifest` + a `SceneDelegate` (see `examples/hello-uikit/` and the shim's `ShimSceneDelegate`).
- **No Metal compiler.** The slim SDK bundle has no `metal`/`metallib` tool. Compile MSL at runtime with
  `newLibraryWithSource:` (what the probe does; `PROBE runtime shader OK`), or fall back to a clear-only pass.
- **GameController symbols.** Building the AppKit shim needs `-framework GameController`; upstream's
  `probe/build.sh` omits it and fails with `_GCMouseDidConnectNotification` / `_OBJC_CLASS_$_GCController` undefined.
- **`compat.c`.** The Swift Linux toolchain has no Darwin compiler-rt; `__isPlatformVersionAtLeast` /
  `__isOSVersionAtLeast` (referenced by `AppKit_RuntimeHooks.m`) are provided in `tools-linux/shim/compat.c`.
  Mind the symbol underscores: a C function named `_isPlatformVersionAtLeast` produces `__isPlatformVersionAtLeast`.
- **AppKit shim is minimal:** root view is black by default; `NSButton`/`NSTextField` are stubs. Use layers
  (`CATextLayer`, `layer.backgroundColor`) for UI tests; games that render themselves are the real target.
- **Load-command slack.** If the converter adds `LC_RPATH` to an executable that has little padding before
  its first section, `xtool` later fails with `insufficient room to write code signature load command`.
  Build app binaries with `-Wl,-rpath,@executable_path/Frameworks` (then no rpath is added), or ensure slack.
- **`dyld: mis-aligned LINKEDIT string pool`.** LIEF's rewrite can leave `LC_SYMTAB.stroff` at a non-8-byte
  offset (seen on a large game: main binary, `libMediaDecoders.Mac.dylib`, `libsteam_api.dylib`). The
  converter now re-aligns after the LIEF write; for an app converted by an older build, call
  `macho.align_string_pool` on every Mach-O before re-signing.
- **Huge IPAs exceed xtool's RAM.** `xtool install`'s uploader (`IPAUploader.upload`) reads the whole signed
  IPA into memory (`Data(contentsOf:)`). A 30+ GB game fails in `Connecting` with
  `Cannot allocate memory` even on a 16 GB machine. Workaround used for a large game: while `xtool
  install` is signing/packaging, hardlink the signed IPA out of
  `~/.cache/xtool/pid-*/dir-staging-*/staging/app.ipa` (it is deleted when the command exits), then install
  it with `pymobiledevice3 apps install --streaming <signed.ipa>` (streams zip entries; ~21 min for 31 GB
  over USB).
- **Long remote jobs must survive logout.** `setsid`/`nohup` still belong to the logind session scope and
  are killed on SSH disconnect. Use `systemd-run --user --unit=... --collect --property=StandardOutput=append:...`
  (or tmux/screen) on the Bazzite box.
- **xtool install stalls** after `[Installing] 100%` when replacing a still-running app (it usually did
  install, but the command does not return). Uninstall the old build first and wrap with `timeout 150`.
- **zip missing** on minimal hosts → `convert_app.py` uses Python's `zipfile`; the example script does too.
- **anisette 503** → set `XTL_OMNISETTE_URL=https://ani.sidestore.app`.
- **iPadOS 17.0** is the minimum deployed target; the tests used iPadOS 27.4 (build 24D5036h, ProductType iPad17,3).
- **Dynamic-library injection needs the bundle.** Under free-team signing the `DYLD_INSERT_LIBRARIES` env
  var is ignored; a dylib in the app container's `Documents/` fails to `dlopen` with `code signature
  invalid`. Only a dylib inside the app bundle (in `Frameworks/`, referenced from the main binary via
  `@rpath` `LC_LOAD_DYLIB`) is loaded. A same-bundle-id mini carrier (main binary + `Frameworks/` + ~7 Mac
  dylibs, ~33 MB) signs and installs in <4 minutes — far below the ~21 minutes for the full package — and
  updating it under the same bundle id keeps the data container and saves. The free team's 3 app slots
  include the test app.
- **Device /tmp quota (EDQUOT).** `pymobiledevice3 syslog live` without a filter let a game that logs
  heavily (~5 MB/s of os_log) fill the device's `/tmp` until writes hit `EDQUOT` (Errno 122); from then on
  every syslog capture came back 0 bytes. Always pass `--match` and cap the run at ≤60 s; after fetching,
  the file is non-empty and PNG screenshots contain an `IEND` chunk. On 0-byte captures, check the quota
  first and clear stale directories in the device's `/tmp`.
- **os_log's default level never reaches syslog.** `os_log(OS_LOG_DEFAULT)` at the default level does not
  appear in syslog, and `dvt launch --stream` only captures stdout/stderr (NSLog format) — it does not
  relay os_log from custom subsystems. For collectable logs use
  `os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_INFO, "… %{public}@")` or NSLog, and add static start/end
  markers to verify the channel end-to-end.
- **MetalFX frame interpolation (prototype in `shim/overrides/MetalFX.m`).** Switch files live in the
  app's `Documents/` or any subdirectory of `Library/Application Support/` (`mfxfi.txt`; `1`/`on`/
  `true`/`yes` = ON, default OFF); `mfxblit.txt` selects async (default) / sync blit. On a GPU-heavy
  title, FI on was slower than FI off at Render Scale 0.5 because the GPU was already saturated, so
  FI stays OFF by default. The interpolation counter climbs but CAFPS does not (interpolated frames
  never reach the screen; root cause not identified). Note: `MTLFXTemporalScaler` is an `@protocol`,
  so `NSClassFromString` returning nil for it is normal — look up the descriptor class instead.

- **Gamepads: a generic GameController → IOHID bridge (`shim/overrides/IOKit.m`, mirrored in
  `tools-linux/shim/overrides/`).** The bridge implements `IOHIDManagerCreate/Open/ScheduleWithRunLoop/
  RegisterDeviceMatchingCallback`, `IOHIDDeviceCopyMatchingElements` (21 elements for the scripted test
  pad: buttons 1..15 plus 6 axes), `IOHIDElementGet*`, `IOHIDValueCreateWithIntegerValue/GetIntegerValue`
  and `IOHIDDeviceGetProperty` (PrimaryUsagePage/PrimaryUsage, VendorID/ProductID/VersionNumber/Product/
  Manufacturer/Transport/LocationID/SerialNumber) on top of `GCController`, and — when its observers are
  installed — does
  `setenv("SDL_GAMECONTROLLERCONFIG", "03000000362800000100000000000000,OUYA Game Controller,a:b0,b:b1,x:b2,
  y:b3,leftshoulder:b4,rightshoulder:b5,leftstick:b6,rightstick:b7,start:b8,back:b9,guide:b10,dpup:b11,
  dpdown:b12,dpleft:b13,dpright:b14,lefttrigger:a2,righttrigger:a5,leftx:a0,lefty:a1,rightx:a3,righty:a4,")`
  so SDL's controller mapping knows the identity.
  Without a physical pad, drive the scripted test device through the app container: write `attach` /
  `detach` / `btn <i> <0|1>` / `axis <i> <val>` to `<bundle>/Documents/shim_pad.txt` and pick it up from the
  shim's timer (the SDL joystick driver's `SDLJoystick` run loop receives the device-added callback).
  Verified: a title's SDL (the 2.0.x darwin joystick driver) reaches `matchCb` → `IOHIDDeviceGetProperty` →
  `IOHIDDeviceCopyMatchingElements` (log `SHIM IOHID copy elements dev#N count=21`).
  Known limits: some titles do not poll the SDL joystick; in-game gamepad actions may instead go through
  the Steam stub's `SteamInput/SteamController` vtable (`shim/steam/steam_api_stub.c`) plus an
  action-name channel at `<bundle>/Documents/shim_ctrl.txt`. Some engines also look for
  `/<lang>/ControllerMappings.txt` at startup (`SHIM missing file (stat): /en/ControllerMappings.txt`
  when the file is absent).

- **On-screen virtual gamepad overlay (`shim/overrides/AppKit.m`, shared shim).** With no physical
  controller connected the shim puts a floating touch overlay over the app window: Back/Start/LB/RB/LT/RT/
  X/Y/A/B buttons, a d-pad and a left stick. Touches feed the same `ShimHidVirtualPadSet` path the scripted
  pad uses, so an app sees a gamepad without one. The overlay hides while a `GCController` is connected and
  returns on disconnect. The left stick uses a **floating origin** (the touch-down point is the centre;
  deflection = displacement / radius, 6 % dead zone) — the earlier fixed-centre + 12 % dead zone felt dead.
  Logs go through `SHIMLog`, off unless `Documents/shim_debug.txt` exists. Do **not** leave
  `Documents/shim_pad.txt` at launch: an app that enumerates HID at startup can crash; attach only once the
  main menu is up. Click translation (pointer move from the stick, A = left click, B = right click,
  X = Enter, Y = Esc) drives a title whose gamepad mode stays off.

- **Native touch through an engine's own Pointer events (`--engine-touch`, shared shim).** Apps whose
  engine already carries a touch manager can be fed the engine's own pointer events instead of NSEvent
  mouse events. With `--engine-touch` (Info.plist `SHIMTouchPointer`) `ShimHostView` feeds only those
  events for UITouch — no SDL touch, no touch-to-mouse translation, no UIKit gesture recognisers — and
  sets `multipleTouchEnabled = YES` (otherwise UIKit reports only the first finger and two-finger pinch
  never reaches the touch manager). The flag is off by default so other apps keep the old mouse
  translation.

## 7. Limits and next steps

- A real game needs an **arm64 macOS build** of a copy you own. Intel-only/32-bit, Mono/JIT,
  DRM/anti-tamper, and store-client checks are out of scope.
- Free Apple IDs get only free entitlements; `com.apple.developer.kernel.increased-memory-limit` and extended
  address space need a paid team or pre-set entitlements (large games may need this).
- Getting a macOS build from Steam: `steamcmd +@sSteamCmdForcePlatformType macos +login <acct> +app_update <id>`
  or [DepotDownloader](https://github.com/SteamRE/DepotDownloader) `-app <id> -os macos` (needs your own login).
  MachPad never bundles or decrypts game content.
- USB is the reliable path. `xtool --network` needs a Wi-Fi-capable `usbmuxd` (e.g. usbmuxd2) and a prior USB
  pairing; Debian's usbmuxd has no network support.
- Apple's license restricts use of Xcode and its SDKs to Apple hardware; running them on Linux is a grey area.
  Use your own devices and copies; do not redistribute IPAs.

## 8. Device regression checks (`tools-linux/device_verify.py`)

A reusable, app-agnostic regression harness that drives an installed app on a
paired device through a scripted scenario and fails loudly when anything
deviates. Every behaviour is declared in a JSON scenario — no device, bundle
id, coordinate, hostname or app name is baked into the tool — so the same
script verifies any app running under the shim.

### Prerequisites

- A paired device reachable over USB (`usbmuxd` + libimobiledevice, §1) and
  `pymobiledevice3` on `PATH` (or the exact command in the scenario's
  `pymobiledevice3` key).
- Python 3.11+ and **Pillow** for the screenshot/screen-comparison steps
  (`python3 -m pip install Pillow`). Without Pillow those steps fail
  explicitly — they never silently pass.
- For `transport.mode: "ssh"`: a host that can see the device over SSH, plus
  either an `identity_file` or a `password_file`. The password is handed to
  ssh via `SSH_ASKPASS` and never appears in a command line.

### Running a check

```bash
python3 tools-linux/device_verify.py run \
    --scenario tools-linux/examples/device_walkthrough.example.json \
    --artifacts ./artifacts
```

Exit codes: `0` pass · `1` verification failure (a step, a crash rule or the
final crash gate failed) · `2` usage/IO error (e.g. missing scenario file) ·
`3` self-check failure or invalid scenario · `4` internal error. A non-zero
exit always means "not verified"; the tool never degrades a failure into a
pass. `--help` prints the usage.

### Scenario schema

`bundle_id` and a non-empty `steps` list are required; everything else has a
sane default. Unknown keys are rejected, so typos fail fast instead of being
ignored.

| key | meaning |
|---|---|
| `bundle_id` | bundle id of the app under test (required) |
| `process_name` | process name used by `cleanup.stop_process` |
| `transport` | `{"mode": "local"}` (default) or `{"mode": "ssh", "ssh": {...}}` |
| `transport.ssh` | `host`, `user`, `port`, `identity_file`/`password_file`, `extra_options`, `remote_scratch` |
| `pymobiledevice3` | command prefix, default `["pymobiledevice3"]` |
| `launch` | `argv_template` (default `["developer","dvt","launch","--stream","{bundle_id}"]`) and `timeout_s` |
| `self_check` | overrides for the version/device/installed-apps/crash-list probes (version probe defaults to `pymobiledevice3 version`) |
| `timeouts` | `initial_s` (launch wait, default 120), `total_s` (hard stop, default 900), `per_command_s` (default 120), `poll_s` (default 2) |
| `input_hook` | `path` (container-relative), `actions`, `clear_first` |
| `steps` | ordered list of check steps (below) |
| `screenshot_argv_template` | default screenshot command; `{path}` placeholder |
| `logs` | `[{remote_path, save_as, argv_template?}]` pulled for `log_check` |
| `crash_rules` | `patterns`: regexes; a new crash matching any pattern fails |
| `crash_pull_reports` / `crash_pull_argv_template` | pull matching crash reports into `artifacts/crashes/` |
| `cleanup` | `files`: container-relative whitelist; `stop_process`: kill `process_name` |

Templates use placeholders: `{bundle_id}` / `{process_name}` everywhere,
`{path}` for screenshot targets, `{remote}` / `{local}` for log pulls,
`{name}` / `{out_dir}` for crash pulls.

Step types:

- `launch_and_wait` — launch, then poll the process id until alive or
  `initial_s` expires.
- `wait` — `seconds`.
- `screenshot` — `name` (saved under `artifacts/screenshots/`), optional
  `argv_template`.
- `input` — `text`, or the next queued `input_hook.actions` entry when
  `text` is absent; optional `clear_first`. The hook file is pushed into the
  app container at `input_hook.path`.
- `process_alive` — `expect_alive` (default true).
- `screen_compare` — `reference` image, `mode: match` (default; fails when
  the diff ratio exceeds `max_diff_ratio`, default 0.05) or `changed` (fails
  when the diff ratio is below `min_diff_ratio`, default 0.01); optional
  `region [x, y, w, h]` and `pixel_tolerance` (default 24).
- `overlay_absent` — fails when the screen still matches `reference`
  (diff ratio ≤ `max_diff_ratio`, default 0.02), i.e. a known blocker
  overlay is still on screen.
- `crash_check` — fails on crash reports that are new since the baseline and
  match `crash_rules.patterns`.
- `log_check` — `source` (a `logs[].save_as`) or inline `remote_path`;
  `expect` substrings must be present, `forbid` substrings must be absent.

Screenshot references resolve against `artifacts/screenshots/`, then the
artifacts dir, then as a given path.

### Artifacts

Under `--artifacts`: `transcript.log` (every command with exit code and
output tail; `password=`/`token=`/`api_key=`-style values are redacted),
`screenshots/`, `logs/`, `crash_baseline.txt`, `crash_new.txt`, and
`summary.json` (per-step status, crash delta, cleanup report, verdict line).

### Crash deltas, not crash counts

Crash reports that already existed **before** the run are recorded as a
baseline and never fail the check; only reports that appear during the run
and match `crash_rules.patterns` do. A final crash gate re-checks after the
last step, so a crash that lands late still fails the run.

### Cleanup boundary

Cleanup only touches what the scenario declares: the `cleanup.files`
whitelist (an empty file is pushed to those container paths) and, with
`stop_process`, the declared `process_name`. It never uninstalls, never
wipes the data container, and never touches undeclared paths. Cleanup runs on
success and on failure; a cleanup error is reported but never masks the
verdict.

## 9. Audio bridge for macOS apps

macOS apps play sound through an audio graph (AUGraph/AudioUnit) and enumerate
devices through the CoreAudio HAL. Neither path exists in the same form on iOS:
the macOS output units (`auou/def`, `auou/genr`) have no iOS counterpart, so
opening them fails, and the system audio XPC services retry in the background,
flooding the log. Three generic override layers bridge the gap. The converter
picks them up automatically by library name (`shim/overrides/<Name>.m`), so no
extra link flags or manual build steps are needed.

### What the overrides do

- `CoreAudio.m` — presents one fake built-in output device on the CoreAudio HAL
  (the `AudioObjectGetPropertyData*` / `AudioObjectSetPropertyData` surface):
  device and stream enumeration, sample rate (48 kHz, float32 stereo) and
  channel-layout queries all resolve, so apps that probe devices first find a
  plausible output instead of failing.
- `AudioToolbox.m` and `AudioUnit.m` — rewrite AUGraph/AudioUnit output units to
  the iOS RemoteIO unit (`auou/rioc`), swallow `CurrentDevice` property sets
  (the fake device answers them), and activate `AVAudioSession` with the
  Playback category before the graph starts. `AVAudioSession` is reached via
  `dlopen` + `objc_msgSend`, so the shims add no new link dependencies.
- Audio file and queue playback (`AudioFile`, `AudioQueue`) is untouched and
  keeps using the real system libraries.

Both override directories (`shim/overrides/` and `tools-linux/shim/overrides/`)
carry byte-identical copies, mirroring the rest of the shim tree. `AudioUnit`
follows the existing re-export rule to `AudioToolbox` (section 4); each audio
override compiles into its own `libShim_<Name>.dylib` like every other
override.

### Boundaries

- Audio only: these overrides never touch signing, accounts, provisioning or
  the bundle id.
- No app-specific names, private paths or credentials appear in the sources or
  here; everything is described in terms of generic macOS/iOS audio APIs.
- Logging is capped: per-call shim logs stop after a fixed number of lines, and
  render-callback statistics are reported only at fixed checkpoints.
- Audible playback on a real device is a separate verification step: this
  section documents the bridge at source level; output must still be confirmed
  on a device before any app that depends on it is considered working.

## 10. Native text input bridge

macOS text input reaches an app through the platform text system: the app's
text field becomes first responder, the system keyboard and IME (including CJK
composition) deliver committed text to the field's text client
(`insertText:replacementRange:`), and key events are interpreted by
`-[NSView interpretKeyEvents:]`. On iPad none of that machinery exists in
the shim's fake AppKit, so a focused field shows a caret but no keyboard and
no text ever arrives. The AppKit override (`libShim_AppKit`) carries a
generic bridge (`shim/overrides/AppKit.m`, mirrored byte-identically in
`tools-linux/shim/overrides/`) that supplies the missing pieces without
naming any app or engine:

- **Detection** — when an app's text subsystem starts editing, it creates its
  platform text client (an AppKit view implementing
  `insertText:replacementRange:` — e.g. SDL's cocoa field editor), adds it
  to the window and calls `makeFirstResponder:`. The shim's fake
  `NSWindow`/`NSView` detect that contract with a class lookup plus an
  implementation check (the missing-selector stubs install the same selector
  on demand, so the resolved method's implementation must not be the stub's)
  and hand the client to the bridge; the authoritative target is the client
  the window's `makeFirstResponder:` focuses — a stray `addSubview:` client
  never overwrites the focused field editor — and removing the client from
  its superview tears it down again.
- **Input surface** — the bridge gives the engine a real, nearly invisible
  `UITextField` as its UIKit input surface: 1×1 pt at the screen bottom,
  alpha 0.02, autocorrection, autocapitalisation, spell-check and smart
  quotes off. A real text field is the one UIKit view that reliably raises
  the system keyboard — including CJK IME composition — for a first
  responder in the key window of an active app (a hand-rolled `UITextInput`
  view never presented it on device). The field's delegate captures
  committed text through
  `textField:shouldChangeCharactersInRange:replacementString:` and hands it
  to the engine client's `insertText:replacementRange:` exactly as the
  platform text system would; composition is detected via `markedTextRange`
  and previewed in a small label but never committed mid-composition;
  keyboard backspace is re-injected as the hardware delete-key event. The
  engine owns the text, so the field never accumulates it.
- **Deferred creation (cold-start safety)** — the engine attaches its text
  client during startup, before the app is active. Creating the UIKit
  surface — and making it first responder — at that moment races
  CoreFoundation's lazy notification-centre initialisation against the
  engine's own startup registrations (a cold-start SIGSEGV observed across
  the text-input cards). So attach only records the client pointer: no view
  is created and first responder is untouched until the app is active and
  startup has had time to finish (deferred creation ≥2 s after attach,
  rechecked every second up to 15 s), or a `kb` / `text` debug command asks
  for it on demand. The bridge registers no `NSNotificationCenter` observer
  through the shim's hooked registration path; the hook still serializes
  every forwarded registration on one lock and drops malformed input, and
  the shim's own notification posts share that lock (a post racing a
  registration tears the same lazy state). The only bridge registration is
  the block-API `UIKeyboardWillShow` diagnostic taken at deferred-creation
  time — after the race window.
- **Debug channel** — the scripted-input file accepts `text <utf8>` (commit
  text through the bridge's real delivery path), `mark <text>` / `unmark`
  (stage and commit composition via the preview overlay; real IME
  composition cannot be driven from the debug channel — a method
  limitation), `del` (inject the delete key) and `kb` (create the input
  surface if needed and raise the keyboard), so CJK text can be verified
  without an IME; these commands live only in the debug channel and change
  no product behaviour.
- **Text delivery** — committed text (`insertText:`), including multi-byte
  IME output, is forwarded to the engine client's
  `insertText:replacementRange:` exactly as the platform text system would;
  composition stays local until the user picks a candidate. Backspace is
  re-injected as the same key-down event the hardware keyboard path uses, so
  the app's own key handling (selection, field limits) sees a genuine press.
- **Hardware keyboards** — `-[NSView interpretKeyEvents:]` now forwards
  self-inserting characters to the receiver's text-client contract, so a
  physical keyboard produces text through the app's existing path.
- **Teardown** — when the client goes away or first responder moves elsewhere,
  the bridge resigns the hidden field and returns first responder to the root
  controller (the hardware keyboard path resumes).

Boundaries: the bridge is contract-based — no executable addresses, offsets,
app names or private paths; autocorrect and autocapitalisation are off (the
app owns editing); the marked-text preview is a plain label, not a rich text
view; the hidden field is a diagnostic-grade surface (1×1, near-invisible) —
a product-quality field UI is out of scope. It compiles inside the existing
`libShim_AppKit` pipeline; on-device keyboard behaviour (IME composition,
candidate bars, field focus handoff) must be confirmed on a device before any
app that depends on it is considered working.

## 11. System integration bridges: clipboard, alerts, file pickers

macOS apps reach the system through NSPasteboard (clipboard), NSAlert
(alerts) and NSOpenPanel / NSSavePanel (file pickers). The AppKit override
now bridges all four onto their UIKit counterparts:

- **NSPasteboard → UIPasteboard** — +generalPasteboard /
  +pasteboardWithName:, changeCount (the shim keeps its own counter and
  increments it on every mutation), clearContents, declareTypes:owner:,
  addTypes:owner:, setString:forType: / stringForType:, types, writeObjects:
  and readObjectsForClasses:options: (NSString / NSURL). Payloads are bridged
  as strings: text goes through UIPasteboard.strings, file URLs through their
  absolute strings.
- **NSAlert → UIAlertController** — messageText / informativeText / alertStyle
  / icon are kept; addButtonWithTitle: appends buttons (the first gets the
  default style, the second the cancel style). runModal presents the alert in
  the current UI context and blocks until the caller's button is chosen,
  returning NSAlertFirstButtonReturn (1000), NSAlertSecondButtonReturn (1001),
  NSAlertThirdButtonReturn (1002)...; beginSheetModalForWindow:
  completionHandler: presents without blocking and calls back with the same
  button return.
- **NSOpenPanel / NSSavePanel → UIDocumentPickerViewController** — runModal
  presents an import-mode picker and returns NSModalResponseOK (1) with the
  picked URLs / URL, or NSModalResponseCancel (0). allowsMultipleSelection,
  allowedFileTypes (extension names are mapped best-effort to UTIs) and
  allowedContentTypes are honoured; nameFieldStringValue / canCreateDirectories
  are recorded and logged — the iOS picker cannot pre-name a file or create
  directories, so those stay best-effort.

The waits reuse the shim's UIKit context: the game thread is the main thread
(UIKit runs on its own stack via ShimStartUIKitOnFiber, or directly from
-[NSApplication run]), and a modal wait pumps the main run loop with
CFRunLoopRunInMode — the same pump -[NSApplication nextEventMatchingMask:...]
uses — so presenting a sheet never deadlocks the game loop. Every path has a
fallback: with no view controller to present on, or after a 120 s wait
timeout, the bridge logs (including the caller's frames, as the old logged
NSAlert stub did) and returns the classic stub default instead of hanging the
app.

Debug channel (shim_input, debug only — product behaviour is unaffected):
pbwrite <utf8...> writes the system clipboard string, pbread reads it back and
logs content/length, alert <title>|<message> presents a bridged NSAlert, pick
presents a bridged NSOpenPanel, and alertok / pbdismiss / pickcancel / pickok
end the surface on screen programmatically (this device cannot inject taps
into system sheets), so on-device runs can verify each bridge deterministically.
pickok stages the first file under Documents as the picker selection, so
runModal returns OK with a real URL.

Boundaries: the bridges are generic macOS API surface — no app names, no
executable offsets, no private paths; the clipboard bridges text and URLs as
strings (rich types are out of scope); the save panel cannot pre-name a file
on iOS; alert/picker waits are capped at 120 s and fall back to the stub
defaults. On-device verification (clipboard round-trip, alert present/dismiss
with the caller's return, picker cancel/OK) is recorded per build in the
private proof log.


## 12. Haptics bridge

macOS apps reach controller rumble through two paths: the ForceFeedback
framework (the FF* C API, DirectInput-derived) and SDL's HIDAPI rumble
(output reports via IOHIDDeviceSetReport). Neither exists on iOS: the
ForceFeedback framework is not shipped, and IOHID output reports went
nowhere (the stub returned -1, so apps logged send errors). Two generic
override layers bridge both paths onto iOS native haptics:

- **ForceFeedback.m** (`libShim_ForceFeedback`) — implements all ten FF*
  entry points the generated stub layer used to answer 0/NULL for. The
  device/effect lifecycle (FFCreateDevice → FFDeviceCreateEffect →
  FFEffectSetParameters → FFEffectStart →
  FFDeviceSendForceFeedbackCommand / FFDeviceReleaseEffect →
  FFReleaseDevice) is kept in a bounded handle table (8 devices, 16
  effects, slot reuse, stop-before-replay — no leaks), and FFEffectStart
  fires the shared haptics helper. Capability queries
  (FFDeviceGetForceFeedbackCapabilities / _Property) return an explicit
  failure and never write into caller buffers whose layout is not
  verifiable; FFIsForceFeedback returns 0, keeping the engine-visible
  behaviour identical to the stub build. Signature provenance: the entry
  points with published prototypes follow the ForceFeedback.h API; the
  rest are handled defensively (opaque arguments, no dereference of
  unverifiable caller memory) — see the file header.
- **IOKit.m** — IOHIDDeviceSetReport (where SDL HIDAPI rumble lands) now
  parses the output payload best-effort (motor bytes; the raw payload is
  logged), fires the same helper and returns 0, so the rumble path
  completes instead of logging send errors. IOHIDDeviceGetReport stays a
  -1 stub: capability probes keep answering "no report".

The shared helper (`ShimHapticsFire`, exported from `libShim_ForceFeedback`)
plays a UIImpactFeedbackGenerator (light/medium/heavy by intensity;
impact events are transient, so long "continuous" requests degrade to a
single pulse) and probes CoreHaptics at runtime (dlopen + class/method
presence + the guarded `+supportsHaptics` class call) to log
availability. CoreHaptics pattern playback is not wired in this build:
the build tool's framework list is out of scope for the change, and on
iPad hardware (no Taptic Engine) CHHapticEngine would report no haptics
support anyway. Devices with a Taptic Engine are the follow-up target for
real pattern playback.

**Hardware limit (recorded honestly):** iPads have no Taptic Engine —
physical rumble is a device capability limit, not a bridge failure. The
bridge is verified through logs (helper called, path taken, CoreHaptics
probe result), not through felt vibration.

Debug channel (shim_input, debug only — product behaviour is unaffected):
`rumble [low] [high] [ms]` fires one rumble (intensities 0..1,
defaults 0.7/0.7/300ms) and logs the path taken; `rumble stop` stops a
running pattern. Every FF/HID bridge call and result is logged through
SHIMLog — off by default, on by creating `Documents/shim_debug.txt` in
the app container (re-checked at most once a second), deleted to silence.

Boundaries: the bridges are generic macOS API surface — no app names, no
executable offsets, no private paths; the handle tables are bounded; the
capability queries refuse unverifiable buffer writes; on-device
verification (probe logs, repeated-trigger stability, baseline UI) is
recorded per build in the private proof log.
## 13. Frame pacing: CVDisplayLink → CADisplayLink bridge

macOS apps pace rendering through CoreVideo's CVDisplayLink: create a link for
a display, ask for its nominal refresh period, and optionally receive an output
callback at every refresh. iOS ships no CVDisplayLink — the native mechanism is
CADisplayLink. The CoreVideo override (`libShim_CoreVideo`) bridges the
CVDisplayLink C API onto CADisplayLink:

- **Create** (CVDisplayLinkCreateWithCGDisplay / CreateWithActiveCGDisplays /
  CreateWithCGDisplays) returns an opaque handle backed by a small object holding
  the display id, callback and state. Create hands out a +1 reference and Release
  balances it (CFBridgingRetain/CFRelease), so repeated create/release cycles
  neither leak run-loop timers nor leave wild pointers — the link retains its
  target, so the handle outlives any pending main-thread invalidate.
- **Start / Stop / IsRunning** drive a CADisplayLink added to the main run loop
  (NSRunLoopCommonModes) with preferredFrameRateRange 60..maximumFramesPerSecond.
  Every run-loop operation is marshalled to the main thread (run inline when the
  caller is already there). Stop pauses the link (cheap resume), Start resumes it;
  only Release invalidates it.
- **GetNominalOutputVideoRefreshPeriod** answers CVTime{1, screen rate, 0}: apps
  that compute a frame budget as timeScale/timeValue get the screen rate — 120 on
  ProMotion displays, 60 on 60 Hz displays (no behaviour change there).
  GetActualOutputVideoRefreshPeriod returns the same period as a double (seconds
  per frame). GetCurrentTime fills a CVTimeStamp (version 0; videoTimeScale =
  rate, videoRefreshPeriod = 1, videoTime counts frames, hostTime =
  mach_absolute_time(), rateScalar = 1.0).
- **SetOutputCallback** stores the callback; every tick it is called with a
  macOS-compatible CVTimeStamp pair (inNow/inOutputTime) and flags. A callback
  returning anything other than kCVReturnSuccess pauses the link (macOS
  semantics). An app that never sets a callback keeps the link state alive
  (frames still count; the screen keeps its raised cadence).

Relationship to the scene-level ProMotion request: AppKit.m adds one global
CADisplayLink when a window scene connects (ShimRequestHighRefreshRate) so
iPadOS raises the screen above 60 Hz. The bridge adds one CADisplayLink per
CVDisplayLink handle on Start; both coexist — each sets
preferredFrameRateRange 60..maximumFramesPerSecond, which reinforces (never
conflicts with) the scene request. On 60 Hz screens neither raises anything
and both stay at the vsync rate.

Verification: with `Documents/shim_debug.txt` present, SHIMLog prints
create/start/stop/invalidate/dealloc with a live-handle counter, plus the first
2 ticks and every 300th tick after (with the rate in use); leak checks compare
live counts across repeated enter/exit cycles.

Boundaries: the bridge is generic macOS API surface — no app names, no
executable offsets, no private paths; handles are opaque, entry points are
NULL-safe where the macOS API is; use-after-release is undefined, the same
contract as macOS.
## 14. Network bridge: libcurl → NSURLSession

macOS apps reach the network through libcurl (telemetry, cloud sync,
webhooks). iOS has no libcurl, and converted apps must not phone home by
default, so the conversion writes `SHIMBlockNetwork=true` into Info.plist
(`convert_app.py --allow-network` flips it). The override
`shim/overrides/libcurl.m` implements the curl easy/multi/slist surface on
top of NSURLSession:

- **Handles** keep URL, method, headers, body, timeouts, redirect policy, TLS
  verification switches, write/header callback pointers and the error buffer.
  `curl_easy_setopt` covers the option numbers an HTTP stack uses (URL,
  POSTFIELDS/SIZE, HTTPHEADER, WRITEFUNCTION/WRITEDATA, HEADERFUNCTION,
  ERRORBUFFER, TIMEOUT/CONNECTTIMEOUT(_MS), FOLLOWLOCATION, MAXREDIRS,
  SSL_VERIFYPEER/VERIFYHOST, USERAGENT, ...); unknown options return
  CURLE_OK and are logged once. `curl_easy_reset`/`duphandle` and the
  `curl_slist` family are provided.
- **curl_easy_perform** builds an NSMutableURLRequest (TLS verifies
  certificate and hostname by default; CURLOPT_SSL_VERIFYPEER=0 relaxes it,
  like curl -k) and runs an ephemeral NSURLSession data task, blocking the
  caller on a semaphore while the completion runs on the session's own queue.
  The caller is never a session thread, so this is deadlock-free even when
  the caller is the main thread; a safety cap bounds the wait when the app
  sets no timeout. Body and headers are delivered through
  WRITEFUNCTION/HEADERFUNCTION with curl semantics (a write callback that
  consumes fewer bytes than offered fails the transfer with CURLE_WRITE_ERROR).
- **Results** land in getinfo (RESPONSE_CODE, EFFECTIVE_URL, TOTAL_TIME,
  SIZE_DOWNLOAD, HEADER_SIZE, ...) and failures map NSURLError/status to
  CURLE_* codes with the message in the ERRORBUFFER; curl_easy_strerror maps
  them back. Multiple handles may be driven in parallel (each perform gets
  its own session/queue; only logging is locked).
- **The network gate is packaging, not shim.** With SHIMBlockNetwork=true the
  global block protocol fails every session load and transfers degrade to
  CURLE_COULDNT_CONNECT — the graceful offline behaviour the converter
  promises. To let a build use the network, convert with --allow-network or
  set the plist key to false at packaging time; the bridge then performs real
  requests.

Debug channel (shim_input, needs `Documents/shim_debug.txt`):
`http <url>` performs a GET through the bridge and `httppost <url> <body>`
a POST; the log line carries host, status, byte count and error code only —
never headers, bodies, tokens or credentials.

Boundaries: generic libcurl surface — no app names, no hardcoded addresses or
credentials, nothing sensitive logged; redirect following follows NSURLSession
(the public API offers no way to refuse them), and cookie/FTP/SMTP knobs are
accepted but not reproduced.
## 15. Game services bridge: achievements & cloud storage

Games that gate progression behind a platform service (Game Center
achievements, iCloud cloud saves) usually fail closed when the service is
missing. The game-services bridge keeps such paths alive offline and degrades
gracefully when the platform piece is genuinely unavailable.

### What the bridge does

* `shim/overrides/AppKit_GameServices.m` (compiled into `libShim_AppKit.dylib`
  like the other `AppKit_*.m` overrides) exposes a small C API (`ShimGS_*`):
  achievement report/clear/get/progress and cloud put/get/del/exists/size/list.
  GameKit is loaded with `dlopen` at runtime - never linked - so the shim's
  dependency set (and the rebuild-shim gate's deps check) is unchanged; the
  bridge also defines no Objective-C classes, keeping the gate's exported-class
  comparison stable. The cloud backend is `NSUbiquitousKeyValueStore` (already
  in Foundation) with a `Documents/cloudsave/` directory fallback.
* `shim/steam/steam_api_stub.c` maps `STEAMUSERSTATS_INTERFACE_VERSION012`
  (the version engines actually request - verified by string in the game
  binary) and `...013`, plus `STEAMREMOTESTORAGE_INTERFACE_VERSION001`, to
  vtables that log every answered slot and route it to the bridge through
  `dlsym(RTLD_DEFAULT, ...)`. Slot indices follow the Steamworks SDK header
  declaration order (inference, not verified against a live client); the
  per-slot log lets a device run confirm or correct the mapping. Uncertain
  slots stay zero stubs.

### Degradation policy and entitlement boundary

The bridge probes everything at runtime: missing GameKit classes/selectors,
an unauthenticated local player, or a key-value store that raises all mean
"unavailable" - each entry point then returns a failure code, logs the reason
once per distinct reason, and the engine keeps its previous offline behaviour
(the steam stub returns the original zero-stub result when the bridge is
absent). Two platform boundaries are worth stating explicitly:

* **Game Center** needs the `com.apple.developer.game-center` entitlement.
  Free/personal signing profiles do not carry it, so on such profiles the
  local player never authenticates and achievements stay unreported - the
  bridge logs this instead of faking success.
* **iCloud key-value store** needs the iCloud/ubiquity containers entitlement.
  Without it `NSUbiquitousKeyValueStore` still works as a local store (data
  persists in the app container) but never syncs; the status line says so.
  If the store raises, the bridge falls back to `Documents/cloudsave/`.

Nothing here fabricates a service: no token, no fake player, no invented
sync. Only games the user owns are targeted, and the bridge is generic - it
contains no app names, addresses or credentials.

Debug channel (shim_input, needs `Documents/shim_debug.txt`):

| Command | Effect |
| --- | --- |
| `ach <id>` | report an achievement id through the bridge |
| `achstatus` | log GameKit availability, auth state, cloud backend and reasons |
| `cloudput <key> <value>` | write one cloud-storage key |
| `cloudget <key>` | read one key back (size + truncated preview in the log) |
| `clouddel <key>` | remove one key |

## 16. Scene lifecycle: rotation, split view, external display

By default the converted app ships with `UIRequiresFullScreen=true` and a
single-scene manifest: the scene is locked to the device's full screen in one
orientation. That is the safest configuration for a Mac app (one window, one
size, no multitasking surprises), but it also means the app cannot rotate and
cannot be resized by iPad multitasking. This section documents the opt-in
scene-lifecycle support that makes rotation and resize safe.

### Plist configuration

The `Info-ios.plist` templates (`tools-linux/shim/`, `shim/`,
`examples/probe-linux/` — kept byte-identical) now set:

* `UIRequiresFullScreen` to `false` so Slide Over / Split View / Stage
  Manager can resize the scene;
* `UISupportedInterfaceOrientations` (portrait, landscape left, landscape
  right) and `UISupportedInterfaceOrientations~ipad` (all four, including
  portrait-upside-down) so the system may rotate the scene.

`UIApplicationSupportsMultipleScenes` deliberately stays `false`. An
external-display scene configuration (`UIWindowSceneSessionRoleExternalDisplay`)
was evaluated and left out: with multiple scenes enabled the system can
connect a second scene for an attached display, and a Mac app built around a
single full-screen window has no defined behaviour for a second scene — the
risk of an unusable second surface outweighs the benefit. The shim still
defends against it (see below): if the platform ever delivers an
external-display scene, it is logged and ignored rather than crashing or
stealing the main window.

### Shim behaviour

`shim/overrides/AppKit.m` (mirrored byte-identical into
`tools-linux/shim/overrides/`) adds:

* **Orientation reporting** on the root view controller:
  `supportedInterfaceOrientations` (all on iPad, all-but-upside-down on
  iPhone) and `shouldAutorotate` = YES, so the system will rotate and resize
  the scene.
* **Change fan-out**: `viewWillTransitionToSize:withTransitionCoordinator:`,
  `viewDidLayoutSubviews` and `traitCollectionDidChange:` detect size /
  orientation / trait changes. On every change the shim syncs the UIKit
  window frame to the live screen bounds, re-syncs each game window's logical
  frame (through `ShimLogicalScreenBounds`, which reads the live bounds), and
  re-posts `NSWindowDidResizeNotification` (`ShimNotify ... @"DidResize"`)
  — the same notification the engine already handles after a window resize on
  macOS. The engine re-queries `[NSScreen mainScreen] frame` (which now
  returns the live bounds) and rebuilds its render targets. Touch injection
  reads the same live helpers at event time, so no separate coordinate cache
  needs invalidating.
* **Logging**: `SHIM scene resize ...`, `SHIM scene orientation ...` and a
  geometry snapshot (`SHIM scene screensize ...`) with window / screen /
  logical bounds, display scale and orientation.
* **External display**: `scene:willConnectToSession:` checks
  `session.role`; an external-display scene gets a plain window, a log line,
  and nothing else — no game windows attached, no virtual pad, no ProMotion
  request, no launch handoff. The main scene is unaffected.

### Debug channel

Two new `shim_input` commands (push a file to `Documents/shim_input.txt`):

| Command | Effect |
| --- | --- |
| `screensize` | log the current window / screen / logical bounds, display scale and orientation |
| `orient l\|p\|u\|d` | request a geometry update (landscape left / portrait / upside-down / landscape right) via `requestGeometryUpdateWithPreferences:` (iOS 16+, `respondsToSelector`-guarded); failure is logged, never fatal |

### Limits

* Resize support is verified statically and through the debug channel; a full
  on-device rotation / split-view run is deferred to the device-verification
  pass (card 15b).
* The engine's reaction to a mid-run resize depends on the engine: some
  rebuild render targets cleanly on `NSWindowDidResizeNotification`, others
  may need their own resize path. The shim provides the notification and the
  live bounds; whether a given engine redraws correctly is engine-specific.
## 17. Native crash reporting

Converted apps run under iOS, so a fault that used to produce a macOS crash
report now only leaves the system `.ips` file in the device's crash logs —
with no shim-side trace of where the fault happened. The shim now adds a
default crash report on both fault paths: hardware signals and uncaught ObjC
exceptions. The reporting is generic: it contains no app names, addresses or
private paths, and it never changes normal execution.

### Signal path (`shim/overrides/libSystem.m`)

A constructor installs a last-resort handler for the six fatal signals
(`SIGSEGV`, `SIGBUS`, `SIGABRT`, `SIGILL`, `SIGFPE`, `SIGTRAP`) with
`sigaltstack` + `SA_ONSTACK` + `SA_SIGINFO`, so the handler runs even when the
fault overflowed the thread stack. Games that install their own handlers keep
the existing behaviour: the shim's `sigaction` hook still wraps them as
`ShimFault` (logs, then delegates or falls through to the default action). The
default handler only fires when no handler was installed. When it does fire it:

* prints one `SHIM CRASH signal N (...) si_addr=... tid=... time=... pc=... lr=...`
  line to stderr and appends the same to `Documents/shim_crash.log` inside the
  app container (fixed name; created on first crash only);
* walks up to 32 frames through the frame-pointer chain and symbolises each
  with `dladdr` (module basename + relative offset + symbol name);
* restores `SIG_DFL` and re-raises the signal, so iOS still writes its `.ips`
  report and the process dies as it should — the crash is never swallowed.

The handler is async-signal-safe by construction: `write(2)` through the real
libc (the shim's own `open`/`stat`/`dladdr` overrides are bypassed via
`RealLibc`), no malloc, no locks, no Foundation. A crash inside the handler
itself is detected and the kernel's default action proceeds. Zero overhead
when nothing crashes: no file is touched and no behaviour changes.

### Exception path (`shim/overrides/AppKit.m`)

A constructor installs an uncaught-exception handler (`NSSetUncaughtExceptionHandler`)
that records the exception name, reason and `callStackSymbols` (up to 32
frames) to stderr and the same `Documents/shim_crash.log`, then chains to the
previous handler (if any) so nothing is swallowed and any app-installed
handler still runs. The exception still propagates exactly as before.

### Debug channel

Three `shim_input` commands (needs `Documents/shim_debug.txt`) deliberately
crash the process to verify the reporting end to end:

| Command | Effect |
| --- | --- |
| `crashsegv` | raise `SIGSEGV` (signal path) |
| `crashabort` | raise `SIGABRT` (signal path) |
| `crashexc` | throw an uncaught `NSException` (exception path) |

### Relationship to the system `.ips` and limits

* The system `.ips` crash report is still written — the shim restores the
  default action before re-raising, so nothing is lost; the shim report is
  additive evidence, not a replacement.
* `Documents/shim_crash.log` lives in the app container and is appended to;
  it is diagnostic evidence, not a permanent log — clear it between runs if
  you want a clean read.
* Frame walking uses the frame-pointer chain (async-signal-safe); engines
  compiled without frame pointers may yield fewer frames — the pc/lr pair is
  always recorded.
* On-device verification (crashsegv/crashabort/crashexc producing the report
  lines, the container file and a system `.ips`) is recorded per build in the
  private proof log.
## 18. Mod-platform service: the UGC bridge

Games that support user-generated content query a platform workshop service
through the Steam API. Without a Steam client those calls used to return the
generic zero stub, so the in-game "Extra Content" / mod UI stayed empty with
no diagnostic trail. `shim/steam/steam_api_stub.c` now answers the common
`ISteamUGC` queries with safe degradation and logs every answered slot.

### What the bridge does

* `vt_ugc` is a new vtable covering the inferred `ISteamUGC` v015 layout
  (slot indices are INFERRED from the Steamworks SDK header declaration
  order; they were not verified against a live client). Both
  `STEAMUGC_INTERFACE_VERSION015` (the version engines actually request,
  verified by string in the child-process binary) and `...021` map to it.
* Answered slots degrade safely: `GetNumSubscribedItems` -> 0,
  `GetSubscribedItems` -> 0, `GetItemState` -> 0 (none/not installed),
  `GetItemInstallInfo` / `GetItemDownloadInfo` -> false with zeroed out-params,
  `GetItemTitle` / `GetItemMetadata` / `GetQueryUGCResult` -> 0/NULL,
  `SubscribeItem` / `UnsubscribeItem` / `SetUserItemVote` -> 0,
  `DownloadItem` -> false, `CreateQueryUGCRequest` / `GetQueryUGCNumItems` ->
  0, `GetItemUpdateProgress` -> 0. Unknown slots keep the zero stub.
* Every answered slot logs once through `gs_log_slot(2, slot, ...)` (tag
  `ugc`), so a device run confirms or corrects the inferred mapping; the log
  line order on device reveals which slots the engine really calls.
* Pointer arguments are only written through when the existing `gs_ptr_ok()`
  check says they look like plausible user-space pointers, so a bogus handle
  can never corrupt the caller's memory.

### Behaviour and limits

* Startup and non-UGC paths are unchanged: unknown interfaces still fall
  back to the all-zero `vt_default`, and a process that never requests the
  UGC interface sees no difference.
* The bridge is generic: no app names, no private paths, no credentials.
* Slot indices are inference; the per-slot log is the correction channel.
  On-device verification (which slots fire, in what order) is recorded per
  build in the private proof log.

## 19. Capability & memory log truthfulness

The shim reports device capabilities and memory to the app through log lines
that must say what is actually true. Two classes of lines exist:

* **Truthful probes** log the value the caller receives. `supportsFamily` and
  `supportsTextureSampleCount` query the real Metal device
  (`[d supportsFamily:]` / `supportsTextureSampleCount:`) and log that value
  unchanged. The `SHIM Metal featureSet yes:` summary is built by querying the
  hooked methods after installation, so it lists exactly what callers see.
* **Deliberate overrides** are labelled. The macOS-family feature sets
  (`fs >= 10000`) do not exist on iOS; the engine asks for them during device
  capability detection. `shim/overrides/Metal.m` forces YES for that family so
  the app treats the GPU as macOS-class. The log line for a forced answer reads
  `override: force YES (macOS family; iOS GPU lacks it natively)` — it never
  quotes the underlying 0 with a contradictory "reporting 1" claim. The forced
  branch returns YES exactly as before; only the logged text changed, so the
  rendering behaviour is identical.

Memory reporting follows the same rule. When `SHIMReportedMemoryGB` is set
(`convert_app.py --report-memory-gb`), the override is active and every line
that carries the overridden value says `override` and prints the real value
beside it:

* `SHIM sysctl hw.memsize override: reporting N GB (real M GB)` (and the mib
  form) — `libSystem.m` intercepts `sysctlbyname` / `sysctl` for
  `hw.memsize` / `hw.physmem`.
* `SHIM reporting N GB of RAM override: NSProcessInfo physicalMemory forced via
  SHIMReportedMemoryGB` — `AppKit_RuntimeHooks.m` swaps
  `-[NSProcessInfo physicalMemory]`.

Without the plist key there is no override: the real sysctl value passes
through and no override line is logged. The `SHIM STATS` line is never an
override: `mem` is `task_info(TASK_VM_INFO).phys_footprint` and `avail` is
`os_proc_available_memory()` — both real measurements of the running process.

All capability/memory lines go through `SHIMLog` (off by default; on with
`Documents/shim_debug.txt`), the repo-wide logging rule. Static guards live in
`tools-linux/tests/test_log_truth.py`: log text matches the returned value,
overrides are labelled, real queries back the logged values, both override
trees stay byte-identical, and no app-specific content leaks in.

On-device verification (which lines appear, override labels present, summary
consistent with the per-call lines) is recorded per build in the private proof
log.

## 20. Dynamic-library loading: dlopen path redirects

The libc file-call redirects in `shim/overrides/libSystem.m` cover open/stat/access/...,
but a game that `dlopen()`s a library by absolute path never passes through them: dyld
resolves the path itself. Engines built for a virtualised file system hand `dlopen()` the same
prefixed paths they use for data (the `SHIMPathRedirects` keys); without a hook the loader
fails with "no such file" for every candidate path.

The shim now interposes `dlopen` and `dlopen_preflight` (`__DATA,__interpose` table in
`libSystem.m`). The interposed entry runs the path through the same `Redirect()` chain as the
libc file calls — SHIMPathRedirects, app-parent redirect, case-insensitive matching — then
hands the rewritten path to the real loader, resolved through the real libc so the shim never
re-enters its own entry. NULL or empty paths pass through untouched; the rewritten path lives
in a thread-local buffer so concurrent loads on different threads do not collide. Paths the
redirects do not recognise are passed through unchanged, so system-library loads are unaffected.

When a load fails, the interposed entry falls back to the bundle-internal copy: it takes
the basename of the requested path and tries `<bundle>/Frameworks/<basename>` first, then
`<bundle>/<basename>`, returning the first that loads. The bundle paths are handed to the
real loader directly, so the fallback never re-enters the redirect chain (no recursion),
and every attempt stays under the same re-entrancy guard. The fallback covers EVERY failed
`dlopen`/`dlopen_preflight`, not only redirected paths: an engine can hand `dlopen()` a
library name or path the redirect chain does not know (for example an extension gameplay
module), and without the fallback that failure would be silent -- the caller just gets NULL
and the module stays missing. The dyld-init and re-entrancy windows remain pure
pass-through: touching config or the file system is not safe there. Every entry and outcome
is traced to stderr while `Documents/shim_debug.txt` exists (`SHIM dlopen <stage>: in=...`,
stages: pass / redirected / direct / fallback-hit / fallback-miss and the preflight
counterparts); the traces carry paths only, no sensitive data.
`dlopen_preflight` gets the same treatment (it only probes; it never loads).

Static guards live in `tools-linux/tests/test_system_integrations.py`: the interpose table
exists in both override trees, the trees stay byte-identical, the real-loader resolution
never calls the shim's own interposed symbol, the fallback tries Frameworks/ before the
bundle root without re-entering the redirect chain, and the fallback is asserted on both
the redirected and the non-redirectable failure paths.

### dlsym interception (SHIMDlsymSlot)

Win32-emulation engines resolve libc functions by name with
`dlsym(RTLD_NEXT, "chdir"/"open"/...)`. The real libSystem sits earlier in the load
order than the shim dylib, so those lookups bind to the real libc and bypass every path
redirect above. Interposing `dlsym` itself would not help either: the lookup happens
before the shim's own code runs.

The shim instead rewrites one slot in the main executable. The converter stores the
executable's `_dlsym` lazy-pointer offset in Info.plist (`SHIMDlsymSlot`, hex string).
At load time a constructor (`ShimPatchGameDlsym`) resolves that offset from the main
image header and writes `shim_dlsym` into it. `shim_dlsym` answers the file functions
the redirect chain covers (open/fopen/stat/lstat/access/chdir/mkdir/rmdir/unlink/remove/
rename/readlink/realpath/statfs/opendir/freopen/utimes) from this dylib and forwards
everything else to the real `dlsym`, resolved through the real libc. All other images
keep their own bindings untouched, so the blast radius is one executable.

When `SHIMDlsymSlot` is absent the constructor is a no-op: apps that do not need the
hook are unaffected. The patched slot is logged to stderr (`SHIM dlsym slot patched:`)
so a launch log shows whether the hook armed.

### Virtual-root mapping

Engines whose Win32 layer addresses the asset tree as `/` build absolute paths like
`/Assets/...` (any top-level asset directory) that name the root of the original machine,
not anything on disk here. Without a mapping every probe fails with ENOENT.

`VirtualRootMap` (last link of `RedirectOnly`) maps such absolute paths onto the converted
layout: it skips real system roots (`/var/`, `/usr/`, `/System/`, ...) and paths that
already exist, then probes the data container (`Documents`, `Documents/Assets`) and the
bundle's platform-root subdirectories (`Contents/Resources`, `Contents/Assets`,
`Contents`); the first existing probe wins. Nothing matching falls back to a writable
default inside the container. This is what lets the chdir/open/stat chain resolve the
engine's virtual asset root on the device.

## References

- Upstream: <https://github.com/zorrobyte/macos-on-ios-public> (MIT), commit `c2562a33`
- xtool: <https://github.com/xtool-org/xtool>, Linux install: <https://xtool.sh/documentation/xtooldocs/installation-linux>
- Playport's Linux-only build notes: <https://github.com/playportdev/playport/blob/main/docs/decisions/0002-linux-only-build.md>
- pymobiledevice3: <https://github.com/doronz88/pymobiledevice3>
- LIEF: <https://lief.re/>
