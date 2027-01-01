#!/usr/bin/env python3
"""Static acceptance tests for the Metal 4 MetalFX variant probes (card: m4d02).

Standalone - no pytest, no build, no device. Verifies that the observation-only
Metal 4 MetalFX probes exist in the shim overrides: the four Metal 4 descriptor
factory selectors (device+compiler) resolved at runtime, each hook calling the
stored original IMP and returning its result untouched, per-symbol counters
with a first-3 log cap, the encodeToCommandBuffer: watch on the concrete
classes of the returned MTL4 FX objects, the self-call guard, and that the
Metal 3 probes survive. The two override trees must stay byte-identical and no
app-specific content may leak into the public sources.

    python3 tools-linux/tests/test_metal4_metalfx.py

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
# test_metal4_probe.py (the concrete app blocklist stays private).
CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")
ABSPATH = re.compile("/" + "data" + "/(machpad|worktree)")
MARKERS = [r"com\.[a-z0-9-]+\.[a-z0-9-]+\.[a-z0-9-]+",
           r"steam_?api", r"steamclient", r"steamapps"]

# The four Metal 4 descriptor factories (device + compiler); exact names per
# the Apple documentation JSON the card was verified against.
M4_SELECTORS = [
    "newFrameInterpolatorWithDevice:compiler:",
    "newTemporalScalerWithDevice:compiler:",
    "newTemporalDenoisedScalerWithDevice:compiler:",
    "newSpatialScalerWithDevice:compiler:",
]
DESCRIPTOR_CLASSES = [
    "MTLFXFrameInterpolatorDescriptor",
    "MTLFXTemporalScalerDescriptor",
    "MTLFXTemporalDenoisedScalerDescriptor",
    "MTLFXSpatialScalerDescriptor",
]
# Metal 3 selectors that must survive. The two factory names are checked in
# exact quoted form so the one-colon Metal 3 names are not masked by the
# two-colon Metal 4 names; supportsDevice: only ever appears as a
# @selector(...) argument, so it is checked bare.
METAL3_FACTORY_SELECTORS = [
    "newTemporalScalerWithDevice:",
    "newFrameInterpolatorWithDevice:",
]
METAL3_BARE_SELECTORS = ["supportsDevice:"]

# New P4 observation hooks: (function, stored original IMP, call counter).
CREATION_HOOKS = [
    ("MfxNewFI4", "gNewFI4Orig", "gP4NewFI4"),
    ("MfxNewTS4", "gNewTS4Orig", "gP4NewTS4"),
    ("MfxNewTDS4", "gNewTDS4Orig", "gP4NewTDS4"),
    ("MfxNewSS4", "gNewSS4Orig", "gP4NewSS4"),
]


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


def read_text(label, d, name):
    return read(os.path.join(d, name)).decode("utf-8")


def hook_body(body, decl, name):
    """Body of `name`'s definition, matched on its declaration prefix."""
    m = re.search(r"\b%s %s\([^)]*\)\s*\{(.*?)\n\}" % (decl, name), body, re.S)
    return m.group(1) if m else None


def p4_regions(body):
    """The P4 probe code: hook section + constructor install section."""
    s = body.index("P4: Metal 4 MetalFX variant probes")
    e = body.index("// Present one interpolated drawable", s)
    hooks = body[s:e]
    cs = body.index("// P4: Metal 4 FX variant probes (observation only)")
    ce = body.index("// Present boundary: interpolated frames go out here.", cs)
    return hooks + "\n" + body[cs:ce]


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


