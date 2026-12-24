# AGENTS.md — macos-on-ios

Run native arm64 macOS apps/games unmodified on iPad/iPhone via retagging + UIKit-backed shims.
Read README.md first; per-game notes in games/<game>/README.md.

## Status & Linux notes (2026-12-24)
- One real commercial game (own arm64 macOS copy, full 32.5 GB package) verified on iPad Pro 13" M5 (iPadOS 27.4): turn 8 in-game; ~19–20 fps native 2752×2064; ~42–45 fps at Render Scale 0.5 + MetalFX temporal.
- Linux conversion reads overrides from `tools-linux/shim/overrides/`; keep that dir in sync with `shim/overrides/`.
- Huge IPAs: sign with xtool, then install via `pymobiledevice3 apps install --streaming`.
- Diagnostic logs: os_log at INFO level (`OS_LOG_TYPE_INFO`) or NSLog; default-level os_log never reaches syslog.
- Only one game dir has a `run.sh`; the validated game has none.

## Rules
- No game files, saves, profiles, certificates or build outputs in git (.gitignore covers them).
- Game installs are read-only; the converter copies.
- Store-client, DRM, anti-tamper or license checks may be bypassed only for games the user personally
  owns and licensed through their own account; never for pirated or unlicensed copies. Do not include
  decrypted game binaries, keys, or code copied from Apple or games; game-specific bypass behaviour must
  stay behind a convert_app.py option.
- Verify on the device (console, crash stack, screenshot, HUD) before calling anything fixed.
- New macOS-only API: implement in shim/overrides/<Library>.m (generated stubs log what's missing).
- Game-specific behaviour starts behind a convert_app.py option; generalize it once a second game needs it.

## Loop
`games/<game>/run.sh [secs]` -> read `$T/<bundle-id>.console.log` (SHIM/STATS lines); crash stack is
printed automatically; game logs live in the app container (copy out with devicectl).
