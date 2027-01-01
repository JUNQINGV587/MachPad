#!/usr/bin/env python3
"""Static acceptance tests for the Metal 3 symbol scanner (card: m3d01).

Standalone - no pytest, no build, no device, no real game binaries. Drives
the public CLI of tools-linux/metal3_scan.py against synthetic binary
samples written to a temp directory and verifies: exact per-family
substring counts (repeats counted, unrelated MTL4 symbols not counted),
zero counts on an empty file, the --json schema and key names, read-only
behavior (input bytes and mtime unchanged), human output shape
(disclaimer first, basename only, no full paths), CLI exit codes for no
arguments / missing paths, and that neither the scanner source nor its
output carries private host paths, credentials, or app-specific markers.

    python3 tools-linux/tests/test_metal3_scan.py

Exit: 0 when all checks pass, 1 on any FAIL.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)                  # tools-linux/
SCANNER = os.path.join(TOOLS, "metal3_scan.py")

CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")
ABSPATH = re.compile("/" + "data" + "/(machpad|worktree)")
MARKER_PATTERNS = [r"com\.[a-z0-9-]+\.[a-z0-9-]+\.[a-z0-9-]+",
                   r"steam_?api", r"steamclient", r"steamapps",
                   r"\.app/", r"Payload/", r"\.ipa"]

# The nine required family keys, in the fixed order of the scanner's FAMILIES.
FAMILY_KEYS = ["MTLIO", "acceleration_structure", "mesh_pipeline",
               "metalfx_temporal", "metalfx_spatial", "binary_archive",
               "dynamic_library", "residency_set", "rasterization_rate_map"]
PREFIXES = {
    "MTLIO": b"MTLIO",
    "acceleration_structure": b"MTLAccelerationStructure",
    "mesh_pipeline": b"MTLMeshRenderPipeline",
    "metalfx_temporal": b"MTLFXTemporalScaler",
    "metalfx_spatial": b"MTLFXSpatialScaler",
    "binary_archive": b"MTLBinaryArchive",
    "dynamic_library": b"MTLDynamicLibrary",
    "residency_set": b"MTLResidencySet",
    "rasterization_rate_map": b"MTLRasterizationRateMap",
}
UNRELATED = b"MTL4CommandQueue"

# Synthetic sample: every family prefix at least once, repeats of MTLIO and
# metalfx_temporal, prefixes embedded in longer symbol names, plus unrelated
# MTL4/generic symbols that must not inflate any family count.
SAMPLE = (
    b"\x00\x01\x02"
    b"MTLIO"
    b"\x00"
    b"MTLIOMTLIO"
    b"MTLAccelerationStructureDescriptor"
    b"MTLMeshRenderPipelineState"
    b"MTLFXTemporalScaler"
    b"\x00MTLFXTemporalScaler\x00"
    b"MTLFXSpatialScalerConfiguration"
    b"MTLBinaryArchive"
    b"MTLDynamicLibrary"
    b"MTLResidencySet"
    b"MTLRasterizationRateMapDescriptor"
    b"\x00" + UNRELATED + b"\x00"
    b"MTLCommandQueue"
    b"MTL4CompileOptions"
)
# Independent oracle for SAMPLE (counted by hand, not via the scanner).
EXPECTED = {
    "MTLIO": 3,
    "acceleration_structure": 1,
    "mesh_pipeline": 1,
    "metalfx_temporal": 2,
    "metalfx_spatial": 1,
    "binary_archive": 1,
    "dynamic_library": 1,
    "residency_set": 1,
    "rasterization_rate_map": 1,
}


def run_cli(args):
    return subprocess.run([sys.executable, SCANNER] + list(args),
                          capture_output=True, text=True, timeout=120)


def write_sample(path, payload):
    with open(path, "wb") as fh:
        fh.write(payload)
    return path


class TestExactCounts(unittest.TestCase):
    def test_every_family_counted_exactly(self):
        with tempfile.TemporaryDirectory() as td:
            sample = write_sample(os.path.join(td, "synthetic-sample.bin"), SAMPLE)
            proc = run_cli([sample, "--json"])
            self.assertEqual(proc.returncode, 0, proc.stderr)
            doc = json.loads(proc.stdout)
            families = doc["files"][0]["families"]
            self.assertEqual(list(families.keys()), FAMILY_KEYS)
            for key in FAMILY_KEYS:
                self.assertEqual(families[key], EXPECTED[key],
                                 "family %s count wrong" % key)

    def test_unrelated_mtl4_symbols_not_counted(self):
        # The sample carries MTL4CommandQueue and MTL4CompileOptions; if any
        # family count included them the exact-equality check above would
        # already fail, so this pins the sample shape and the oracle.
        self.assertIn(UNRELATED, SAMPLE)
        self.assertIn(b"MTL4CompileOptions", SAMPLE)
        for prefix in PREFIXES.values():
            self.assertNotIn(prefix, UNRELATED)
        self.assertNotIn(b"MTL4", b"".join(PREFIXES.values()))

    def test_empty_file_all_zero(self):
        with tempfile.TemporaryDirectory() as td:
            empty = write_sample(os.path.join(td, "empty.bin"), b"")
            proc = run_cli([empty, "--json"])
            self.assertEqual(proc.returncode, 0, proc.stderr)
            families = json.loads(proc.stdout)["files"][0]["families"]
            self.assertEqual(list(families.keys()), FAMILY_KEYS)
            self.assertTrue(all(v == 0 for v in families.values()),
                            "empty file must yield zero counts")


class TestJsonMode(unittest.TestCase):
    def test_schema_keys_and_multiple_files(self):
        with tempfile.TemporaryDirectory() as td:
            alpha = write_sample(os.path.join(td, "alpha.bin"), b"MTLIOMTLIO")
            beta = write_sample(os.path.join(td, "beta.bin"), b"MTLBinaryArchive")
            proc = run_cli([alpha, beta, "--json"])
            self.assertEqual(proc.returncode, 0, proc.stderr)
            doc = json.loads(proc.stdout)
            self.assertEqual(list(doc.keys()), ["files"])
            names = [entry["name"] for entry in doc["files"]]
            self.assertEqual(names, ["alpha.bin", "beta.bin"])
            for entry in doc["files"]:
                self.assertEqual(list(entry.keys()), ["name", "families"])
                families = entry["families"]
                self.assertEqual(list(families.keys()), FAMILY_KEYS)
                self.assertTrue(all(isinstance(v, int) and v >= 0
                                    for v in families.values()))
            self.assertEqual(doc["files"][0]["families"]["MTLIO"], 2)
            self.assertEqual(doc["files"][1]["families"]["MTLIO"], 0)
            self.assertEqual(doc["files"][1]["families"]["binary_archive"], 1)

    def test_json_stdout_is_pure_json(self):
        with tempfile.TemporaryDirectory() as td:
            sample = write_sample(os.path.join(td, "pure.bin"), b"MTLIO")
            proc = run_cli([sample, "--json"])
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertTrue(proc.stdout.lstrip().startswith("{"))
            json.loads(proc.stdout)  # must parse with no extra text


class TestHumanOutput(unittest.TestCase):
    def test_disclaimer_first_basename_only_total(self):
        with tempfile.TemporaryDirectory() as td:
            sample = write_sample(os.path.join(td, "human-sample.bin"),
                                  b"".join(PREFIXES.values()))
            proc = run_cli([sample])
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = proc.stdout.splitlines()
            self.assertTrue(lines[0].strip(), "disclaimer line must come first")
            self.assertIn("occurrence", lines[0])
            self.assertIn("runtime usage", lines[0])
            for line in lines:
                self.assertNotIn(td, line, "full input path must not be printed")
            self.assertIn("human-sample.bin", proc.stdout)
            for prefix in PREFIXES.values():
                self.assertIn(prefix.decode("ascii") + ": 1", proc.stdout)
            self.assertIn("total: %d" % len(PREFIXES), proc.stdout)


class TestReadOnly(unittest.TestCase):
    def test_scan_leaves_input_bytes_and_mtime_unchanged(self):
        with tempfile.TemporaryDirectory() as td:
            sample = write_sample(os.path.join(td, "readonly-sample.bin"), SAMPLE)
            with open(sample, "rb") as fh:
                before = fh.read()
            stat_before = os.stat(sample)
            for extra in ([], ["--json"]):
                proc = run_cli([sample] + extra)
                self.assertEqual(proc.returncode, 0, proc.stderr)
            with open(sample, "rb") as fh:
                after = fh.read()
            stat_after = os.stat(sample)
            self.assertEqual(before, after, "scanner must not modify input bytes")
            self.assertEqual(stat_before.st_size, stat_after.st_size)
            self.assertEqual(stat_before.st_mtime_ns, stat_after.st_mtime_ns,
                             "scanner must not touch input mtime")


class TestCliExitCodes(unittest.TestCase):
    def test_no_arguments_prints_usage_exit_2(self):
        proc = run_cli([])
        self.assertEqual(proc.returncode, 2)
        self.assertIn("usage", (proc.stdout + proc.stderr).lower())

    def test_missing_path_exit_2_on_stderr(self):
        missing = os.path.join(tempfile.gettempdir(),
                               "m3d01-definitely-missing-sample.bin")
        proc = run_cli([missing])
        self.assertEqual(proc.returncode, 2)
        self.assertTrue(proc.stderr.strip(), "error must go to stderr")
        self.assertNotIn("Traceback", proc.stderr)

    def test_missing_path_among_valid_exits_2(self):
        with tempfile.TemporaryDirectory() as td:
            ok = write_sample(os.path.join(td, "ok.bin"), b"MTLIO")
            bad = os.path.join(td, "nope.bin")
            proc = run_cli([ok, bad])
            self.assertEqual(proc.returncode, 2)

    def test_directory_path_exit_2_without_traceback(self):
        with tempfile.TemporaryDirectory() as td:
            proc = run_cli([td])
            self.assertEqual(proc.returncode, 2)
        self.assertNotIn("Traceback", proc.stderr)


class TestNoPrivateContent(unittest.TestCase):
    def test_scanner_source_clean(self):
        with open(SCANNER, "rb") as fh:
            body = fh.read().decode("utf-8")
        self.assertIsNone(CRED.search(body),
                          "credential-shaped string in scanner source")
        self.assertIsNone(ABSPATH.search(body),
                          "private host path in scanner source")
        self.assertNotIn("/" + "data" + "/", body,
                         "any private /data host path in scanner source")
        lowered = body.lower()
        for pattern in MARKER_PATTERNS:
            self.assertIsNone(re.search(pattern, lowered),
                              "app-specific marker %r in scanner source" % pattern)
        # No hardcoded absolute path literals anywhere (no game binary,
        # no host path): every input path must come from argv.
        self.assertIsNone(re.search(r"""['"]\s*/[A-Za-z0-9_.]""", body),
                          "hardcoded absolute path literal in scanner source")

    def test_output_clean(self):
        with tempfile.TemporaryDirectory() as td:
            sample = write_sample(os.path.join(td, "out-check.bin"), SAMPLE)
            for extra in ([], ["--json"]):
                proc = run_cli([sample] + extra)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                for text in (proc.stdout, proc.stderr):
                    self.assertIsNone(ABSPATH.search(text),
                                      "private host path in scanner output")
                    self.assertIsNone(CRED.search(text),
                                      "credential-shaped string in scanner output")
                    lowered = text.lower()
                    for pattern in MARKER_PATTERNS:
                        self.assertIsNone(re.search(pattern, lowered),
                                          "app-specific marker %r in output" % pattern)


if __name__ == "__main__":
    unittest.main(verbosity=2)
