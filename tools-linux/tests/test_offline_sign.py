#!/usr/bin/env python3
"""Acceptance tests for offline rcodesign signing + wireless device discovery
(card: wifi-sign).

Standalone — no pytest needed; every test_* function is also pytest-collectible:

    python3 tests/test_offline_sign.py
    python3 -m pytest tests/test_offline_sign.py -q

Everything runs on synthetic fixtures under a temp dir with a fake HOME: no
device, no network, no real credentials. Fixture names are generic
(com.example.*, XTL-EXAMPLETEAM) — no app/publisher/person specifics.

Exit: 0 when every check passes, 1 on any FAIL.
"""
import argparse
import contextlib
import io
import os
import plistlib
import stat
import subprocess
import sys
import tempfile
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)
CONVERT_APP = os.environ.get("CONVERT_APP", os.path.join(TOOLS, "convert_app.py"))

# --- synthetic constants (generic names only) ---------------------------------
TEAM = "XTL-EXAMPLETEAM"
BID = "com.example.wireless"
UDID_OK = "00008100-0000000000000000"
UDID_BAD = "00008100-000000000000000"  # 15 hex chars: must be rejected
PEM = b"-----BEGIN FAKE KEY-----\nQUJD\n-----END FAKE KEY-----\n"
DER = b"\x30\x82\x01\x22fake-der-bytes"
ENTS = {"application-identifier": f"{TEAM}.{BID}", "get-task-allow": True}
ENTS_XML = plistlib.dumps({"Entitlements": ENTS}, fmt=plistlib.FMT_XML)
# binary-profile shape: non-XML bytes around the XML plist
PROFILE_BLOB = b"\x00\x01junk" + ENTS_XML + b"junk\x02"

results = []  # (name, "PASS"/"FAIL", detail)


def record(name, status, detail=""):
    results.append((name, status, detail))
    print(f"[{status}] {name}" + (f": {detail}" if detail else ""))


@contextlib.contextmanager
def env_vars(**kw):
    """Set/clear env vars for the block, restoring the previous state."""
    saved = {k: os.environ.get(k) for k in kw}
    try:
        for k, v in kw.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        yield
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


_ca_cache = {}


def load_ca():
    """Load convert_app.py in-process (repo convention: importlib with TOOLS on
    sys.path so its toolchain imports resolve)."""
    if "ca" not in _ca_cache:
        if TOOLS not in sys.path:
            sys.path.insert(0, TOOLS)
        import importlib.util
        spec = importlib.util.spec_from_file_location("convert_app_under_test", CONVERT_APP)
        mod = importlib.util.module_from_spec(spec)
        _ca_cache["ca"] = mod
        spec.loader.exec_module(mod)
    return _ca_cache["ca"]


def make_a(**over):
    ns = argparse.Namespace(
        rcodesign=None, sign_key=None, sign_cert=None, sign_profile=None,
        sign_entitlements=None, signer="auto", xtool=None, udid=None,
        pmd_python="/nonexistent-pmd3-python", no_install=True,
        out=None, ipa=None,
    )
    for k, v in over.items():
        setattr(ns, k, v)
    return ns


def make_ctx(out, ipa):
    return {"out": out, "ipa": ipa, "app_prefix": "Payload/App.app/"}


def make_ipa(path):
    """Synthetic known-good IPA: Payload/App.app/{Info.plist, App, profile}."""
    info = plistlib.dumps({"CFBundleExecutable": "App", "CFBundleIdentifier": BID,
                           "CFBundleName": "ExampleApp"})
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("Payload/App.app/Info.plist", info)
        z.writestr("Payload/App.app/App", b"\xcf\xfa\xed\xfe" + b"\x00" * 60)
        z.writestr("Payload/App.app/embedded.mobileprovision", PROFILE_BLOB)
    return path


def make_team_file(home, team=TEAM, pem=PEM, der=DER):
    d = os.path.join(home, ".config", "xtool", "data")
    os.makedirs(d, exist_ok=True)
    p = os.path.join(d, team)
    with open(p, "wb") as f:
        plistlib.dump({"privateKey": {"data": pem}, "certificate": der}, f)
    return p


