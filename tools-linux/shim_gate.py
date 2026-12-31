#!/usr/bin/env python3
"""Pre-sign gate for rebuilt shim dylibs (convert_app.py rebuild-shim step 3).

Compares a newly built dylib against the known-good reference on six checks:
  1. install_name            (LC_ID_DYLIB)
  2. LC_REEXPORT_DYLIB list  (the check that catches the 2026-12-24 incident:
                              a hand-built line missing -reexport_framework)
  3. dependency list         (LC_LOAD_DYLIB + LC_LOAD_WEAK_DYLIB, weak marked)
  4. platform_version        (LC_BUILD_VERSION: platform / minos / sdk)
  5. exported ObjC classes   (defined _OBJC_CLASS_$_ symbols)
  6. exported symbol kinds   (defined externs classified func vs data by section:
                              __text/__stubs/__stub_helper vs __data/__const/...)

Dependency status: pure-Python struct parsing only — no LIEF, no llvm-nm, no
SDK. The gate therefore runs anywhere python3 runs (tower included). Caveat:
"exported classes" are defined+N_EXT symbols from LC_SYMTAB; for default-
visibility dylibs (what convert_app.py emits) defined == exported. The export
trie is not parsed. (README.md is outside this card's write scope; this note
is the dependency statement.)

Reexport bucket: the patched ld64.lld shipped in the Swift darwin artifactbundle
emits LC_LOAD_STRONG_REFERENCE (0x8000001F) for -Wl,-reexport_framework, NOT
LC_REEXPORT_DYLIB (0x8000001B) — verified 2026-12-24 against the known-good
signed-mfx.ipa and the incident-fixed signed-appkit-nolp.ipa (0x1B count 0,
0x1F count 2: UIKit + CoreGraphics; the broken hand-built package had 0 of
either, which is what crashed the app). The gate therefore buckets
0x8000001B / 0x8000001E / 0x8000001F together as the "LC_REEXPORT_DYLIB list"
and names missing entries by their framework short name.

usage:
  python3 shim_gate.py --new <dylib> --ref <dylib> [--json]

Exit codes: 0 = PASS, 1 = FAIL, 2 = usage/parse error.
Also importable: compare(new, ref) -> dict (path or bytes accepted).
"""
import argparse
import json
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xBEBAFECA        # little-endian fat
FAT_MAGIC64 = 0xCFFAEDFE      # big-endian fat_64 marker in LE read = 0xFEEDFACE... handled below
FAT_CIGAM = 0xCFFAEDFE
FAT_CIGAM_64 = 0xCFFAEDFE
CPU_TYPE_ARM64 = 0x0100000C

LC_ID_DYLIB = 0x0D
LC_LOAD_DYLIB = 0x0C
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001B
LC_LOAD_WEAK_REFERENCE = 0x8000001E
LC_LOAD_STRONG_REFERENCE = 0x8000001F
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x02
LC_BUILD_VERSION = 0x32
N_EXT = 0x01
N_STAB = 0xE0

# Sections whose defined symbols are code; any other section (data, const,
# common, bss, ...) holds data. Classifies exported symbols for the kind check.
FUNC_SECTNAMES = frozenset({"__text", "__stubs", "__stub_helper"})

# xnu PLATFORM_* values (numeric comparison is what the gate does; labels are
# cosmetic — verified against lief.MachO.BuildVersion.PLATFORMS at build time).
PLATFORM_NAMES = {1: "MACOS", 2: "IOS", 3: "TVOS", 4: "WATCHOS", 5: "BRIDGEOS",
                  6: "MACCATALYST", 7: "IOSSIMULATOR", 8: "TVOS_SIMULATOR",
                  9: "WATCHOS_SIMULATOR"}


class GateError(Exception):
    pass


def _thin_arm64(data):
    """Return the arm64 slice of a thin or fat Mach-O (bytes, in memory)."""
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic == MH_MAGIC_64:
        return data
    if magic in (FAT_CIGAM, 0xCAFEBABE, FAT_CIGAM_64):
        big = magic in (0xCAFEBABE,)
        endian = ">" if big else "<"
        fat64 = magic == FAT_CIGAM_64
        nfat = struct.unpack_from(endian + "I", data, 4)[0]
        entry = 32 if fat64 else 20
        chosen = None
        for i in range(nfat):
            pos = 8 + i * entry
            if fat64:
                cputype, cpusubtype, offset, size = struct.unpack_from(endian + "IIQQ", data, pos)
            else:
                cputype, cpusubtype, offset, size = struct.unpack_from(endian + "IIII", data, pos)
            if cputype == CPU_TYPE_ARM64 and (cpusubtype & 0x00FFFFFF) == 0:
                chosen = (offset, size)
                break
        if chosen is None:
            raise GateError("no plain arm64 slice in fat Mach-O")
        offset, size = chosen
        slice_magic = struct.unpack_from("<I", data, offset)[0]
        if slice_magic != MH_MAGIC_64:
            raise GateError("arm64 slice is not a thin 64-bit Mach-O")
        return data[offset:offset + size]
    raise GateError("not a Mach-O (magic %#x)" % magic)


