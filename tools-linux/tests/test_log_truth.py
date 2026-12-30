#!/usr/bin/env python3
"""Static acceptance tests for log truthfulness (card: 21a).

Standalone - no pytest, no build, no device. Verifies that the shim's
capability and memory log lines report what is ACTUALLY returned, that any
deliberate override is labelled as such, that real queries back the logged
values, that the two override trees stay byte-identical, and that no
app-specific content leaks into the public sources.

    python3 tools-linux/tests/test_log_truth.py

Exit: 0 when all checks pass, 1 on any FAIL.
"""
import os
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)                  # tools-linux/
REPO = os.path.dirname(TOOLS)                  # repository root
DIRS = {
    "shim": os.path.join(REPO, "shim", "overrides"),
    "tools-linux": os.path.join(TOOLS, "shim", "overrides"),
}

METAL = "Metal.m"
LIBSYSTEM = "libSystem.m"
RUNTIMEHOOKS = "AppKit_RuntimeHooks.m"
STATS = "AppKit_Stats.m"

CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")
ABSPATH = re.compile("/" + "data" + "/(machpad|worktree)")


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


class TestMirrorSync(unittest.TestCase):
    def test_files_exist_in_both_dirs(self):
        for name in (METAL, LIBSYSTEM, RUNTIMEHOOKS, STATS):
            for label, d in DIRS.items():
                self.assertTrue(os.path.isfile(os.path.join(d, name)),
                                "%s/shim/overrides missing %s" % (label, name))

    def test_dirs_byte_identical(self):
        for name in (METAL, LIBSYSTEM, RUNTIMEHOOKS, STATS):
            a = read(os.path.join(DIRS["shim"], name))
            b = read(os.path.join(DIRS["tools-linux"], name))
            self.assertEqual(a, b, "%s differs between shim/overrides and "
                                   "tools-linux/shim/overrides" % name)


class TestMetalCapabilityTruth(unittest.TestCase):
    def test_supports_feature_set_logs_returned_value(self):
        # The hook must log the value the caller receives. When the answer
        # is forced (fs >= 10000 and the real query said NO), the log must
        # print 1 plus an explicit override label - never the raw 0 with a
        # "reporting 1" claim that contradicts the returned YES.
        for label, d in DIRS.items():
            body = read(os.path.join(d, METAL)).decode("utf-8")
            hook = body[body.index("shim_supportsFeatureSet(id self"):]
            hook = hook[:hook.index("static BOOL shim_supportsFamily")]
            self.assertIn("return YES;", hook,
                          "%s: forced branch must return YES" % label)
            self.assertIn("override: force YES (macOS family", hook,
                          "%s: forced branch must label the override" % label)
            self.assertNotIn("reporting 1", hook,
                             "%s: misleading 'reporting 1' text must be gone" % label)
            self.assertRegex(hook, r"supportsFeatureSet\(%lu\) -> %d",
                             "%s: real-value log line missing" % label)

    def test_forced_override_keeps_original_query(self):
        # Behaviour is unchanged: the original IMP is still called and its
        # result used; only the logged text and the forced branch differ.
        for label, d in DIRS.items():
            body = read(os.path.join(d, METAL)).decode("utf-8")
            self.assertIn("shim_orig_supportsFeatureSet(self, _cmd, fs)", body,
                          "%s: original query must still be called" % label)
            self.assertIn("method_setImplementation", body,
                          "%s: hook installation missing" % label)

    def test_supports_family_and_sample_count_log_real_values(self):
        for label, d in DIRS.items():
            body = read(os.path.join(d, METAL)).decode("utf-8")
            self.assertRegex(body, r"supportsFamily\(%ld\) -> %d",
                             "%s: supportsFamily must log the real value" % label)
            self.assertRegex(body, r"supportsTextureSampleCount\(%lu\) -> %d",
                             "%s: supportsTextureSampleCount must log the real value" % label)
            fam = body[body.index("shim_supportsFamily(id self"):]
            fam = fam[:fam.index("static BOOL shim_supportsTextureSampleCount")]
            self.assertIn("return r;", fam,
                          "%s: supportsFamily must return the queried value" % label)
            samp = body[body.index("shim_supportsTextureSampleCount(id self"):]
            samp = samp[:samp.index("__attribute__((constructor))")]
            self.assertIn("return r;", samp,
                          "%s: supportsTextureSampleCount must return the queried value" % label)

    def test_feature_set_summary_built_from_hooked_queries(self):
        # The summary loop runs after the hooks are installed, so it reports
        # the same values callers see; the line must be built from
        # supportsFeatureSet: results, not hardcoded.
        for label, d in DIRS.items():
            body = read(os.path.join(d, METAL)).decode("utf-8")
            ctor = body[body.index("shim_metal_probe(void)"):]
            self.assertIn("SHIM Metal featureSet yes:", ctor,
                          "%s: summary line missing" % label)
            self.assertIn("appendFormat", ctor,
                          "%s: summary must be built from query results" % label)
            self.assertLess(ctor.index("method_setImplementation"),
                            ctor.index("featureSet yes:"),
                            "%s: hooks must be installed before the summary" % label)

    def test_logs_go_through_shim_log_gate(self):
        # Repo rule: every shim override logs through SHIMLog (not raw NSLog).
        for label, d in DIRS.items():
            body = read(os.path.join(d, METAL)).decode("utf-8")
            self.assertNotRegex(body, r"(?<![A-Za-z_])NSLog\(",
                                "%s: raw NSLog must not be used (use SHIMLog)" % label)
            self.assertIn('SHIMLog(@"SHIM Metal', body,
                          "%s: SHIMLog usage missing" % label)