def make_rcodesign_stub(directory, fail_rc=0):
    """Fake rcodesign: a python script (shebang = the test interpreter, so it
    runs under any PATH) that records argv next to itself, checks the app dir
    already carries embedded.mobileprovision, writes _CodeSignature/CodeResources."""
    os.makedirs(directory, exist_ok=True)
    p = os.path.join(directory, "rcodesign")
    NL = chr(10)
    body = "#!" + sys.executable + NL
    body += "import os, sys" + NL
    body += "NL = chr(10)" + NL
    body += "here = os.path.dirname(os.path.abspath(__file__))" + NL
    body += "argv = sys.argv[1:]" + NL
    body += "with open(os.path.join(here, 'rec.txt'), 'w') as fh:" + NL
    body += "    fh.write(NL.join(argv) + NL)" + NL
    if fail_rc:
        body += "sys.exit(" + str(fail_rc) + ")" + NL
    else:
        body += "app = argv[1]" + NL
        body += "if not os.path.isfile(os.path.join(app, 'embedded.mobileprovision')):" + NL
        body += "    print('no profile injected', file=sys.stderr)" + NL
        body += "    sys.exit(3)" + NL
        body += "os.makedirs(os.path.join(app, '_CodeSignature'), exist_ok=True)" + NL
        body += "with open(os.path.join(app, '_CodeSignature', 'CodeResources'), 'w') as fh:" + NL
        body += "    fh.write('fake-signature')" + NL
        body += "sys.exit(0)" + NL
    with open(p, "w") as f:
        f.write(body)
    os.chmod(p, 0o755)
    return p


@contextlib.contextmanager
def captured():
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        yield buf


# --- a. --help lists the signing flags ----------------------------------------

def test_help_lists_signing_flags():
    name = "help-lists-signing-flags"
    problems = []
    r = subprocess.run([sys.executable, CONVERT_APP, "rebuild-shim", "--help"],
                       capture_output=True, text=True)
    out = r.stdout + r.stderr
    if r.returncode != 0:
        problems.append(f"--help exited rc={r.returncode}")
    for flag in ("--signer", "--rcodesign", "--sign-key", "--sign-cert",
                 "--sign-profile", "--sign-entitlements"):
        if flag not in out:
            problems.append(f"missing {flag} in --help")
    if "PYMOBILEDEVICE3_UDID" not in out:
        problems.append("--udid help does not mention the PYMOBILEDEVICE3_UDID fallback")
    if "auto" not in out or "offline" not in out or "xtool" not in out:
        problems.append("--signer choices not documented in --help")
    record(name, "PASS" if not problems else "FAIL", "; ".join(problems))
    assert not problems, "; ".join(problems)


# --- b. team key file scan under a fake HOME -----------------------------------

def test_team_key_scan():
    name = "team-key-scan"
    problems = []
    mod = load_ca()
    with tempfile.TemporaryDirectory() as tmp:
        good = make_team_file(tmp)
        with open(os.path.join(tmp, ".config", "xtool", "data", "junk.bin"), "wb") as f:
            f.write(b"not a plist at all")  # parse failure: skipped
        d = os.path.join(tmp, ".config", "xtool", "data")
        with open(os.path.join(d, "incomplete.plist"), "wb") as f:
            plistlib.dump({"privateKey": {"data": PEM}}, f)  # no certificate: skipped
        hits = mod._scan_team_key_files(tmp)
        if [p for p, _, _ in hits] != [good]:
            problems.append(f"expected exactly one hit {good}, got {[p for p, _, _ in hits]}")
        elif hits[0][1] != PEM or hits[0][2] != DER:
            problems.append("hit carries wrong pem/der bytes")
        empty = mod._scan_team_key_files(os.path.join(tmp, "no-such-home"))
        if empty != []:
            problems.append("missing data dir must scan to []")
    record(name, "PASS" if not problems else "FAIL", "; ".join(problems))
    assert not problems, "; ".join(problems)


