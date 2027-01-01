#!/usr/bin/env python3
"""Static acceptance tests for the Metal 3 detection matrix (card: m3d03).

Standalone - no pytest, no build, no device. Verifies that the observation-only
Metal 3 probe hooks exist in the shim overrides: the generic object-argument
factory table plus the four dedicated-signature hooks, that every hook calls
the stored original IMP and returns its result untouched (the void async
factory keeps its void semantics), that per-selector logging is capped at the
first three calls, that the gMetal3SelfCall guard is checked before any
counter, that the hooks are installed inside ShimAbsorbInit after the Metal 4
matrix, that the Metal 3 family capability line and the requested-language-
version trace exist, that the Metal 4 matrix and the existing capability logs
survive untouched, that the two override trees stay byte-identical, and that
no app-specific content leaks into the public sources.

    python3 tools-linux/tests/test_metal3_probe.py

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

# The 13 Metal 3 selectors (card m3d03): 9 generic object-argument factories
# resolved from strings at runtime, plus 4 dedicated-signature hooks.
GENERIC_SELECTORS = [
    "newIOCommandQueueWithDescriptor:error:",
    "newIOFileHandleWithURL:error:",
    "newAccelerationStructureWithDescriptor:",
    "newIntersectionFunctionTableWithDescriptor:",
    "newBinaryArchiveWithDescriptor:error:",
    "newDynamicLibraryWithURL:error:",
    "newDynamicLibrary:error:",
    "newResidencySetWithDescriptor:error:",
    "newRasterizationRateMapWithDescriptor:",
]
SPECIAL_SELECTORS = [
    "newIOFileHandleWithURL:compressionMethod:error:",
    "newAccelerationStructureWithSize:",
    "newRenderPipelineStateWithMeshDescriptor:options:reflection:error:",
    "newRenderPipelineStateWithMeshDescriptor:completionHandler:",
]
# Dedicated hooks: (function, argument list that must reach the original IMP).
SPECIAL_HOOKS = {
    "ShimMetal3IOFileHandleCompression": "self, _cmd, url, method, error",
    "ShimMetal3ASWithSize": "self, _cmd, size",
    "ShimMetal3MeshRPState": "self, _cmd, descriptor, options, reflection, error",
    "ShimMetal3MeshRPStateAsync": "self, _cmd, descriptor, handler",
}
# Metal 4 matrix symbols that must survive the Metal 3 additions untouched.
METAL4_PRESERVED = ["kShimMetal4DeviceSels", "kShimMetal4CompilerSels",
                    "ShimMetal4Install", "ShimMetal4Observe", "gMetal4SelfCall",
                    "SHIM_METAL4_LOG_CAP"]
# Metal 4 selector names that must NOT leak into the Metal 3 tables.
METAL4_MARKERS = ["newMTL4CommandQueue", "newMachineLearningPipelineState",
                  "newCompilerWithDescriptor", "newTensorWithDescriptor",
                  "newCounterHeapWithDescriptor", "newTextureViewPoolWithDescriptor",
                  "newArgumentTableWithDescriptor", "newPipelineDataSetSerializer"]


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


def read_text(label, d, name):
    return read(os.path.join(d, name)).decode("utf-8")


def table_body(body, name):
    start = body.index(name)
    start = body.index("{", start)
    end = body.index("};", start)
    return body[start:end]


def func_body(body, name):
    m = re.search(r"\b(?:id|void|BOOL) %s\([^)]*\)\s*\{(.*?)\n\}" % re.escape(name), body, re.S)
    return m.group(1) if m else None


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


class TestMetal3Selectors(unittest.TestCase):
    def test_all_required_selectors_present(self):
        # All 13 selector strings must appear in the overrides (resolved at
        # runtime via NSSelectorFromString, so no SDK symbol is referenced and
        # a missing method simply skips its hook).
        for label, d in DIRS.items():
            combined = read_text(label, d, METAL) + read_text(label, d, RUNTIMEHOOKS)
            for sel in GENERIC_SELECTORS + SPECIAL_SELECTORS:
                self.assertIn('"%s"' % sel, combined,
                              "%s: required Metal 3 selector %s missing" % (label, sel))

    def test_selectors_live_in_metal3_tables(self):
        # The generic and dedicated selectors must sit in the Metal 3 tables,
        # and neither matrix may carry the other's selectors.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            gen = table_body(body, "kShimMetal3DeviceSels")
            special = table_body(body, "kShimMetal3SpecialSels")
            for sel in GENERIC_SELECTORS:
                self.assertIn('"%s"' % sel, gen,
                              "%s: %s missing from kShimMetal3DeviceSels" % (label, sel))
            for sel in SPECIAL_SELECTORS:
                self.assertIn('"%s"' % sel, special,
                              "%s: %s missing from kShimMetal3SpecialSels" % (label, sel))
            for marker in METAL4_MARKERS:
                self.assertNotIn(marker, gen, "%s: Metal 4 selector %s leaked into the Metal 3 device table" % (label, marker))
                self.assertNotIn(marker, special, "%s: Metal 4 selector %s leaked into the Metal 3 special table" % (label, marker))
            m4gen = table_body(body, "kShimMetal4DeviceSels")
            for sel in GENERIC_SELECTORS + SPECIAL_SELECTORS:
                self.assertNotIn('"%s"' % sel, m4gen,
                                 "%s: Metal 3 selector %s leaked into the Metal 4 device table" % (label, sel))

    def test_hooks_installed_via_runtime_lookup(self):
        # The existing runtime-resolution pattern: NSSelectorFromString +
        # class_getInstanceMethod + method_setImplementation. Selectors the
        # runtime lacks are skipped, never added via class_addMethod.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertIn("NSSelectorFromString", body, "%s: selector resolution missing" % label)
            self.assertIn("class_getInstanceMethod", body, "%s: method lookup missing" % label)
            self.assertIn("method_setImplementation", body, "%s: hook installation missing" % label)
            section = body[body.index("MARK: Metal 3 detection matrix"):]
            section = section[:section.index("static void ShimAbsorbInit")]
            self.assertNotIn("class_addMethod(", section,
                             "%s: missing Metal 3 selectors must be skipped, not added" % label)
            init = body[body.index("static void ShimAbsorbInit(void)"):]
            self.assertIn("ShimMetal3Install(dc, kShimMetal3DeviceSels", init,
                          "%s: generic Metal 3 hooks must be installed on the device class" % label)
            self.assertIn("kShimMetal3SpecialSels", init,
                          "%s: dedicated Metal 3 hooks must be installed too" % label)


class TestMetal3HooksObservationOnly(unittest.TestCase):
    def test_generic_hooks_call_original_imp_and_return_result(self):
        # Each generic probe must call the stored original IMP with all
        # arguments and return the original result unchanged; observation must
        # not touch the return value or the error out-parameter.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            for hook in ("ShimMetal3Probe1", "ShimMetal3Probe2"):
                seg = func_body(body, hook)
                self.assertIsNotNone(seg, "%s: hook %s missing" % (label, hook))
                self.assertRegex(seg, r"e->orig\)\(self, _cmd",
                                 "%s: %s must call the original IMP" % (label, hook))
                self.assertIn("ShimMetal3Observe(_cmd, r)", seg,
                              "%s: %s must observe the untouched result" % (label, hook))
                self.assertIn("return r;", seg,
                              "%s: %s must return the original result" % (label, hook))

    def test_special_hooks_forward_exact_arguments(self):
        # The dedicated-signature hooks must forward their exact argument list
        # (integer and NSError** forms included) to the original IMP.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            for hook, args in SPECIAL_HOOKS.items():
                seg = func_body(body, hook)
                self.assertIsNotNone(seg, "%s: hook %s missing" % (label, hook))
                self.assertIn(args, seg,
                              "%s: %s must forward %r to the original IMP" % (label, hook, args))
                self.assertRegex(seg, r"e->orig\)\(self, _cmd",
                                 "%s: %s must call the original IMP" % (label, hook))

    def test_void_async_hook_keeps_void_semantics(self):
        # The completionHandler factory returns void: its hook must be declared
        # void, forward the call, and never fabricate a return value.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertIn("static void ShimMetal3MeshRPStateAsync(id self, SEL _cmd", body,
                          "%s: async mesh hook must be void" % label)
            seg = func_body(body, "ShimMetal3MeshRPStateAsync")
            self.assertIsNotNone(seg, "%s: async mesh hook missing" % label)
            self.assertIn("((void (*)(id, SEL, id, id))e->orig)(self, _cmd, descriptor, handler)", seg,
                          "%s: async mesh hook must forward as void" % label)
            self.assertNotRegex(seg, r"return\s+\w+;",
                                "%s: void async hook must not return a value" % label)

    def test_observe_counts_and_logs_capped(self):
        # One counter per selector; only the first SHIM_METAL3_LOG_CAP calls of
        # each selector log a line, in the SHIM Metal3 <selector> call #n ->
        # ok|nil shape (void async logs call #n only), through the SHIMLog gate.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            seg = func_body(body, "ShimMetal3Observe")
            self.assertIsNotNone(seg, "%s: ShimMetal3Observe missing" % label)
            self.assertRegex(seg, r"atomic_fetch_add\(&e->calls, 1\)",
                             "%s: per-selector call counter missing" % label)
            self.assertRegex(seg, r"n <= SHIM_METAL3_LOG_CAP",
                             "%s: log cap not applied" % label)
            self.assertRegex(seg, r'SHIMLog\(@"SHIM Metal3 %s call #%d -> %@"',
                             "%s: capped ok|nil log line missing" % label)
            self.assertRegex(seg, r'SHIMLog\(@"SHIM Metal3 %s call #%d"',
                             "%s: void async call-only log line missing" % label)
            self.assertIn("e->voidAsync", seg,
                          "%s: void async log shape must branch on the selector" % label)
            self.assertRegex(body, r"#define SHIM_METAL3_LOG_CAP 3",
                             "%s: log cap constant missing" % label)

    def test_self_call_guard_precedes_counter(self):
        # The shim's own self-call flag must be checked before any counter is
        # touched, mirroring the Metal 4 guard (the shim currently calls none
        # of these factories; the check stays as the structural guarantee).
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertIn("static BOOL gMetal3SelfCall", body,
                          "%s: Metal 3 self-call flag missing" % label)
            seg = func_body(body, "ShimMetal3Observe")
            self.assertLess(seg.index("gMetal3SelfCall"), seg.index("e->calls"),
                            "%s: self-call check must precede the counter" % label)

    def test_install_point_after_metal4_inside_init(self):
        # The Metal 3 hooks are installed inside ShimAbsorbInit, after the
        # whole Metal 4 matrix, and the matrix is defined before the init.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertLess(body.index("MARK: Metal 3 detection matrix"),
                            body.index("static void ShimAbsorbInit"),
                            "%s: Metal 3 matrix must be defined before ShimAbsorbInit" % label)
            init = body[body.index("static void ShimAbsorbInit(void)"):]
            m4 = init.index("ShimMetal4Install(dc, kShimMetal4DeviceSels")
            m3 = init.index("ShimMetal3Install(dc, kShimMetal3DeviceSels")
            self.assertLess(m4, m3,
                            "%s: Metal 3 hooks must be installed after the Metal 4 matrix" % label)
            self.assertEqual(init.count("ShimMetal3Install("), 2,
                             "%s: exactly the generic and special installs may run" % label)

    def test_logs_go_through_shim_log_gate(self):
        # Repo rule: every shim override logs through SHIMLog (not raw NSLog).
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertNotRegex(body, r"(?<![A-Za-z_])NSLog\(",
                                "%s: raw NSLog must not be used (use SHIMLog)" % label)
            self.assertIn('SHIMLog(@"SHIM Metal3', body,
                          "%s: SHIMLog usage for the Metal 3 matrix missing" % label)


class TestMetal3CapabilityAndLanguageTrace(unittest.TestCase):
    def test_metal3_family_log_present_after_hooks(self):
        # Card m3d03: Metal.m logs the real supportsFamily: result for the
        # Metal 3 family, after the capability hooks are installed.
        for label, d in DIRS.items():
            body = read_text(label, d, METAL)
            self.assertRegex(body, r'SHIMLog\(@"SHIM Metal3 supportsFamily\(MTLGPUFamilyMetal3=%ld\) -> %d"',
                             "%s: Metal 3 family capability log missing" % label)
            self.assertIn("[d supportsFamily:MTLGPUFamilyMetal3]", body,
                          "%s: the log must read the real supportsFamily: result" % label)
            ctor = body[body.index("shim_metal_probe(void)"):]
            self.assertLess(ctor.index("method_setImplementation"),
                            ctor.index("MTLGPUFamilyMetal3"),
                            "%s: the family log must run after the hooks are installed" % label)

    def test_existing_family_log_preserved(self):
        # Card constraint: the existing supportsFamily: log in Metal.m (raw
        # family value) and shim_supportsFamily must survive untouched.
        for label, d in DIRS.items():
            body = read_text(label, d, METAL)
            self.assertRegex(body, r"supportsFamily\(%ld\) -> %d",
                             "%s: supportsFamily log must be preserved" % label)
            self.assertIn("shim_supportsFamily", body,
                          "%s: shim_supportsFamily must be preserved" % label)

    def test_language_version_trace(self):
        # The newLibraryWithSource hook must trace the requested language
        # version through a runtime-resolved, respondsToSelector-guarded read,
        # capped at the first requests, without touching the compile result.
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            self.assertIn("languageVersion", body, "%s: languageVersion trace missing" % label)
            self.assertIn("respondsToSelector", body,
                          "%s: languageVersion read must be guarded by respondsToSelector" % label)
            self.assertIn('SHIMLog(@"SHIM Metal3 languageVersion=%ld"', body,
                          "%s: languageVersion value log missing" % label)
            self.assertIn('SHIMLog(@"SHIM Metal3 languageVersion=absent")', body,
                          "%s: languageVersion absent log missing" % label)
            self.assertIn("@protocol ShimMetal3LanguageVersionRequest", body,
                          "%s: local languageVersion protocol missing" % label)
            seg = func_body(body, "ShimMetal3LogLanguageVersion")
            self.assertIsNotNone(seg, "%s: languageVersion helper missing" % label)
            self.assertRegex(seg, r"atomic_fetch_add\(&logged, 1\) >= SHIM_METAL3_LOG_CAP",
                             "%s: helper must cap the number of traces" % label)
            libsrc = func_body(body, "ShimLibSource")
            self.assertIsNotNone(libsrc, "%s: ShimLibSource missing" % label)
            self.assertIn("ShimMetal3LogLanguageVersion(opts)", libsrc,
                          "%s: newLibraryWithSource hook must trace the language version" % label)


class TestMetal4Preserved(unittest.TestCase):
    def test_metal4_symbols_survive(self):
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            for sym in METAL4_PRESERVED:
                self.assertIn(sym, body, "%s: Metal 4 symbol %s must survive" % (label, sym))
            self.assertIn("ShimMetal4Install(dc, kShimMetal4DeviceSels", body,
                          "%s: Metal 4 device install must survive" % label)

    def test_metal4_device_table_unchanged(self):
        for label, d in DIRS.items():
            body = read_text(label, d, RUNTIMEHOOKS)
            m4 = table_body(body, "kShimMetal4DeviceSels")
            for sel in ["newMTL4CommandQueue", "newMTL4CommandQueueWithDescriptor:error:",
                        "newCommandBuffer", "newCommandAllocator",
                        "newCommandAllocatorWithDescriptor:error:",
                        "newArgumentTableWithDescriptor:error:",
                        "newCounterHeapWithDescriptor:error:",
                        "newTextureViewPoolWithDescriptor:error:",
                        "newPipelineDataSetSerializerWithDescriptor:",
                        "newTensorWithDescriptor:error:",
                        "newTensorWithDescriptor:attachments:error:",
                        "newCompilerWithDescriptor:error:"]:
                self.assertIn('"%s"' % sel, m4,
                              "%s: Metal 4 selector %s missing from its table" % (label, sel))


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
        # Same generic shapes as test_log_truth / test_metal4_probe: reverse-DNS
        # publisher ids and store-client library names. The concrete blocklist
        # stays private.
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