def _version(v):
    return "%d.%d.%d" % ((v >> 16) & 0xFFFF, (v >> 8) & 0xFF, v & 0xFF)


def _cstr(data, off):
    end = data.index(b"\0", off)
    return data[off:end].decode("utf-8", "replace")


def parse_dylib(path_or_bytes):
    """The gate facts of one dylib: install_name, reexports, deps, platform,
    objc_classes, symbol_kinds (defined externs classified func/data)."""
    data = path_or_bytes if isinstance(path_or_bytes, (bytes, bytearray)) else open(path_or_bytes, "rb").read()
    data = _thin_arm64(bytes(data))
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    out = {"install_name": None, "reexports": [], "deps": [], "platform": None,
           "minos": None, "sdk": None, "objc_classes": set(), "symbol_kinds": {}}
    sectnames = {}  # flat 1-based section index -> sectname (from LC_SEGMENT_64)
    symtab = None   # (symoff, nsyms, stroff); processed after segments are known
    off = 32
    end = 32 + sizeofcmds
    for _ in range(ncmds):
        if off + 8 > end:
            raise GateError("truncated load commands")
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8 or off + cmdsize > len(data):
            raise GateError("invalid load command size %#x" % cmd)
        if cmd == LC_ID_DYLIB:
            name_off = struct.unpack_from("<I", data, off + 8)[0]
            out["install_name"] = _cstr(data, off + name_off)
        elif cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB,
                     LC_LOAD_WEAK_REFERENCE, LC_LOAD_STRONG_REFERENCE):
            name_off = struct.unpack_from("<I", data, off + 8)[0]
            name = _cstr(data, off + name_off)
            if cmd in (LC_REEXPORT_DYLIB, LC_LOAD_WEAK_REFERENCE, LC_LOAD_STRONG_REFERENCE):
                out["reexports"].append(name)
            else:
                out["deps"].append((name, cmd == LC_LOAD_WEAK_DYLIB))
        elif cmd == LC_BUILD_VERSION:
            platform, minos, sdk = struct.unpack_from("<III", data, off + 8)
            out["platform"] = platform
            out["minos"] = _version(minos)
            out["sdk"] = _version(sdk)
        elif cmd == LC_SEGMENT_64:
            # Collect section names so defined symbols can be classified func vs
            # data by the section they live in. nlist.n_sect indexes the flat
            # section table (1-based) across all segments, in file order.
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            for s in range(nsects):
                sp = off + 72 + s * 80
                if sp + 80 > len(data):
                    break
                sectnames[len(sectnames) + 1] = data[sp:sp + 16].split(b"\0")[0].decode("utf-8", "replace")
        elif cmd == LC_SYMTAB:
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", data, off + 8)
            symtab = (symoff, nsyms, stroff)
        off += cmdsize
    if symtab:
        # Deferred so every segment's section names are known regardless of
        # load-command order.
        symoff, nsyms, stroff = symtab
        for i in range(nsyms):
            p = symoff + i * 16
            if p + 16 > len(data):
                break
            n_strx, n_type, n_sect = struct.unpack_from("<IBB", data, p)
            if n_sect == 0 or not (n_type & N_EXT) or (n_type & N_STAB):
                continue  # undefined / local / stab: not an exported definition
            name = _cstr(data, stroff + n_strx)
            if name.startswith("_OBJC_CLASS_$_"):
                out["objc_classes"].add(name[len("_OBJC_CLASS_$_"):])
            sect = sectnames.get(n_sect)
            out["symbol_kinds"][name] = "func" if sect in FUNC_SECTNAMES else "data"
    if out["install_name"] is None:
        raise GateError("no LC_ID_DYLIB (not a dylib?)")
    return out


def short(name):
    """Trailing component of an install name: .../UIKit.framework/UIKit -> UIKit."""
    return name.rstrip("/").split("/")[-1]


