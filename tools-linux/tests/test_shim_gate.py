#!/usr/bin/env python3
"""Unit tests for the shim gate's exported-symbol kind check and for
gen_stub_source's missing-kind fallback (card t37k).

Pure stdlib. The dylibs under test are synthesized in memory as minimal
64-bit Mach-O bytes (LC_ID_DYLIB, LC_SEGMENT_64 x2 with __text/__stub_helper
and __data/__common sections, LC_BUILD_VERSION, LC_SYMTAB + nlist/strtab) —
no SDK, no toolchain, no network, no device.

    python3 tests/test_shim_gate.py     # standalone run

test_rebuild_shim.py imports run(record) and folds the results into its own
summary. Exit: 0 when every check passes, 1 on any FAIL.
"""
import importlib.util
import os
import re
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)
CONVERT_APP = os.environ.get("CONVERT_APP", os.path.join(TOOLS, "convert_app.py"))

MH_MAGIC_64 = 0xFEEDFACF
MH_DYLIB = 6
CPU_TYPE_ARM64 = 0x0100000C
LC_SEGMENT_64 = 0x19
LC_ID_DYLIB = 0x0D
LC_SYMTAB = 0x02
LC_BUILD_VERSION = 0x32
N_SECT = 0x0E
N_EXT = 0x01
EXT_DEF = N_SECT | N_EXT  # defined + external: an exported definition

# Flat 1-based section indices of the synthesized dylibs (segment order, then
# section order within each segment):
#   1 __TEXT,__text   2 __TEXT,__stub_helper   3 __DATA,__data   4 __DATA,__common
SEC_TEXT, SEC_STUB_HELPER, SEC_DATA, SEC_COMMON = 1, 2, 3, 4


def _segment(segname, sectnames):
    """One LC_SEGMENT_64 load command with the given sections."""
    n = len(sectnames)
    head = struct.pack("<II16sQQQQIIII", LC_SEGMENT_64, 72 + 80 * n,
                       segname.encode().ljust(16, b"\0"),
                       0x100000000, 0x1000 * (n + 1), 0, 0x1000 * (n + 1),
                       7, 5, n, 0)
    body = b""
    for sn in sectnames:
        body += struct.pack("<16s16sQQIIIIIIII",
                            sn.encode().ljust(16, b"\0"), segname.encode().ljust(16, b"\0"),
                            0, 0x100, 0, 0, 0, 0, 0, 0, 0, 0)
    return head + body


def _id_dylib(name):
    s = name.encode() + b"\0"
    return struct.pack("<IIIIII", LC_ID_DYLIB, 24 + len(s), 24, 0,
                       0x00010000, 0x00010000) + s


def _build_version():
    # platform 1 (macOS), minos 14.0, sdk 15.0, no tool entries
    return struct.pack("<IIIIII", LC_BUILD_VERSION, 24, 1, 0x000E0000, 0x000F0000, 0)


def build_dylib(symbols, install_name="@rpath/libShim_UnitTest.dylib"):
    """Minimal thin arm64 dylib bytes. symbols: [(name, n_sect, n_type), ...].

    n_sect uses the flat section indices SEC_*; the parser must classify the
    defined externs by the section they land in.
    """
    cmds = [_id_dylib(install_name),
            _segment("__TEXT", ["__text", "__stub_helper"]),
            _segment("__DATA", ["__data", "__common"]),
            _build_version()]
    strtab = b"\0"
    strx = {}
    for name, _, _ in symbols:
        strx[name] = len(strtab)
        strtab += name.encode() + b"\0"
    body = b"".join(cmds)
    stroff = 32 + len(body) + 24  # strtab follows the LC_SYMTAB command itself
    symoff = stroff + len(strtab)
    symoff += (-symoff) % 8  # keep the symbol table 8-byte aligned
    syms = b"".join(struct.pack("<IBBHQ", strx[name], n_type, n_sect, 0, 0x100)
                    for name, n_sect, n_type in symbols)
    symtab = struct.pack("<IIIIII", LC_SYMTAB, 24, symoff, len(symbols),
                         stroff, len(strtab))
    hdr = struct.pack("<IiiIIIII", MH_MAGIC_64, CPU_TYPE_ARM64, 0, MH_DYLIB,
                      len(cmds) + 1, len(body) + 24, 0, 0)
    return hdr + body + symtab + strtab + b"\0" * (symoff - stroff - len(strtab)) + syms


def _symbols(data_sect=SEC_DATA, func_sect=SEC_TEXT):
    """Defined externs across both kind classes plus two exclusions:
    an undefined symbol (n_sect 0) and a local (no N_EXT)."""
    return [("_shim_func", func_sect, EXT_DEF),
            ("_shim_stub", SEC_STUB_HELPER, EXT_DEF),
            ("_shim_data", data_sect, EXT_DEF),
            ("_shim_common", SEC_COMMON, EXT_DEF),
            ("_shim_undef", 0, N_EXT),
            ("_shim_local", SEC_TEXT, 0)]


