#!/usr/bin/env python3
"""Static acceptance tests for the Metal 3 spatial scaler observation (card: m3d02).

Standalone - no pytest, no build, no device. Verifies that the observation-only
P3 probes exist in the shim overrides: the single-colon Metal 3 spatial factory
selector resolved at runtime, its hook calling the stored original IMP and
returning the result untouched, the per-symbol counter with a first-3 log cap
and the gSelfMaking guard, the descriptor configuration logging (spatial plus
the P1 temporal completion), the owner-aware bounded encodeToCommandBuffer:
watch on the concrete classes of the returned scalers, the skip of owners
already carrying a P1/P4/P3 hook, and that the Metal 3 temporal / Metal 4
probes survive unchanged. The two override trees must stay byte-identical and
no app-specific content may leak into the public sources.

    python3 tools-linux/tests/test_metal3_metalfx.py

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

METALFX = "MetalFX.m"

# Same credential/private-path shapes as test_log_truth.py and
# test_metal4_metalfx.py (the concrete app blocklist stays private).
CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")
ABSPATH = re.compile("/" + "data" + "/(machpad|worktree)")
MARKERS = [r"com\.[a-z0-9-]+\.[a-z0-9-]+\.[a-z0-9-]+",
           r"steam_?api", r"steamclient", r"steamapps"]

SPATIAL_CLASS = "MTLFXSpatialScalerDescriptor"
# Exact single-colon Metal 3 factory selector. Checks use the quoted form:
# the Metal 4 two-colon name (newSpatialScalerWithDevice:compiler:) cannot
# satisfy it, so the check is not masked by the Metal 4 variant.
P3_FACTORY_SELECTOR = "newSpatialScalerWithDevice:"

# P3 observation hooks: (function, stored original IMP, call counter).
P3_CREATION_HOOKS = [("MfxNewSS3", "gNewSS3Orig", "gP3NewSS")]

# Descriptor property selectors probed at runtime (all must appear).
SPATIAL_DESC_PROPS = ["inputWidth", "inputHeight", "outputWidth", "outputHeight",
                      "colorTextureFormat", "outputTextureFormat", "colorProcessingMode"]
TEMPORAL_DESC_PROPS = ["inputWidth", "inputHeight", "outputWidth", "outputHeight",
                       "colorTextureFormat", "outputTextureFormat",
                       "isAutoExposureEnabled", "isInputContentPropertiesEnabled",
                       "inputContentMinScale", "inputContentMaxScale",
                       "isReactiveMaskTextureEnabled", "reactiveMaskTextureFormat",
                       "requiresSynchronousInitialization"]

# Metal 3 / Metal 4 markers that must survive unchanged (quoted selector
# strings plus the existing hook symbols).
PRESERVED_SELECTORS = ['\"newTemporalScalerWithDevice:\"',
                       '\"newTemporalScalerWithDevice:compiler:\"',
                       '\"newFrameInterpolatorWithDevice:\"',
                       '\"newFrameInterpolatorWithDevice:compiler:\"',
                       '\"supportsMetal4FX:\"']
PRESERVED_SYMBOLS = ["MfxEncode", "MfxP4Encode", "MfxSupportsM4", "MfxSupportsM4X",
                     "MfxP4RecordFX", "MfxP4MethodOwner", "MfxNewTemporalScaler",
                     "MfxNewFI", "MfxNewFI4", "MfxNewTS4", "MfxNewTDS4", "MfxNewSS4",
                     "gEncOrig", "gNewTSOrig", "gP4EncHookCls", "gP4SupHookCls"]


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


def read_text(label, d, name):
    return read(os.path.join(d, name)).decode("utf-8")


def hook_body(body, decl, name):
    """Body of `name`'s definition, matched on its declaration prefix."""
    m = re.search(r"\b%s\s*\*?\s*%s\([^)]*\)\s*\{(.*?)\n\}" % (decl, name), body, re.S)
    return m.group(1) if m else None


class TestMirrorSync(unittest.TestCase):
    def test_files_exist_in_both_dirs(self):
        for label, d in DIRS.items():
            self.assertTrue(os.path.isfile(os.path.join(d, METALFX)),
                            "%s/shim/overrides missing %s" % (label, METALFX))

    def test_dirs_byte_identical(self):
        a = read(os.path.join(DIRS["shim"], METALFX))
        b = read(os.path.join(DIRS["tools-linux"], METALFX))
        self.assertEqual(a, b, "%s differs between shim/overrides and "
                               "tools-linux/shim/overrides" % METALFX)