# --- c. profile entitlements extraction + default material sources ------------

def test_profile_entitlements_and_default_sources():
    name = "profile-entitlements-and-default-sources"
    problems = []
    mod = load_ca()
    got = mod._profile_entitlements(PROFILE_BLOB)
    if got != ENTS:
        problems.append(f"entitlements mismatch: {got}")
    try:
        mod._profile_entitlements(b"junk with no plist at all")
        problems.append("junk profile must raise RebuildFail")
    except mod.RebuildFail:
        pass
    with tempfile.TemporaryDirectory() as tmp:
        home = os.path.join(tmp, "home")
        os.makedirs(home)
        make_team_file(home)
        stub = os.path.join(tmp, "bin")
        make_rcodesign_stub(stub)
        ipa = make_ipa(os.path.join(tmp, "fixture.ipa"))
        a = make_a()
        ctx = make_ctx(os.path.join(tmp, "out"), ipa)
        with env_vars(HOME=home, PATH=stub):
            signer, info = mod._resolve_signer(ctx, a)
        if signer != "offline":
            problems.append("expected offline resolution, got " + str(signer) + ": " + str(info.get("reason")))
        if info["profile"][0] != "ipa" or info["profile_bytes"] != PROFILE_BLOB:
            problems.append("profile was not taken from the IPA")
        if info["ents"] is None or info["ents"][0] != "profile" or info["ents"][1] != ENTS:
            problems.append("entitlements were not extracted from the profile")
        if info["key"][0] != "team":
            problems.append("key/cert were not taken from the team key file")
        if os.path.exists(os.path.join(tmp, "out")):
            problems.append("_resolve_signer must not write anything (dry-safe)")
    record(name, "PASS" if not problems else "FAIL", "; ".join(problems))
    assert not problems, "; ".join(problems)


# --- d. _offline_sign end to end with a fake rcodesign -------------------------

