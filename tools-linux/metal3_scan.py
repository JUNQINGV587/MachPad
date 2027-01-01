#!/usr/bin/env python3
"""Read-only static scanner for Metal 3 symbol usage (card: m3d01).

Counts raw, exact ASCII substring occurrences of nine Metal 3 feature
symbol prefixes in the given files. This is a static text scan only: a
string occurrence does NOT imply runtime usage, and matches may come from
class names, debug strings, or metadata. The scanner opens inputs
read-only and never writes, truncates, or modifies them.

    python3 tools-linux/metal3_scan.py <path> [<path> ...] [--json]

Exit: 0 on success; 2 on usage errors, missing paths, or unreadable
files. Pure standard library; no network, no third-party dependencies.
"""
import json
import os
import sys

# Ordered (family key, symbol prefix) pairs. Counting is exact ASCII
# substring occurrence in the raw bytes: no regex, no word boundaries.
FAMILIES = [
    ("MTLIO", "MTLIO"),
    ("acceleration_structure", "MTLAccelerationStructure"),
    ("mesh_pipeline", "MTLMeshRenderPipeline"),
    ("metalfx_temporal", "MTLFXTemporalScaler"),
    ("metalfx_spatial", "MTLFXSpatialScaler"),
    ("binary_archive", "MTLBinaryArchive"),
    ("dynamic_library", "MTLDynamicLibrary"),
    ("residency_set", "MTLResidencySet"),
    ("rasterization_rate_map", "MTLRasterizationRateMap"),
]

DISCLAIMER = ("Note: counts are raw exact substring occurrences of symbol "
              "prefixes in the file bytes; a string occurrence does not imply "
              "runtime usage and may include class names, debug strings, or "
              "metadata.")

USAGE = "usage: python3 metal3_scan.py <path> [<path> ...] [--json]"


def scan_file(path):
    """Return {family key: occurrence count} for one file (read-only)."""
    with open(path, "rb") as fh:
        data = fh.read()
    counts = {}
    for key, prefix in FAMILIES:
        counts[key] = data.count(prefix.encode("ascii"))
    return counts


def main(argv):
    args = argv[1:]
    as_json = "--json" in args
    paths = [a for a in args if a != "--json"]
    if not paths:
        sys.stderr.write(USAGE + "\n")
        return 2
    # Validate every path before scanning so a missing input never
    # produces partial output.
    for path in paths:
        if not os.path.exists(path):
            sys.stderr.write("metal3_scan: no such file or directory: %s\n" % path)
            return 2
    results = []
    for path in paths:
        try:
            counts = scan_file(path)
        except OSError as exc:
            sys.stderr.write("metal3_scan: cannot read %s: %s\n" % (path, exc))
            return 2
        results.append((os.path.basename(path), counts))
    if as_json:
        payload = {"files": [{"name": name, "families": counts}
                             for name, counts in results]}
        sys.stdout.write(json.dumps(payload) + "\n")
        return 0
    sys.stdout.write(DISCLAIMER + "\n")
    for index, (name, counts) in enumerate(results):
        if index:
            sys.stdout.write("\n")
        sys.stdout.write("%s:\n" % name)
        total = 0
        for _key, prefix in FAMILIES:
            total += counts[_key]
            sys.stdout.write("  %s: %d\n" % (prefix, counts[_key]))
        sys.stdout.write("  total: %d\n" % total)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
