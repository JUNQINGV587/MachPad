#!/usr/bin/env python3
"""Mini carrier: a same-bundle-id micro IPA for fast pre-install smoke (rebuild-shim step 6).

Built from a full (converted) IPA: main Mach-O executable + Frameworks/*.dylib +
Info.plist only — no Resources, no game assets, no Mac root. Same bundle id and
same app directory name as the source, so installing it is an update of the same
App ID slot (never a new App ID) and the data container is untouched.

Dependency status: pure stdlib (zipfile + plistlib); no LIEF, no device tools.

usage:
  python3 mini_carrier.py --ipa <full.ipa> --out <mini.ipa> [--max-mb 40]

Also importable: build_mini(ipa, out, max_mb=40) -> report dict.
"""
import argparse
import os
import plistlib
import sys
import zipfile

DEFAULT_MAX_MB = 40


class MiniError(Exception):
    pass


def find_app_prefix(zf):
    """The 'Payload/<Name>.app/' prefix of the single app inside an IPA."""
    seen = set()
    for name in zf.namelist():
        if not name.startswith("Payload/"):
            continue
        rest = name[len("Payload/"):]
        if "/" in rest:
            app = rest.split("/", 1)[0]
            if app.endswith(".app"):
                if app in seen:
                    continue
                seen.add(app)
                return "Payload/" + app + "/"
    raise MiniError("no Payload/<Name>.app/ entry in the IPA")


def build_mini(ipa_path, out_path, max_mb=DEFAULT_MAX_MB):
    """Extract exe + Frameworks/*.dylib + Info.plist from ipa_path into a new mini IPA.

    Returns a report dict {bundle_id, exe, dylibs, app_dir, out, size_bytes, source_size}.
    Raises MiniError when the layout is wrong or the result would exceed max_mb.
    """
    if not os.path.isfile(ipa_path):
        raise MiniError("known-good IPA not found: %s" % ipa_path)
    source_size = os.path.getsize(ipa_path)
    with zipfile.ZipFile(ipa_path) as zf:
        prefix = find_app_prefix(zf)
        try:
            plist = plistlib.loads(zf.read(prefix + "Info.plist"))
        except KeyError:
            raise MiniError("no %sInfo.plist" % prefix)
        exe = plist.get("CFBundleExecutable")
        if not exe:
            raise MiniError("Info.plist has no CFBundleExecutable")
        wanted = {}
        for info in zf.infolist():
            n = info.filename
            if not n.startswith(prefix) or n == prefix or n.endswith("/"):
                continue
            rel = n[len(prefix):]
            if rel == "Info.plist" or rel == exe:
                wanted[n] = info
            elif rel.startswith("Frameworks/") and rel.endswith(".dylib") and rel.count("/") == 1:
                wanted[n] = info  # top-level Frameworks/*.dylib only
        if not any(k[len(prefix):] == exe for k in wanted):
            raise MiniError("main executable %r not found under %s" % (exe, prefix))
        # Copy the wanted entries verbatim (same dir name, same bundle id, same Info.plist).
        os.makedirs(os.path.dirname(os.path.abspath(out_path)) or ".", exist_ok=True)
        if os.path.exists(out_path):
            os.remove(out_path)
        with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED) as out:
            for n, info in sorted(wanted.items()):
                out.writestr(n, zf.read(n))
    size = os.path.getsize(out_path)
    if size > max_mb * 1024 * 1024:
        os.remove(out_path)
        raise MiniError("mini IPA %d bytes exceeds --max-mb %d (%s)" % (size, max_mb, out_path))
    return {"bundle_id": plist.get("CFBundleIdentifier"), "exe": exe,
            "app_dir": prefix, "dylibs": sorted(k[len(prefix):] for k in wanted
                                                if k[len(prefix):].startswith("Frameworks/")),
            "out": out_path, "size_bytes": size, "source_size": source_size}


def main():
    ap = argparse.ArgumentParser(description="Build the same-bundle-id mini carrier IPA.")
    ap.add_argument("--ipa", required=True, help="full (converted) IPA to derive from")
    ap.add_argument("--out", required=True, help="output mini .ipa path")
    ap.add_argument("--max-mb", type=int, default=DEFAULT_MAX_MB, help="size cap (default 40)")
    a = ap.parse_args()
    try:
        r = build_mini(a.ipa, a.out, a.max_mb)
    except (MiniError, OSError, zipfile.BadZipFile, ValueError, KeyError) as e:
        print("mini: ERROR %s" % e, file=sys.stderr)
        return 2
    print("mini: OK bundle_id=%s exe=%s dylibs=%d size=%d bytes (source %d bytes)"
          % (r["bundle_id"], r["exe"], len(r["dylibs"]), r["size_bytes"], r["source_size"]))
    for d in r["dylibs"]:
        print("  %s" % d)
    return 0


if __name__ == "__main__":
    sys.exit(main())