def test_offline_sign_end_to_end():
    name = "offline-sign-end-to-end"
    problems = []
    mod = load_ca()
    with tempfile.TemporaryDirectory() as tmp:
        home = os.path.join(tmp, "home")
        os.makedirs(home)
        make_team_file(home)
        stubdir = os.path.join(tmp, "bin")
        make_rcodesign_stub(stubdir)
        out = os.path.join(tmp, "out")
        os.makedirs(out)
        ipa = make_ipa(os.path.join(tmp, "fixture.ipa"))
        a = make_a()
        ctx = make_ctx(out, ipa)
        dest = None
        with env_vars(HOME=home, PATH=stubdir):
            signer, info = mod._resolve_signer(ctx, a)
            ctx["signer"], ctx["sign_info"] = signer, info
            ctx["rcodesign_path"] = info["rcodesign"]
            if signer != "offline":
                problems.append("setup: expected offline, got " + str(signer))
            else:
                mod._materialize_signing(ctx)
                dest = os.path.join(out, "signed.ipa")
                mod._offline_sign(ctx, ipa, dest, "test")
        if dest is None:
            record(name, "FAIL", "; ".join(problems) or "setup failed")
            assert not problems, "; ".join(problems)
        # materialized key material is 0600
        for mat in ("sign-key.pem", "sign-cert.der"):
            p = os.path.join(out, "signing", mat)
            if not os.path.isfile(p):
                problems.append(mat + " not materialized")
            elif stat.S_IMODE(os.stat(p).st_mode) != 0o600:
                problems.append(mat + " is not 0600")
        ents_p = os.path.join(out, "signing", "entitlements.plist")
        if not os.path.isfile(ents_p):
            problems.append("entitlements.plist not materialized")
        else:
            with open(ents_p, "rb") as f:
                if plistlib.load(f) != ENTS:
                    problems.append("materialized entitlements.plist differs from the profile dict")
        # dest IPA contents
        with zipfile.ZipFile(dest) as z:
            names = z.namelist()
            if not any(n.startswith("Payload/") for n in names):
                problems.append("dest has no Payload/ members")
            if any(not n.startswith("Payload/") for n in names):
                problems.append("dest carries members outside Payload/")
            for need in ("Payload/App.app/embedded.mobileprovision",
                         "Payload/App.app/_CodeSignature/CodeResources",
                         "Payload/App.app/Info.plist", "Payload/App.app/App"):
                if need not in names:
                    problems.append("dest missing " + need)
            prof = z.read("Payload/App.app/embedded.mobileprovision")
        if prof != PROFILE_BLOB:
            problems.append("injected profile differs from the source bytes")
        # argv recorded by the fake rcodesign
        rec = open(os.path.join(stubdir, "rec.txt")).read().splitlines()
        if rec[0] != "sign" or not rec[1].endswith("Payload/App.app"):
            problems.append("unexpected argv head: " + str(rec[:2]))
        if not os.path.isabs(rec[1]):
            problems.append("app path passed to rcodesign is not absolute")
        for flag, val in (("--pem-file", os.path.join(out, "signing", "sign-key.pem")),
                          ("--certificate-der-file", os.path.join(out, "signing", "sign-cert.der")),
                          ("--entitlements-xml-file", ents_p)):
            if flag not in rec:
                problems.append(flag + " missing from argv")
            elif rec[rec.index(flag) + 1] != val:
                problems.append(flag + " points at " + rec[rec.index(flag) + 1] + ", expected " + val)
        if "--timestamp-url" not in rec or rec[rec.index("--timestamp-url") + 1] != "none":
            problems.append("--timestamp-url none missing from argv")
        # log + staging cleanup
        if not os.path.isfile(os.path.join(out, "sign-test.log")):
            problems.append("sign-test.log missing")
        if os.path.exists(os.path.join(out, "sign-test-staging")):
            problems.append("staging dir not removed")
        # failure path: rcodesign non-zero -> RebuildFail naming the rc
        stubdir2 = os.path.join(tmp, "bin-bad")
        make_rcodesign_stub(stubdir2, fail_rc=7)
        ctx2 = dict(ctx, rcodesign_path=os.path.join(stubdir2, "rcodesign"))
        try:
            with env_vars(HOME=home):
                mod._offline_sign(ctx2, ipa, os.path.join(out, "signed-bad.ipa"), "bad")
            problems.append("rcodesign rc=7 must raise RebuildFail")
        except mod.RebuildFail as e:
            if "rc=7" not in str(e):
                problems.append("RebuildFail does not name rc=7: " + str(e))
    record(name, "PASS" if not problems else "FAIL", "; ".join(problems))
    assert not problems, "; ".join(problems)


# --- e. signer resolution: auto / offline / xtool -------------------------------

