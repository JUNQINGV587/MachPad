#!/usr/bin/env python3
"""Acceptance tests for the rebuild-shim pipeline (card: rebuild-shim).

Standalone — no pytest. The --help, positional-form, gap_for_lib and stub-kinds
checks run anywhere (they need no SDK). The checks that need the iOS toolchain or the
known-good IPAs (the handheld) print SKIP + reason when their inputs are
missing, instead of faking a PASS:

    python3 tests/test_rebuild_shim.py

Environment knobs (all optional):
  CONVERT_APP   path to convert_app.py          (default: ../convert_app.py)
  PYTHON        interpreter for subprocesses    (default: this interpreter;
                on the handheld use the pmd3 venv python — it has lief)
  GATE_BAD      libShim_AppKit.dylib from the BROKEN package (no reexports)
  GATE_REF      libShim_AppKit.dylib from the known-good package
  GATE_FIXED    libShim_AppKit.dylib from the fixed package
  REBUILD_IPA   known-good signed IPA (for the --dry-run step-order test)
  MINI_IPA      mini carrier IPA to validate (built by mini_carrier.py)
  MINI_SRC_IPA  source IPA whose bundle id MINI_IPA must match
                (default: REBUILD_IPA)
  DRY_OUT       scratch dir for the dry-run test (default: mkdtemp under /tmp)

Exit: 0 when every runnable check passes, 1 on any FAIL. SKIPs never fail.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)
CONVERT_APP = os.environ.get("CONVERT_APP", os.path.join(TOOLS, "convert_app.py"))
GATE = os.path.join(TOOLS, "shim_gate.py")
MINI = os.path.join(TOOLS, "mini_carrier.py")
PYTHON = os.environ.get("PYTHON", sys.executable)
GATE_BAD = os.environ.get("GATE_BAD", "")
GATE_REF = os.environ.get("GATE_REF", "")
GATE_FIXED = os.environ.get("GATE_FIXED", "")
REBUILD_IPA = os.environ.get("REBUILD_IPA", "")
MINI_IPA = os.environ.get("MINI_IPA", "")
MINI_SRC_IPA = os.environ.get("MINI_SRC_IPA", REBUILD_IPA)

EXPECTED_STEPS = ["gap", "compile", "gate", "swap", "sign", "mini",
                  "install-mini", "install-full", "smoke"]

results = []  # (name, "PASS"/"FAIL"/"SKIP", detail)


def record(name, status, detail=""):
    results.append((name, status, detail))
    print(f"[{status}] {name}" + (f": {detail}" if detail else ""))


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def skip_if_missing(name, *paths):
    for p in paths:
        if not p:
            record(name, "SKIP", "env var not set")
            return False
        if not os.path.exists(p):
            record(name, "SKIP", f"missing input: {p}")
            return False
    return True


# --- 1. --help lists the subcommand; positional conversion form unchanged ----

def test_help_lists_subcommand():
    name = "help-lists-rebuild-shim"
    r = run([PYTHON, CONVERT_APP, "--help"])
    if r.returncode != 0:
        record(name, "FAIL", f"--help exit {r.returncode}: {r.stderr[-400:]}")
        return
    if "rebuild-shim" in r.stdout:
        record(name, "PASS", "--help output contains 'rebuild-shim'")
    else:
        record(name, "FAIL", "--help output does not mention rebuild-shim")


def test_positional_form_still_parses():
    name = "positional-conversion-form-unparsed"
    r = run([PYTHON, CONVERT_APP, "/nonexistent.app", "/nonexistent-out.app", "com.example.test"])
    err = r.stderr
    if "the following arguments are required" in err or "invalid choice" in err:
        record(name, "FAIL", f"argparse rejected the positional form: {err[-400:]}")
    else:
        # any later failure (missing SDK/app) is fine; parsing must have succeeded
        record(name, "PASS", f"positional form parsed (later exit {r.returncode}, not an argparse error)")


# --- 2. gate: three real-file cases ------------------------------------------

def gate_case(label, new, ref, expect_pass, expect_mentions=()):
    name = f"gate-{label}"
    r = run([PYTHON, GATE, "--new", new, "--ref", ref, "--json"])
    if r.returncode not in (0, 1):
        record(name, "FAIL", f"gate CLI crashed (rc={r.returncode}): {(r.stderr or r.stdout)[-400:]}")
        return
    try:
        verdict = json.loads(r.stdout)
    except json.JSONDecodeError:
        record(name, "FAIL", f"gate CLI did not emit JSON: {r.stdout[-400:]}")
        return
    ok = (verdict["verdict"] == "PASS") == expect_pass
    detail = f"verdict={verdict['verdict']} failed={verdict['failed']}"
    for m in expect_mentions:
        blob = json.dumps(verdict)
        if m not in blob:
            ok = False
            detail += f" | expected mention of {m!r} in verdict, absent"
    record(name, "PASS" if ok else "FAIL", detail)


def test_gate_three_cases():
    if not skip_if_missing("gate-bad-vs-ref", GATE_BAD, GATE_REF):
        pass
    else:
        gate_case("bad-vs-ref", GATE_BAD, GATE_REF, expect_pass=False,
                  expect_mentions=("UIKit", "CoreGraphics"))
    if not skip_if_missing("gate-ref-vs-ref", GATE_REF):
        pass
    else:
        gate_case("ref-vs-ref", GATE_REF, GATE_REF, expect_pass=True)
    if not skip_if_missing("gate-fixed-vs-ref", GATE_FIXED, GATE_REF):
        pass
    else:
        gate_case("fixed-vs-ref", GATE_FIXED, GATE_REF, expect_pass=True)


# --- 3. mini carrier shape ----------------------------------------------------

def test_mini_shape():
    name = "mini-carrier-shape"
    if not skip_if_missing(name, MINI_IPA):
        return
    size = os.path.getsize(MINI_IPA)
    problems = []
    with zipfile.ZipFile(MINI_IPA) as zf:
        names = zf.namelist()
        prefixes = {"Payload/" + n.split("/")[1] + "/" for n in names
                    if n.startswith("Payload/") and "/" in n[8:]}
        if len(prefixes) != 1:
            problems.append(f"expected one Payload/<app>/ prefix, got {sorted(prefixes)}")
        prefix = next(iter(prefixes), None)
        if prefix:
            import plistlib
            try:
                plist = plistlib.loads(zf.read(prefix + "Info.plist"))
            except Exception as e:
                plist, problems = None, problems + [f"Info.plist unreadable: {e}"]
            if plist:
                exe = prefix + str(plist.get("CFBundleExecutable", ""))
                if exe not in names:
                    problems.append(f"main binary missing: {exe}")
                if not any(n.startswith(prefix + "Frameworks/") and n.endswith(".dylib") for n in names):
                    problems.append("no Frameworks/*.dylib present")
                if MINI_SRC_IPA and os.path.exists(MINI_SRC_IPA):
                    with zipfile.ZipFile(MINI_SRC_IPA) as src:
                        sprefix = src.namelist()
                        app = next((n for n in sprefix
                                    if n.startswith("Payload/") and n.endswith(".app/Info.plist")), None)
                        if app:
                            splist = plistlib.loads(src.read(app))
                            if splist.get("CFBundleIdentifier") != plist.get("CFBundleIdentifier"):
                                problems.append(
                                    f"bundle id mismatch: mini={plist.get('CFBundleIdentifier')} "
                                    f"source={splist.get('CFBundleIdentifier')}")
        if any("/Resources/" in n for n in names):
            problems.append("Resources/ present in mini carrier")
    if size > 40 * 1024 * 1024:
        problems.append(f"size {size} B > 40 MiB")
    if problems:
        record(name, "FAIL", "; ".join(problems))
    else:
        record(name, "PASS", f"{size} B, bundle {prefix}, exe+dylibs present, no Resources")


# --- 4. dry-run: step order, reexport flags, no side effects ------------------

def test_dry_run():
    name = "dry-run-step-order"
    if not skip_if_missing(name, REBUILD_IPA):
        return
    before = os.stat(REBUILD_IPA)
    dry_out = os.environ.get("DRY_OUT") or tempfile.mkdtemp(prefix="rebuild-shim-dry-")
    r = run([PYTHON, CONVERT_APP, "rebuild-shim", "AppKit", "--ipa", REBUILD_IPA,
             "--dry-run", "--out", dry_out])
    after = os.stat(REBUILD_IPA)
    out = r.stdout + r.stderr
    steps = re.findall(r"=== rebuild-shim: step (\d+)/9 (\S+)", out)
    ok = True
    detail = []
    if [s[1] for s in steps] != EXPECTED_STEPS:
        ok = False
        detail.append(f"step sequence {[s[1] for s in steps]} != {EXPECTED_STEPS}")
    for flag in ("-Wl,-reexport_framework,UIKit", "-Wl,-reexport_framework,CoreGraphics"):
        if flag not in out:
            ok = False
            detail.append(f"clang line lacks {flag}")
    if r.returncode != 0:
        ok = False
        detail.append(f"exit {r.returncode}, tail: {out[-500:]}")
    if (before.st_size, before.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
        ok = False
        detail.append("known-good IPA was modified by the dry run")
    if os.path.isdir(dry_out) and os.listdir(dry_out):
        ok = False
        detail.append(f"dry run wrote into {dry_out}: {os.listdir(dry_out)}")
    record(name, "PASS" if ok else "FAIL", "; ".join(detail) or "9 steps in order, both reexport flags present, IPA untouched, out dir empty")


def test_skip_gate_requires_reason():
    name = "skip-gate-requires-reason"
    if not skip_if_missing(name, REBUILD_IPA):
        return
    dry_out = os.environ.get("DRY_OUT") or tempfile.mkdtemp(prefix="rebuild-shim-dry-")
    r = run([PYTHON, CONVERT_APP, "rebuild-shim", "AppKit", "--ipa", REBUILD_IPA,
             "--dry-run", "--out", dry_out, "--skip-gate"])
    out = r.stdout + r.stderr
    if r.returncode != 0 and ("--reason" in out or "--skip-gate" in out):
        record(name, "PASS", f"exit {r.returncode}, message names --reason")
    else:
        record(name, "FAIL", f"exit {r.returncode}, out: {out[-400:]}")


def test_gap_for_lib_version_folder():
    name = "gap-for-lib-version-folder"
    code = (
        "import importlib.util, sys;"
        "spec = importlib.util.spec_from_file_location('ca', " + repr(CONVERT_APP) + ");"
        "mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod);"
        "missing = {'/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit': "
        "{'_OBJC_CLASS_$_NSBox', '_NSRectFill'}};"
        "foreign = {'/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit': "
        "{'/System/Library/Frameworks/UIKit.framework/UIKit'}};"
        "m, f = mod.gap_for_lib(missing, foreign, 'AppKit');"
        "sys.exit(0 if m == {'_OBJC_CLASS_$_NSBox', '_NSRectFill'} and "
        "f == {'/System/Library/Frameworks/UIKit.framework/UIKit'} else 1)"
    )
    r = run([PYTHON, "-c", code])
    if r.returncode == 0:
        record(name, "PASS", "Versions/C-keyed gap found via lib-name lookup (a Versions/A exact-path lookup misses it)")
    else:
        record(name, "FAIL", f"exit {r.returncode}: {(r.stderr or r.stdout)[-300:]}")


# --- 5. rebuild-shim stub kinds keyed by symbol (pure Python, no SDK) ---------

def test_stub_kinds_keyed_by_symbol():
    """Regression: the rebuild-shim path handed classify()'s {(lib, sym): kind}
    dict to build_shim, but gen_stub_source looks kinds up by symbol name, so
    every missing symbol (including NSString constants) fell back to a func
    stub. The remap must key by symbol and keep the data/func values."""
    name = "stub-kinds-keyed-by-symbol"
    if TOOLS not in sys.path:
        sys.path.insert(0, TOOLS)  # so convert_app's `from toolchain import ...` resolves
    import importlib.util
    spec = importlib.util.spec_from_file_location("convert_app_under_test", CONVERT_APP)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    # --mac-app-shaped gap: kinds keyed by the app's real dependency lib path,
    # deliberately different from any synthetic path the pipeline would build.
    missing = {"_NSWindowWillCloseNotification", "_NSRectFill"}
    libpath = "/SomeOther/Mac/AppKit.framework/Versions/B/AppKit"
    kinds = {(libpath, "_NSWindowWillCloseNotification"): "data",
             (libpath, "_NSRectFill"): "func"}
    problems = []
    mapped = mod.kinds_by_symbol(kinds, missing)
    if mapped != {"_NSWindowWillCloseNotification": "data", "_NSRectFill": "func"}:
        problems.append(f"kinds_by_symbol remap wrong: {mapped}")
    src = mod.gen_stub_source("AppKit", missing, mapped, set())
    if not re.search(r'NSString \*shim_d\d+ __asm__\("_NSWindowWillCloseNotification"\) = @"NSWindowWillCloseNotification";', src):
        problems.append("notification constant not emitted as an NSString data stub")
    if not re.search(r'void \*shim_f\d+\(void\) __asm__\("_NSRectFill"\);', src):
        problems.append("function symbol not emitted as a void* function stub")
    # negative control (updated by card t37k): the old bug shape (tuple-keyed
    # kinds) must no longer silently demote the constant to a func stub —
    # gen_stub_source now falls back to the naming heuristic for missing kinds.
    bad = mod.gen_stub_source("AppKit", missing, kinds, set())
    if not re.search(r'NSString \*shim_d\d+ __asm__\("_NSWindowWillCloseNotification"\) = @"NSWindowWillCloseNotification";', bad):
        problems.append("defense: tuple-keyed kinds were not caught by the missing-kind heuristic")
    if not re.search(r'void \*shim_f\d+\(void\) __asm__\("_NSRectFill"\);', bad):
        problems.append("defense: plain function still emits a func stub under the heuristic")
    record(name, "PASS" if not problems else "FAIL",
           "; ".join(problems) or "sym-keyed remap keeps data/func; NSString constant and function stub shapes correct")


def test_shim_gate_symbol_kinds():
    """Card t37k: gate symbol-kind check on synthesized dylibs + the
    gen_stub_source missing-kind fallback (tests/test_shim_gate.py)."""
    if HERE not in sys.path:
        sys.path.insert(0, HERE)
    import test_shim_gate
    test_shim_gate.run(record)


def main():
    test_help_lists_subcommand()
    test_positional_form_still_parses()
    test_gate_three_cases()
    test_mini_shape()
    test_dry_run()
    test_skip_gate_requires_reason()
    test_gap_for_lib_version_folder()
    test_stub_kinds_keyed_by_symbol()
    test_shim_gate_symbol_kinds()
    failed = [n for n, s, _ in results if s == "FAIL"]
    skipped = [n for n, s, _ in results if s == "SKIP"]
    print(f"\n{len(results) - len(failed) - len(skipped)} passed, {len(failed)} failed, {len(skipped)} skipped")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