class TestMemoryOverrideTruth(unittest.TestCase):
    def test_sysctl_override_labelled_with_real_value(self):
        for label, d in DIRS.items():
            body = read(os.path.join(d, LIBSYSTEM)).decode("utf-8")
            self.assertIn("SHIM sysctl %s override: reporting %.0f GB (real %.0f GB)", body,
                          "%s: sysctl override log missing label + real value" % label)
            self.assertIn("SHIM sysctl hw.memsize (mib) override: reporting %.0f GB (real %.0f GB)", body,
                          "%s: mib sysctl override log missing label + real value" % label)
            self.assertNotIn('@"SHIM sysctl %s -> %.0f GB"', body,
                             "%s: stale unlabeled sysctl log remains" % label)
            self.assertNotIn('@"SHIM sysctl hw.memsize (mib) -> %.0f GB"', body,
                             "%s: stale unlabeled mib sysctl log remains" % label)

    def test_process_info_override_labelled(self):
        for label, d in DIRS.items():
            body = read(os.path.join(d, RUNTIMEHOOKS)).decode("utf-8")
            self.assertIn("SHIM reporting %.0f GB of RAM override:", body,
                          "%s: RAM override log missing explicit label" % label)
            self.assertIn("SHIMReportedMemoryGB", body,
                          "%s: override source must be named" % label)

    def test_stats_mem_avail_are_real_measurements(self):
        for label, d in DIRS.items():
            body = read(os.path.join(d, STATS)).decode("utf-8")
            self.assertIn("phys_footprint", body,
                          "%s: mem must come from phys_footprint" % label)
            self.assertIn("os_proc_available_memory()", body,
                          "%s: avail must come from os_proc_available_memory()" % label)


class TestNoAppSpecificContent(unittest.TestCase):
    def test_no_credentials_or_private_paths(self):
        for name in (METAL, LIBSYSTEM, RUNTIMEHOOKS, STATS):
            for label, d in DIRS.items():
                body = read(os.path.join(d, name)).decode("utf-8")
                self.assertIsNone(CRED.search(body),
                                  "%s/%s: credential-shaped string" % (label, name))
                self.assertIsNone(ABSPATH.search(body),
                                  "%s/%s: private host path" % (label, name))

    def test_no_app_specific_markers(self):
        # The public boundary forbids app names/publishers/storefronts. The
        # check is semantic (litmus test: the statement must stay true for any
        # macOS app); the concrete blocklist lives in the private guard
        # scripts and is never committed here. This static pass catches the
        # generic shapes: publisher-style reverse-DNS ids and store-client
        # library/binary names.
        patterns = [r"com\.[a-z0-9-]+\.[a-z0-9-]+\.[a-z0-9-]+",
                    r"steam_?api", r"steamclient", r"steamapps"]
        for name in (METAL, LIBSYSTEM, RUNTIMEHOOKS, STATS):
            for label, d in DIRS.items():
                body = read(os.path.join(d, name)).decode("utf-8").lower()
                for p in patterns:
                    self.assertIsNone(re.search(p, body),
                                      "%s/%s: app-specific marker %r" % (label, name, p))


class TestDocs(unittest.TestCase):
    def test_docs_have_log_truth_section(self):
        en = os.path.join(REPO, "docs", "LINUX.md")
        zh = os.path.join(REPO, "docs", "LINUX.zh.md")
        for path in (en, zh):
            self.assertTrue(os.path.isfile(path), path)
            body = open(path, encoding="utf-8").read()
            self.assertRegex(body, r"## 19\.", "%s: section 19 missing" % path)
            sec = body.index("## 19.")
            ref = body.index("## References") if "## References" in body else body.index("## 参考")
            self.assertLess(sec, ref, "%s: section 19 must precede references" % path)


if __name__ == "__main__":
    unittest.main(verbosity=2)