def test_signer_resolution():
    name = "signer-resolution"
    problems = []
    mod = load_ca()
    with tempfile.TemporaryDirectory() as tmp:
        home = os.path.join(tmp, "home")
        os.makedirs(home)
        make_team_file(home)
        stub = os.path.join(tmp, "bin")
        make_rcodesign_stub(stub)
        ipa = make_ipa(os.path.join(tmp, "fixture.ipa"))
        ctx = make_ctx(os.path.join(tmp, "out"), ipa)
        # (a) every material resolves -> auto picks offline
        with env_vars(HOME=home, PATH=stub):
            signer, info = mod._resolve_signer(ctx, make_a())
        if signer != "offline":
            problems.append("(a) expected offline, got " + str(signer) + ": " + str(info.get("reason")))
        # (b) no rcodesign anywhere -> auto falls back to xtool and says why
        with env_vars(HOME=home, PATH=""):
            signer, info = mod._resolve_signer(ctx, make_a())
        if signer != "xtool":
            problems.append("(b) expected xtool fallback, got " + str(signer))
        if "rcodesign not found" not in info["reason"]:
            problems.append("(b) reason does not name rcodesign: " + info["reason"])
        # (c) explicit --signer offline without rcodesign -> stays offline with
        #     a clear note; never a silent fallback to xtool
        with env_vars(HOME=home, PATH=""):
            signer, info = mod._resolve_signer(ctx, make_a(signer="offline"))
        if signer != "offline":
            problems.append("(c) explicit offline must stay offline, got " + str(signer))
        if "rcodesign" not in info["reason"]:
            problems.append("(c) reason does not name rcodesign: " + str(info["reason"]))
        # (d) two team key files -> auto refuses to guess, asks for explicit args
        make_team_file(home, team=TEAM + "2")
        with env_vars(HOME=home, PATH=stub):
            signer, info = mod._resolve_signer(ctx, make_a())
        if signer != "xtool":
            problems.append("(d) ambiguous team files must not auto-pick offline, got " + str(signer))
        if not any("multiple team key files" in n for n in info["notes"]):
            problems.append("(d) notes do not ask for explicit --sign-key/--sign-cert: " + str(info["notes"]))
        # (e) explicit --sign-key/--sign-cert override the team scan
        pem_p = os.path.join(tmp, "k.pem")
        der_p = os.path.join(tmp, "c.der")
        open(pem_p, "wb").write(PEM)
        open(der_p, "wb").write(DER)
        with env_vars(HOME=home, PATH=stub):
            signer, info = mod._resolve_signer(
                ctx, make_a(sign_key=pem_p, sign_cert=der_p))
        if signer != "offline" or info["key_desc"] != pem_p or info["cert_desc"] != der_p:
            problems.append("(e) explicit key/cert not used: " + str(signer) + " " + str(info.get("key_desc")))
        # (f) partial --sign-key pair -> note, team file used for both
        #     (fresh home: the (d) step left two team files behind on purpose)
        with tempfile.TemporaryDirectory() as tmp2:
            home2 = os.path.join(tmp2, "home")
            os.makedirs(home2)
            make_team_file(home2)
            with env_vars(HOME=home2, PATH=stub):
                with captured() as cap:
                    signer, info = mod._resolve_signer(ctx, make_a(sign_key=pem_p))
                if "partial pair" not in cap.getvalue():
                    problems.append("(f) partial --sign-key pair did not print the note")
                if info["key"] is None or info["key"][0] != "team":
                    problems.append("(f) partial pair did not fall back to the team key file")
    record(name, "PASS" if not problems else "FAIL", "; ".join(problems))
    assert not problems, "; ".join(problems)


# --- f. device discovery: --udid, env fallback, invalid env ---------------------

