# Contributing

MachPad is a general macOS-on-iOS conversion toolchain and shim library. Contributions must keep the public repository app-agnostic.

## Content boundary

Everything published here (files, commits, issues, pull requests, reviews, releases and repository metadata) must stay true for any macOS app. Describe capabilities, not a particular app:

- Prefer general wording: "the converter", "the shim", "the audio bridge", "an app that opens a modal window".
- Do not mention a specific app's name, publisher or store, DLC, asset-format identifiers, screenshots, logs, saves, internal paths or private ticket details.
- Litmus test: replace the app with a different one. If the statement, code or test is no longer true, it is app-specific; keep it in your own notes instead.

For an app-specific bug, contribute a minimal generic reproduction or a generic capability request (for example, "pointer events to a button in a window opened by code"). Maintainers may keep detailed evidence in a private tracker and link a generic summary without identifiers.

## Before you publish

- Treat every commit message, issue, pull request description, comment and release note as public.
- Do not include credentials, certificates, provisioning profiles, personal account identifiers, private paths, or build outputs (IPAs, app bundles).
- Verify from a clean clone: the public tree must build and run using only tracked files. Do not depend on local scripts, blocklists, mounts or absolute paths.
- Before every commit (including amends and merges), review the staged diff and commit message for scope, content-boundary and clean-clone compliance, then run the available checks. Record both in the commit message with `Discipline-Review: <what was reviewed / conclusion>` and `Process-Scan: <checks run and result>` trailers.

## Reporting

Use the issue templates when available. For security or content-boundary concerns, contact the maintainer privately instead of pasting a public reproduction.