def _load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def run(record):
    if TOOLS not in sys.path:
        sys.path.insert(0, TOOLS)
    gate = _load(os.path.join(TOOLS, "shim_gate.py"), "shim_gate_under_test")
    conv = _load(CONVERT_APP, "convert_app_under_test")

    # 1. parse_dylib classifies defined externs by section; skips undefined/local.
    name = "gate-symbol-kinds-classification"
    parsed = gate.parse_dylib(build_dylib(_symbols()))
    kinds = parsed["symbol_kinds"]
    want = {"_shim_func": "func", "_shim_stub": "func",
            "_shim_data": "data", "_shim_common": "data"}
    problems = []
    if kinds != want:
        problems.append("symbol_kinds %r != %r" % (kinds, want))
    record(name, "PASS" if not problems else "FAIL",
           "; ".join(problems) or "__text/__stub_helper=func, __data/__common=data; undefined+local excluded")

    # 2. negative control: identical bytes -> full PASS.
    name = "gate-compare-identical-pass"
    data = build_dylib(_symbols())
    v = gate.compare(data, data)
    ok = v["verdict"] == "PASS" and "symbol_kinds" not in v["failed"]
    record(name, "PASS" if ok else "FAIL",
           "identical dylibs PASS all six checks" if ok
           else "verdict=%s failed=%s" % (v["verdict"], v["failed"]))

    # 3. the regression the gate must now catch: a ref data constant exported
    #    as a function in the new dylib.
    name = "gate-compare-data-as-func-fails"
    ref = build_dylib(_symbols())
    new = build_dylib(_symbols(data_sect=SEC_TEXT))
    v = gate.compare(new, ref)
    problems = []
    if v["verdict"] != "FAIL":
        problems.append("verdict %s != FAIL" % v["verdict"])
    if "symbol_kinds" not in v["failed"]:
        problems.append("failed list lacks symbol_kinds: %r" % v["failed"])
    detail = next((c["detail"] for c in v["checks"] if c["check"] == "symbol_kinds"), "")
    if "_shim_data: ref=data new=func" not in detail:
        problems.append("detail lacks '_shim_data: ref=data new=func': %r" % detail)
    if v["counts"].get("symbol_kind_diffs") != 1:
        problems.append("counts.symbol_kind_diffs=%r != 1" % v["counts"].get("symbol_kind_diffs"))
    record(name, "PASS" if not problems else "FAIL",
           "; ".join(problems) or "data-constant-as-function FAILs with symbol_kinds in failed")

    # 4. the reverse direction also fails.
    name = "gate-compare-func-as-data-fails"
    new = build_dylib(_symbols(func_sect=SEC_DATA))
    v = gate.compare(new, ref)
    problems = []
    if v["verdict"] != "FAIL" or "symbol_kinds" not in v["failed"]:
        problems.append("verdict=%s failed=%r" % (v["verdict"], v["failed"]))
    detail = next((c["detail"] for c in v["checks"] if c["check"] == "symbol_kinds"), "")
    if "_shim_func: ref=func new=data" not in detail:
        problems.append("detail lacks '_shim_func: ref=func new=data': %r" % detail)
    record(name, "PASS" if not problems else "FAIL",
           "; ".join(problems) or "function-as-data FAILs with symbol_kinds in failed")

    # 5. gen_stub_source with no recorded kind: naming heuristic, not silent func.
    name = "stub-source-missing-kind-heuristic"
    src = conv.gen_stub_source("UnitTest", {"_NSFooNotification", "_foo"}, {}, set())
    problems = []
    if not re.search(r'NSString \*shim_d\d+ __asm__\("_NSFooNotification"\) = @"NSFooNotification";', src):
        problems.append("constant without kind not emitted as an NSString data stub")
    if not re.search(r'void \*shim_f\d+\(void\) __asm__\("_foo"\);', src):
        problems.append("plain function without kind not emitted as a func stub")
    record(name, "PASS" if not problems else "FAIL",
           "; ".join(problems) or "missing kind -> heuristic data stub for constants, func stub otherwise")

    # 6. an explicit kind always wins over the heuristic.
    name = "stub-source-explicit-kind-wins"
    src = conv.gen_stub_source("UnitTest", {"_NSFooNotification"},
                               {"_NSFooNotification": "func"}, set())
    ok = bool(re.search(r'void \*shim_f\d+\(void\) __asm__\("_NSFooNotification"\);', src))
    record(name, "PASS" if ok else "FAIL",
           "explicit func kind kept" if ok else "heuristic overrode an explicit kind")


def main():
    results = []

    def record(name, status, detail=""):
        results.append((name, status, detail))
        print("[%s] %s%s" % (status, name, (": " + detail) if detail else ""))

    run(record)
    failed = [n for n, s, _ in results if s == "FAIL"]
    print("\n%d passed, %d failed" % (len(results) - len(failed), len(failed)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
