#!/usr/bin/env python3
"""Static acceptance tests for the Metal 4 detection matrix (card: m4d01).

Standalone - no pytest, no build, no device. Verifies that the observation-only
Metal 4 probe hooks exist in the shim overrides, that the two override trees
stay byte-identical, that every hook calls the original IMP and returns its
result untouched, that per-symbol logging is capped, that the shim's own init
probes are not counted as application calls, and that no app-specific content
leaks into the public sources.

    python3 tools-linux/tests/test_metal4_probe.py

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
RUNTIMEHOOKS = "AppKit_RuntimeHooks.m"

CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")
ABSPATH = re.compile("/" + "data" + "/(machpad|worktree)")

# The 14 required selectors (verified against Apple documentation JSON):
# 12 MTLDevice factories + 2 on the concrete MTL4Compiler instance class.
REQUIRED_SELECTORS = [
    "newMTL4CommandQueue",
    "newMTL4CommandQueueWithDescriptor:error:",
    "newCommandBuffer",
    "newCommandAllocator",
    "newCommandAllocatorWithDescriptor:error:",
    "newArgumentTableWithDescriptor:error:",
    "newCounterHeapWithDescriptor:error:",
    "newTextureViewPoolWithDescriptor:error:",
    "newPipelineDataSetSerializerWithDescriptor:",
    "newTensorWithDescriptor:error:",
    "newTensorWithDescriptor:attachments:error:",
    "newCompilerWithDescriptor:error:",
    "newMachineLearningPipelineStateWithDescriptor:error:",
    "newMachineLearningPipelineStateWithDescriptor:completionHandler:",
]

HOOKS = ("ShimMetal4Probe0", "ShimMetal4Probe1", "ShimMetal4Probe2", "ShimMetal4Probe3")


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


def read_text(label, d, name):
    return read(os.path.join(d, name)).decode("utf-8")


class TestMirrorSync(unittest.TestCase):
    def test_files_exist_in_both_dirs(self):
        for name in (METAL, RUNTIMEHOOKS):
            for label, d in DIRS.items():
                self.assertTrue(os.path.isfile(os.path.join(d, name)),
                                "%s/shim/overrides missing %s" % (label, name))

    def test_dirs_byte_identical(self):
        for name in (METAL, RUNTIMEHOOKS):
            a = read(os.path.join(DIRS["shim"], name))
            b = read(os.path.join(DIRS["tools-linux"], name))
            self.assertEqual(a, b, "%s differs between shim/overrides and "
                                   "tools-linux/shim/overrides" % name)


class TestMetal4Selectors(unittest.TestCase):
    def test_all_required_selectors_present(self):
        # The two override files together must carry all 14 selector strings
        # (resolved at runtime via NSSelectorFromString, so no SDK symbol is
        # referenced and a missing method simply skips its hook).
        for label, d in DIRS.items():
            combined = read_text(label, d, METAL) + read_text(label, d, RUNTIMEHOOKS)
            for sel in REQUIRED_SELECTORS:
                self.assertIn('"%s"' % sel, combined,
                              "%s: required selector %s missing from overrides" % (label, sel))

    def test_hooks_installed_via_runtime_lookup(self):
        # The existing runtime-resolution pattern: NSSelectorFromString +
        # class_getInstanceMethod + method_setImplementation. Selectors the
        # runtime lacks are skipped, never added via class_addMethod.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertIn("NSSelectorFromString", body, "%s: selector resolution missing" % label)
            self.assertIn("class_getInstanceMethod", body, "%s: method lookup missing" % label)
            self.assertIn("method_setImplementation", body, "%s: hook installation missing" % label)
            self.assertIn("kShimMetal4DeviceSels", body, "%s: MTLDevice selector table missing" % label)
            self.assertIn("kShimMetal4CompilerSels", body, "%s: MTL4Compiler selector table missing" % label)
            install = body[body.index("static void ShimMetal4Install"):]
            install = install[:install.index("__attribute__((constructor))")]
            self.assertNotIn("class_addMethod", install,
                             "%s: missing selectors must be skipped, not added" % label)
            init = body[body.index("static void ShimAbsorbInit(void)"):]
            self.assertIn("ShimMetal4Install(dc, kShimMetal4DeviceSels", init,
                          "%s: MTLDevice hooks must be installed on the device class" % label)
            self.assertIn("kShimMetal4CompilerSels", init,
                          "%s: MTL4Compiler hooks must be installed on the compiler class" % label)


class TestMetal4HooksObservationOnly(unittest.TestCase):
    def test_hooks_call_original_imp_and_return_result(self):
        # Each probe hook must call the stored original IMP with all arguments
        # and return the original result unchanged; observation must not touch
        # the return value or the error out-parameter.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            for hook in HOOKS:
                m = re.search(r"\bid %s\(id self, SEL _cmd[^)]*\)\s*\{(.*?)\n\}" % hook, body, re.S)
                self.assertIsNotNone(m, "%s: hook %s missing" % (label, hook))
                seg = m.group(1)
                self.assertRegex(seg, r"e->orig\)\(self, _cmd",
                                 "%s: %s must call the original IMP" % (label, hook))
                self.assertIn("ShimMetal4Observe(_cmd, r)", seg,
                              "%s: %s must observe the untouched result" % (label, hook))
                self.assertIn("return r;", seg,
                              "%s: %s must return the original result" % (label, hook))

    def test_observe_counts_and_logs_capped(self):
        # One counter per symbol; only the first SHIM_METAL4_LOG_CAP calls of
        # each symbol log a line, in the SHIM Metal4 <selector> call #n ->
        # ok|nil shape, through the SHIMLog gate.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            m = re.search(r"static void ShimMetal4Observe\(SEL _cmd, id result\)\s*\{(.*?)\n\}", body, re.S)
            self.assertIsNotNone(m, "%s: ShimMetal4Observe missing" % label)
            seg = m.group(1)
            self.assertRegex(seg, r"atomic_fetch_add\(&e->calls, 1\)",
                             "%s: per-symbol call counter missing" % label)
            self.assertRegex(seg, r"n <= SHIM_METAL4_LOG_CAP",
                             "%s: log cap not applied" % label)
            self.assertRegex(seg, r'SHIMLog\(@"SHIM Metal4 %s call #%d -> %@"',
                             "%s: capped log line format missing" % label)
            self.assertRegex(body, r"#define SHIM_METAL4_LOG_CAP 3",
                             "%s: log cap constant missing" % label)

    def test_self_probes_not_counted(self):
        # The shim's own init probes must not be counted as application calls:
        # (a) the newCompilerWithDescriptor: probe is wrapped in the self-call
        # flag, (b) the observe path checks the flag before counting, and
        # (c) the hooks are installed after the probe already ran on the real
        # IMP (original IMP first, hook second).
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertIn("static BOOL gMetal4SelfCall", body,
                          "%s: self-call flag missing" % label)
            init = body[body.index("static void ShimAbsorbInit(void)"):]
            flag_on = init.index("gMetal4SelfCall = YES;")
            probe = init.index("newCompilerWithDescriptor")
            flag_off = init.index("gMetal4SelfCall = NO;")
            self.assertLess(flag_on, probe,
                            "%s: self-call flag must wrap the probe" % label)
            self.assertLess(probe, flag_off,
                            "%s: self-call flag must wrap the probe" % label)
            install = init.index("ShimMetal4Install(")
            self.assertLess(probe, install,
                            "%s: hooks must be installed after the probe" % label)
            observe = body[body.index("static void ShimMetal4Observe"):]
            self.assertLess(observe.index("gMetal4SelfCall"), observe.index("e->calls"),
                            "%s: self-call check must precede the counter" % label)

    def test_logs_go_through_shim_log_gate(self):
        # Repo rule: every shim override logs through SHIMLog (not raw NSLog).
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertNotRegex(body, r"(?<![A-Za-z_])NSLog\(",
                                "%s: raw NSLog must not be used (use SHIMLog)" % label)
            self.assertIn('SHIMLog(@"SHIM Metal4', body,
                          "%s: SHIMLog usage for the Metal 4 matrix missing" % label)

    def test_supports_family_logging_preserved(self):
        # Card constraint: the existing supportsFamily: log in Metal.m (raw
        # family value) must survive the Metal 4 additions untouched.
        for label, d in DIRS.items():
            body = read_text(label, d, METAL)
            self.assertRegex(body, r"supportsFamily\(%ld\) -> %d",
                             "%s: supportsFamily log must be preserved" % label)
            self.assertIn("shim_supportsFamily", body,
                          "%s: shim_supportsFamily must be preserved" % label)


class TestNoAppSpecificContent(unittest.TestCase):
    def test_no_credentials_or_private_paths(self):
        for name in (METAL, RUNTIMEHOOKS):
            for label, d in DIRS.items():
                body = read_text(label, d, name)
                self.assertIsNone(CRED.search(body),
                                  "%s/%s: credential-shaped string" % (label, name))
                self.assertIsNone(ABSPATH.search(body),
                                  "%s/%s: private host path" % (label, name))

    def test_no_app_specific_markers(self):
        # Same generic shapes as test_log_truth: reverse-DNS publisher ids and
        # store-client library names. The concrete blocklist stays private.
        patterns = [r"com\.[a-z0-9-]+\.[a-z0-9-]+\.[a-z0-9-]+",
                    r"steam_?api", r"steamclient", r"steamapps"]
        for name in (METAL, RUNTIMEHOOKS):
            for label, d in DIRS.items():
                body = read_text(label, d, name).lower()
                for p in patterns:
                    self.assertIsNone(re.search(p, body),
                                      "%s/%s: app-specific marker %r" % (label, name, p))


if __name__ == "__main__":
    unittest.main(verbosity=2)
