# AGENTS.md — macos-on-ios

Run native arm64 macOS apps/games unmodified on iPad/iPhone via retagging + UIKit-backed shims.
Read README.md first; per-game notes in games/<game>/README.md.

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