class TestSpatialFactoryObservation(unittest.TestCase):
    def test_class_and_exact_single_colon_selector_present(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            self.assertIn(SPATIAL_CLASS, body,
                          "%s: spatial descriptor class %s missing" % (label, SPATIAL_CLASS))
            self.assertIn('\"%s\"' % P3_FACTORY_SELECTOR, body,
                          "%s: exact single-colon selector %s missing" % (label, P3_FACTORY_SELECTOR))
            self.assertIn('NSSelectorFromString(@"%s")' % P3_FACTORY_SELECTOR, body,
                          "%s: selector must be resolved from a string at runtime" % label)

    def test_p3_factory_hook_calls_original_and_returns_result(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            for hook, orig, counter in P3_CREATION_HOOKS:
                seg = hook_body(body, "id", hook)
                self.assertIsNotNone(seg, "%s: hook %s missing" % (label, hook))
                self.assertIn("%s)(self, _cmd" % orig, seg,
                              "%s: %s must call the original IMP" % (label, hook))
                self.assertIn("return r;", seg,
                              "%s: %s must return the original result" % (label, hook))
                self.assertIn("atomic_fetch_add(&%s, 1)" % counter, seg,
                              "%s: %s per-symbol counter missing" % (label, hook))
                self.assertRegex(seg, r"n <= 3",
                                 "%s: %s log cap not applied" % (label, hook))
                self.assertLess(seg.index("gSelfMaking"), seg.index("atomic_fetch_add"),
                                "%s: %s self-call check must precede the counter" % (label, hook))

    def test_p3_factory_logs_descriptor_config(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            seg = hook_body(body, "id", "MfxNewSS3")
            self.assertIsNotNone(seg, "%s: MfxNewSS3 missing" % label)
            self.assertIn("MfxP3DescriptorConfig(self)", seg,
                          "%s: factory log must carry the descriptor config" % label)
            cfg = hook_body(body, "NSString *", "MfxP3DescriptorConfig")
            self.assertIsNotNone(cfg, "%s: MfxP3DescriptorConfig missing" % label)
            for prop in SPATIAL_DESC_PROPS:
                self.assertIn('\"%s\"' % prop, cfg,
                              "%s: spatial descriptor property %s missing" % (label, prop))
            self.assertIn("MfxDescNSUInteger", cfg,
                          "%s: size probing helper missing" % label)
            self.assertIn("MfxDescFormat", cfg,
                          "%s: format probing helper missing" % label)

    def test_p1_temporal_descriptor_completion(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            seg = hook_body(body, "id", "MfxNewTemporalScaler")
            self.assertIsNotNone(seg, "%s: MfxNewTemporalScaler missing" % label)
            self.assertIn("MfxLogTemporalDescriptor(self, n)", seg,
                          "%s: temporal factory must log the descriptor config" % label)
            self.assertRegex(seg, r"if \(n <= 3\) MfxLogTemporalDescriptor",
                             "%s: config log must be capped to the first 3 calls" % label)
            self.assertIn("call #%u -> %@", seg,
                          "%s: existing P1 factory log semantics must survive" % label)
            tdesc = hook_body(body, "void", "MfxLogTemporalDescriptor")
            self.assertIsNotNone(tdesc, "%s: MfxLogTemporalDescriptor missing" % label)
            for prop in TEMPORAL_DESC_PROPS:
                self.assertIn('\"%s\"' % prop, tdesc,
                              "%s: temporal descriptor property %s missing" % (label, prop))


class TestSpatialEncodeObservation(unittest.TestCase):
    def test_encode_hook_exists_and_calls_original(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            seg = hook_body(body, "void", "MfxP3Encode")
            self.assertIsNotNone(seg, "%s: MfxP3Encode missing" % label)
            self.assertIn("MfxP3FindOrig(object_getClass(self))", seg,
                          "%s: encode hook must resolve the stored original IMP" % label)
            self.assertIn("orig)(self, _cmd, cb)", seg,
                          "%s: encode hook must call the original IMP" % label)
            self.assertIn("atomic_fetch_add(&gP3EncN, 1)", seg,
                          "%s: encode hook counter missing" % label)
            self.assertRegex(seg, r"n <= 3",
                             "%s: encode hook log cap not applied" % label)
            self.assertIn('NSSelectorFromString(@"encodeToCommandBuffer:")', body,
                          "%s: encodeToCommandBuffer: watch missing" % label)
            self.assertIn("(IMP)MfxP3Encode", body,
                          "%s: encode hook installation missing" % label)

    def test_encode_hook_owner_aware_and_bounded(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            rec = hook_body(body, "void", "MfxP3RecordScaler")
            self.assertIsNotNone(rec, "%s: MfxP3RecordScaler missing" % label)
            self.assertIn("MfxP4MethodOwner(c, encSel)", rec,
                          "%s: install path must resolve the Method owner" % label)
            self.assertIn("gP3EncHookCls[gP3EncHookN] = owner", rec,
                          "%s: encode table must register the owner class" % label)
            self.assertIn("gP3EncHookOrig[gP3EncHookN] = cur", rec,
                          "%s: encode table must store the original IMP" % label)
            self.assertIn("gP3EncHookCls[i] == owner", rec,
                          "%s: duplicate-owner skip missing" % label)
            self.assertIn("gP3EncHookN >= MFX_P3_ENC_HOOK_MAX", rec,
                          "%s: encode hook table bound missing" % label)
            self.assertIn("#define MFX_P3_ENC_HOOK_MAX 8", body,
                          "%s: P3 encode table size missing" % label)

    def test_encode_hook_skips_existing_hooks(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            rec = hook_body(body, "void", "MfxP3RecordScaler")
            self.assertIsNotNone(rec, "%s: MfxP3RecordScaler missing" % label)
            for imp in ("(IMP)MfxEncode", "(IMP)MfxP4Encode", "(IMP)MfxP3Encode"):
                self.assertIn(imp, rec,
                              "%s: existing-hook skip for %s missing" % (label, imp))
            self.assertIn("has no encodeToCommandBuffer:", rec,
                          "%s: missing-method safe skip missing" % label)
            # The skip must precede any table write / implementation patch.
            self.assertLess(rec.index("(IMP)MfxEncode"),
                            rec.index("method_setImplementation"),
                            "%s: existing-hook skip must come before install" % label)

    def test_p3_does_not_wire_into_fi(self):
        # P3 functions must not touch the FI production path or the P1
        # scaler state: observation only.
        decls = {"MfxNewSS3": "id", "MfxP3Encode": "void",
                 "MfxP3RecordScaler": "void", "MfxP3FindOrig": "IMP",
                 "MfxP3DescriptorConfig": "NSString *"}
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            for fn, decl in decls.items():
                seg = hook_body(body, decl, fn)
                self.assertIsNotNone(seg, "%s: %s missing" % (label, fn))
                self.assertNotIn("MfxFIProduce", seg,
                                 "%s: %s must not wire into FI production" % (label, fn))
                self.assertNotIn("MfxFIEnsure", seg,
                                 "%s: %s must not wire into FI creation" % (label, fn))
                self.assertNotIn("gScaler", seg,
                                 "%s: %s must not touch the P1 scaler state" % (label, fn))


class TestConstructorInstallAndSafety(unittest.TestCase):
    def test_constructor_installs_p3_via_runtime_lookup(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            s = body.index("P3: Metal 3 spatial scaler factory observation")
            e = body.index("// Present boundary: interpolated frames go out here.", s)
            install = body[s:e]
            self.assertIn('NSClassFromString(@"%s")' % SPATIAL_CLASS, install,
                          "%s: P3 install must resolve the class at runtime" % label)
            self.assertIn('NSSelectorFromString(@"%s")' % P3_FACTORY_SELECTOR, install,
                          "%s: P3 install must resolve the selector at runtime" % label)
            self.assertIn("class_getInstanceMethod", install,
                          "%s: P3 install must look the method up" % label)
            self.assertIn("method_setImplementation(m, (IMP)MfxNewSS3)", install,
                          "%s: P3 install must store + install the hook" % label)
            self.assertIn("gNewSS3Orig", install,
                          "%s: P3 original IMP slot missing" % label)
            self.assertIn("P3 spatial probe disabled", install,
                          "%s: missing-class fallback log missing" % label)
            self.assertIn("P1+P2+P3+P4+FI hooks installed", body,
                          "%s: constructor done log should mention P3" % label)

    def test_respondsToSelector_guards_present(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            self.assertIn("respondsToSelector:", body,
                          "%s: property probes must be respondsToSelector-guarded" % label)
            for prop in SPATIAL_DESC_PROPS + TEMPORAL_DESC_PROPS:
                self.assertIn('\"%s\"' % prop, body,
                              "%s: descriptor property selector %s missing" % (label, prop))

    def test_no_class_addMethod_no_raw_nslog(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            # Call form only: the bare name may legitimately appear in
            # comments stating the no-add safety property.
            self.assertNotIn("class_addMethod(", body,
                             "%s: missing methods must be skipped, not added" % label)
            self.assertNotRegex(body, r"(?<![A-Za-z_])NSLog\(",
                                "%s: raw NSLog must not be used" % label)
            self.assertIn('MfxLog(@"P3 ', body,
                          "%s: P3 logging must go through MfxLog" % label)

    def test_preserved_p1_p2_p4_markers(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            for sel in PRESERVED_SELECTORS:
                self.assertIn(sel, body,
                              "%s: preserved selector %s missing" % (label, sel))
            for sym in PRESERVED_SYMBOLS:
                self.assertIn(sym, body,
                              "%s: preserved symbol %s missing" % (label, sym))


class TestNoAppSpecificContent(unittest.TestCase):
    def test_no_credentials_or_private_paths(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            self.assertIsNone(CRED.search(body),
                              "%s/%s: credential-shaped string" % (label, METALFX))
            self.assertIsNone(ABSPATH.search(body),
                              "%s/%s: private host path" % (label, METALFX))

    def test_no_app_specific_markers(self):
        # Same generic shapes as test_log_truth/test_metal4_metalfx: the
        # concrete blocklist stays private.
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX).lower()
            for p in MARKERS:
                self.assertIsNone(re.search(p, body),
                                  "%s/%s: app-specific marker %r" % (label, METALFX, p))


if __name__ == "__main__":
    unittest.main(verbosity=2)