def compare(new, ref):
    """Six-check gate. `new`/`ref`: dylib path or bytes. Returns a verdict dict."""
    n = parse_dylib(new)
    r = parse_dylib(ref)
    checks, diff = [], []

    def check(name, ok, detail=""):
        checks.append({"check": name, "status": "PASS" if ok else "FAIL", "detail": detail})
        if not ok:
            diff.append({"check": name, "detail": detail})

    check("install_name", n["install_name"] == r["install_name"],
          "new=%r ref=%r" % (n["install_name"], r["install_name"]))

    nre, rre = sorted(n["reexports"]), sorted(r["reexports"])
    missing = [short(x) for x in rre if x not in nre]
    extra = [short(x) for x in nre if x not in rre]
    check("LC_REEXPORT_DYLIB", nre == rre,
          ("missing: %s | extra: %s | new=%s ref=%s"
           % (", ".join(missing) or "-", ", ".join(extra) or "-",
             [short(x) for x in nre], [short(x) for x in rre]))
          if (missing or extra) else "identical: %s" % [short(x) for x in rre])

    nd, rd = sorted(n["deps"]), sorted(r["deps"])
    miss_d = [x for x in rd if x not in nd]
    extra_d = [x for x in nd if x not in rd]
    check("dependencies", nd == rd,
          ("missing: %s | extra: %s" % (miss_d, extra_d)) if (miss_d or extra_d) else "identical (%d)" % len(rd))

    plat_ok = (n["platform"], n["minos"], n["sdk"]) == (r["platform"], r["minos"], r["sdk"])
    check("platform_version", plat_ok,
          "new=%s minos=%s sdk=%s | ref=%s minos=%s sdk=%s"
          % (PLATFORM_NAMES.get(n["platform"], n["platform"]), n["minos"], n["sdk"],
             PLATFORM_NAMES.get(r["platform"], r["platform"]), r["minos"], r["sdk"]))

    ncls, rcls = n["objc_classes"], r["objc_classes"]
    lost = sorted(rcls - ncls)
    added = sorted(ncls - rcls)
    check("objc_classes", not lost,
          ("lost %d: %s%s" % (len(lost), lost[:20], " ..." if len(lost) > 20 else "")) if lost
          else "identical (%d classes)%s" % (len(rcls), "" if not added else "; +new %d: %s%s"
                                             % (len(added), added[:10], " ..." if len(added) > 10 else "")))

    # Exported symbol func/data kinds: a symbol both dylibs define must keep
    # the same kind. A constant (ref data) re-emitted as a function — the shape
    # of the 2026-12-24 class of incident, where the engine reads it as data and
    # crashes — must fail the gate, as must the reverse direction.
    nkind, rkind = n["symbol_kinds"], r["symbol_kinds"]
    common = set(nkind) & set(rkind)
    kdiff = sorted(s for s in common if nkind[s] != rkind[s])
    check("symbol_kinds", not kdiff,
          (", ".join("%s: ref=%s new=%s" % (s, rkind[s], nkind[s]) for s in kdiff[:20])
           + (" ..." if len(kdiff) > 20 else "")) if kdiff
          else "identical (%d defined symbols)" % len(common))

    failed = [c["check"] for c in checks if c["status"] == "FAIL"]
    return {"verdict": "PASS" if not failed else "FAIL", "failed": failed,
            "checks": checks, "diff": diff,
            "counts": {"new_classes": len(ncls), "ref_classes": len(rcls),
                       "new_reexports": len(nre), "ref_reexports": len(rre),
                       "new_deps": len(nd), "ref_deps": len(rd),
                       "symbol_kind_diffs": len(kdiff)}}


def main():
    ap = argparse.ArgumentParser(description="Pre-sign gate: compare a rebuilt shim dylib against the known-good one.")
    ap.add_argument("--new", required=True, help="newly built dylib")
    ap.add_argument("--ref", required=True, help="known-good reference dylib")
    ap.add_argument("--json", action="store_true", help="machine-readable JSON verdict")
    a = ap.parse_args()
    try:
        result = compare(a.new, a.ref)
    except (GateError, OSError, struct.error, ValueError) as e:
        print("GATE: ERROR %s" % e, file=sys.stderr)
        return 2
    if a.json:
        print(json.dumps(result, indent=1, sort_keys=True))
    else:
        print("GATE: %s" % result["verdict"])
        for c in result["checks"]:
            print("  [%s] %-20s %s" % (c["status"], c["check"], c["detail"]))
        if result["failed"]:
            print("FAILED CHECKS: %s" % ", ".join(result["failed"]))
    return 0 if result["verdict"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