class TestMetal4Selectors(unittest.TestCase):
    def test_m4_selectors_and_descriptor_classes_present(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            for sel in M4_SELECTORS:
                self.assertIn('"%s"' % sel, body,
                              "%s: Metal 4 selector %s missing from overrides" % (label, sel))
            for cls in DESCRIPTOR_CLASSES:
                self.assertIn(cls, body,
                              "%s: descriptor class %s missing from overrides" % (label, cls))
            self.assertIn("supportsMetal4FX:", body,
                          "%s: supportsMetal4FX: coverage missing" % label)

    def test_install_path_uses_runtime_lookup(self):
        # The existing runtime-resolution pattern (NSSelectorFromString +
        # class_getInstanceMethod + method_setImplementation) must carry the
        # new probes; a missing method is skipped, never added.
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            p4 = p4_regions(body)
            self.assertIn("NSSelectorFromString", p4,
                          "%s: P4 selector resolution missing" % label)
            self.assertIn("class_getInstanceMethod", p4,
                          "%s: P4 method lookup missing" % label)
            self.assertIn("method_setImplementation", p4,
                          "%s: P4 hook installation missing" % label)
            # Call form only: the bare name may legitimately appear in
            # comments stating the no-add safety property.
            self.assertNotIn("class_addMethod(", body,
                             "%s: missing methods must be skipped, not added" % label)

    def test_metal3_selectors_preserved(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            for sel in METAL3_FACTORY_SELECTORS:
                self.assertIn('"%s"' % sel, body,
                              "%s: Metal 3 selector %s must survive" % (label, sel))
            for sel in METAL3_BARE_SELECTORS:
                self.assertIn(sel, body,
                              "%s: Metal 3 selector %s must survive" % (label, sel))


class TestMetal4HooksObservationOnly(unittest.TestCase):
    def test_creation_hooks_call_original_and_return_result(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            for hook, orig, counter in CREATION_HOOKS:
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

    def test_supports_hook_calls_original_and_returns_result(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            seg = hook_body(body, "BOOL", "MfxSupportsM4X")
            self.assertIsNotNone(seg, "%s: MfxSupportsM4X missing" % label)
            self.assertIn("orig)(cls, _cmd", seg,
                          "%s: supports hook must call the original IMP" % label)
            self.assertIn("return r;", seg,
                          "%s: supports hook must return the original result" % label)
            self.assertIn("atomic_fetch_add(&gP4SupM4, 1)", seg,
                          "%s: supports hook counter missing" % label)
            self.assertRegex(seg, r"n <= 3",
                             "%s: supports hook log cap not applied" % label)

    def test_per_class_orig_registry_for_supports_hook(self):
        # Review fix (proof 1): the +supportsMetal4FX: original must be
        # registered per hooked owner class; a single shared slot would let
        # a later descriptor's original override an earlier one's, sending
        # earlier classes to the wrong implementation.
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            self.assertNotIn("gSupM4XOrig", body,
                             "%s: single-slot supports original must be gone" % label)
            for sym in ("gP4SupHookCls", "gP4SupHookOrig", "gP4SupHookN",
                        "MfxP4FindSupOrig", "MFX_P4_SUP_HOOK_MAX"):
                self.assertIn(sym, body,
                              "%s: per-class supports registry symbol %s missing" % (label, sym))
            seg = hook_body(body, "BOOL", "MfxSupportsM4X")
            self.assertIsNotNone(seg, "%s: MfxSupportsM4X missing" % label)
            self.assertIn("MfxP4FindSupOrig((Class)cls)", seg,
                          "%s: supports hook must resolve the receiver's own original" % label)
            install = hook_body(body, "int", "MfxHookSupM4X")
            self.assertIsNotNone(install, "%s: MfxHookSupM4X missing" % label)
            self.assertIn("gP4SupHookCls[gP4SupHookN] = owner", install,
                          "%s: registry must store owner + its own original" % label)
            # Shared/hooked Methods are never hooked twice, our own hooks are
            # never stored as originals, and the registry cannot overflow.
            self.assertIn("(IMP)MfxSupportsM4", install,
                          "%s: already-observed early exit missing" % label)
            self.assertIn("(IMP)MfxSupportsM4X", install,
                          "%s: already-observed early exit missing" % label)
            self.assertIn("gP4SupHookCls[i] == owner", install,
                          "%s: owner already-registered check missing" % label)
            self.assertIn("gP4SupHookN >= MFX_P4_SUP_HOOK_MAX", install,
                          "%s: registry bound missing" % label)

    def test_encode_hook_owner_class_tracking(self):
        # Review fix (proof 1): class_getInstanceMethod can return an inherited
        # Method; the install must patch and register the Method's owner class
        # so sibling instances sharing it still reach the original IMP instead
        # of the chain lookup failing and the encode being swallowed.
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            for sym in ("MfxP4MethodOwner", "MfxP4ClassMethodOwner"):
                self.assertIn(sym, body,
                              "%s: owner-class resolver %s missing" % (label, sym))
            rec = hook_body(body, "void", "MfxP4RecordFX")
            self.assertIsNotNone(rec, "%s: MfxP4RecordFX missing" % label)
            self.assertIn("MfxP4MethodOwner(c, encSel)", rec,
                          "%s: install path must resolve the Method owner" % label)
            self.assertIn("gP4EncHookCls[gP4EncHookN] = owner", rec,
                          "%s: encode table must register the owner class" % label)
            self.assertIn("gP4EncHookCls[i] == owner", rec,
                          "%s: already-hooked check must compare owners" % label)
            sup = hook_body(body, "int", "MfxHookSupM4X")
            self.assertIsNotNone(sup, "%s: MfxHookSupM4X missing" % label)
            self.assertIn("MfxP4ClassMethodOwner(cls, sel)", sup,
                          "%s: supports install must resolve the Method owner" % label)
            self.assertIn("gP4SupHookCls[gP4SupHookN] = owner", sup,
                          "%s: supports registry must register the owner class" % label)

    def test_encode_hook_calls_original_imp_and_is_capped(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            seg = hook_body(body, "void", "MfxP4Encode")
            self.assertIsNotNone(seg, "%s: MfxP4Encode missing" % label)
            self.assertIn("MfxP4FindOrig(object_getClass(self))", seg,
                          "%s: encode hook must resolve the stored original IMP" % label)
            self.assertIn("orig)(self, _cmd, cb)", seg,
                          "%s: encode hook must call the original IMP" % label)
            self.assertIn("atomic_fetch_add(&gP4EncN, 1)", seg,
                          "%s: encode hook counter missing" % label)
            self.assertRegex(seg, r"n <= 3",
                             "%s: encode hook log cap not applied" % label)
            # installed on the concrete class via runtime lookup, bounded table
            self.assertIn('NSSelectorFromString(@"encodeToCommandBuffer:")', body,
                          "%s: encodeToCommandBuffer: watch missing" % label)
            self.assertIn("(IMP)MfxP4Encode", body,
                          "%s: encode hook installation missing" % label)
            self.assertIn("gP4EncHookN >= MFX_P4_ENC_HOOK_MAX", body,
                          "%s: encode hook table bound missing" % label)

    def test_p4_is_observation_only(self):
        # The P4 probes must not feed the frame-interpolation path: no call
        # into the FI production routine from the P4 code.
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            p4 = p4_regions(body)
            self.assertNotIn("MfxFIProduce", p4,
                             "%s: P4 must not wire into FI production" % label)

    def test_logs_go_through_shim_log_gate(self):
        # Repo rule: shim logs go through the MfxLog/SHIMLog gate, never raw
        # NSLog (iOS redacts dynamic NSLog strings).
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            self.assertNotRegex(body, r"(?<![A-Za-z_])NSLog\(",
                                "%s: raw NSLog must not be used" % label)
            self.assertIn('MfxLog(@"P4 ', body,
                          "%s: P4 logging through MfxLog missing" % label)


class TestNoAppSpecificContent(unittest.TestCase):
    def test_no_credentials_or_private_paths(self):
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX)
            self.assertIsNone(CRED.search(body),
                              "%s/%s: credential-shaped string" % (label, METALFX))
            self.assertIsNone(ABSPATH.search(body),
                              "%s/%s: private host path" % (label, METALFX))

    def test_no_app_specific_markers(self):
        # Same generic shapes as test_log_truth/test_metal4_probe: reverse-DNS
        # publisher ids and store-client library names. The concrete blocklist
        # stays private.
        for label, d in DIRS.items():
            body = read_text(label, d, METALFX).lower()
            for p in MARKERS:
                self.assertIsNone(re.search(p, body),
                                  "%s/%s: app-specific marker %r" % (label, METALFX, p))


if __name__ == "__main__":
    unittest.main(verbosity=2)