def test_udid_discovery():
    name = "udid-discovery"
    problems = []
    mod = load_ca()
    # (a) explicit --udid wins, nothing else is touched
    a = make_a(udid=UDID_OK, pmd_python="/nonexistent-pmd3-python")
    missing = []
    with captured() as cap:
        mod._discover_device(a, False, missing)
    if ("device: " + UDID_OK + " (--udid)") not in cap.getvalue():
        problems.append("(a) explicit --udid line wrong: " + repr(cap.getvalue()))
    if missing:
        problems.append("(a) unexpected missing: " + str(missing))
    # (b) usbmux unusable -> PYMOBILEDEVICE3_UDID adopted (wireless RemotePairing)
    a = make_a()
    a.pmd = [a.pmd_python, "-m", "pymobiledevice3"]
    missing = []
    with env_vars(PYMOBILEDEVICE3_UDID=UDID_OK, PYMOBILEDEVICE3_REMOTEPAIRING=None):
        with captured() as cap:
            ok = mod._discover_device(a, False, missing)
        out = cap.getvalue()
    if not ok or a.udid != UDID_OK:
        problems.append("(b) env UDID not adopted: " + str(a.udid))
    if ("device: " + UDID_OK + " (PYMOBILEDEVICE3_UDID; wireless RemotePairing)") not in out:
        problems.append("(b) env device line wrong: " + repr(out))
    if "PYMOBILEDEVICE3_REMOTEPAIRING=1" not in out:
        problems.append("(b) missing REMOTEPAIRING=1 hint")
    if missing:
        problems.append("(b) unexpected missing: " + str(missing))
    # (c) REMOTEPAIRING already 1 -> adopted without the hint
    a = make_a()
    a.pmd = [a.pmd_python, "-m", "pymobiledevice3"]
    with env_vars(PYMOBILEDEVICE3_UDID=UDID_OK, PYMOBILEDEVICE3_REMOTEPAIRING="1"):
        with captured() as cap:
            mod._discover_device(a, False, [])
        out = cap.getvalue()
    if "PYMOBILEDEVICE3_REMOTEPAIRING=1" in out:
        problems.append("(c) hint printed although REMOTEPAIRING=1")
    # (d) invalid env UDID rejected; missing names all three sources
    a = make_a()
    a.pmd = [a.pmd_python, "-m", "pymobiledevice3"]
    missing = []
    with env_vars(PYMOBILEDEVICE3_UDID=UDID_BAD):
        with captured() as cap:
            ok = mod._discover_device(a, False, missing)
        out = cap.getvalue()
    if ok or a.udid is not None:
        problems.append("(d) invalid env UDID must be rejected: " + str(a.udid))
    if "not a valid UDID" not in out:
        problems.append("(d) invalid-env note missing: " + repr(out))
    if not missing or not all(s in missing[0] for s in
                              ("--udid", "PYMOBILEDEVICE3_UDID", "PYMOBILEDEVICE3_REMOTEPAIRING=1")):
        problems.append("(d) missing entry must name all sources: " + str(missing))
    # (e) dry-run: env UDID still printed; without env, discovery deferred
    a = make_a()
    a.pmd = [a.pmd_python, "-m", "pymobiledevice3"]
    with env_vars(PYMOBILEDEVICE3_UDID=UDID_OK):
        with captured() as cap:
            mod._discover_device(a, True, [])
        if ("device: " + UDID_OK + " (PYMOBILEDEVICE3_UDID; wireless RemotePairing)") not in cap.getvalue():
            problems.append("(e) dry-run did not print the env device line")
    a = make_a()
    a.pmd = [a.pmd_python, "-m", "pymobiledevice3"]
    with env_vars(PYMOBILEDEVICE3_UDID=None):
        with captured() as cap:
            mod._discover_device(a, True, [])
        if "dry-run does not touch the device" not in cap.getvalue():
            problems.append("(e) dry-run deferral line missing")
    record(name, "PASS" if not problems else "FAIL", "; ".join(problems))
    assert not problems, "; ".join(problems)


# --- g. preflight: offline + --no-install needs no device/xtool ------------------

def test_preflight_offline_no_install():
    name = "preflight-offline-no-install"
    problems = []
    mod = load_ca()
    with tempfile.TemporaryDirectory() as tmp:
        home = os.path.join(tmp, "home")
        os.makedirs(home)
        make_team_file(home)
        stub = os.path.join(tmp, "bin")
        make_rcodesign_stub(stub)
        out = os.path.join(tmp, "out")
        os.makedirs(out)
        ipa = make_ipa(os.path.join(tmp, "fixture.ipa"))
        a = make_a(out=out, ipa=ipa, no_install=True)
        ctx = make_ctx(out, ipa)
        with env_vars(HOME=home, PATH=stub):
            with captured() as cap:
                mod._preflight(ctx, a, False)
            out_txt = cap.getvalue()
        if "signer: offline" not in out_txt:
            problems.append("preflight did not report signer: offline")
        if "device: not needed" not in out_txt:
            problems.append("preflight demanded a device under --no-install + offline")
        if "xtool: not needed (signer=offline)" not in out_txt:
            problems.append("preflight still required xtool under offline signing")
        if os.path.exists(os.path.join(out, "signing")):
            problems.append("preflight must not materialize signing materials")
    record(name, "PASS" if not problems else "FAIL", "; ".join(problems))
    assert not problems, "; ".join(problems)


def main():
    tests = [(k, v) for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for _, fn in tests:
        try:
            fn()
        except Exception as e:
            record(fn.__name__, "FAIL", "exception: " + repr(e))
            failed += 1
    print("\n" + str(len(tests) - failed) + "/" + str(len(tests)) + " checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
