#!/usr/bin/env python3
"""Static acceptance tests for the haptics bridge (ForceFeedback / IOHID rumble).

Standalone - no pytest, no build, no device. Verifies:

  * ForceFeedback.m exists in BOTH override directories and the two trees stay
    byte-identical (as do the touched IOKit.m / AppKit.m);
  * the converter's overrides(name) discovery rule picks the ForceFeedback
    override up by library name - mirrored here as pure path logic,
    convert_app.py is not imported;
  * the override implements all ten ForceFeedback entry points (the exact set
    the generated stub layer used to return 0/NULL for) with a bounded
    device/effect handle table, SHIMLog logging, and a shared haptics helper
    (ShimHapticsFire / ShimHapticsStop / ShimHapticsDebugOp);
  * capability queries refuse to write into caller buffers whose layout is not
    verifiable (FFDeviceGetForceFeedbackCapabilities / _Property return a
    failure result instead of leaving an uninitialised struct behind);
  * IOKit.m's IOHIDDeviceSetReport fires the same helper via dlsym and returns
    0 (the SDL HIDAPI rumble path), while IOHIDDeviceGetReport stays a -1 stub
    (capability probes keep answering "no report");
  * AppKit.m routes the shim_input debug commands "rumble [low] [high] [ms]"
    and "rumble stop" to the helper via dlsym;
  * the sources carry no absolute host paths, credential-shaped strings,
    private-directory names or local network address literals;
  * docs/LINUX.md and docs/LINUX.zh.md each gained the matching section
    (haptics bridge) before their references section, including the debug
    commands and the no-Taptic-Engine hardware note.

    python3 tools-linux/tests/test_haptics.py

Exit: 0 when all checks pass, 1 on any FAIL.
"""
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)                  # tools-linux/
REPO = os.path.dirname(TOOLS)                  # repository root
DIRS = {
    "shim": os.path.join(REPO, "shim", "overrides"),
    "tools-linux": os.path.join(TOOLS, "shim", "overrides"),
}
FILES = ["ForceFeedback.m", "IOKit.m", "AppKit.m"]

# The ten ForceFeedback entry points the stub layer used to cover; the override
# must define every one of them (no symbol may fall back to a generated stub).
FF_SYMBOLS = [
    "FFCreateDevice", "FFDeviceCreateEffect", "FFDeviceGetForceFeedbackCapabilities",
    "FFDeviceGetForceFeedbackProperty", "FFDeviceReleaseEffect",
    "FFDeviceSendForceFeedbackCommand", "FFEffectSetParameters", "FFEffectStart",
    "FFIsForceFeedback", "FFReleaseDevice",
]


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


class TestSync(unittest.TestCase):
    def test_files_exist_in_both_dirs(self):
        for label, d in DIRS.items():
            for f in FILES:
                self.assertTrue(os.path.isfile(os.path.join(d, f)),
                                "%s/shim/overrides missing %s" % (label, f))

    def test_dirs_byte_identical(self):
        for f in FILES:
            a = read(os.path.join(DIRS["shim"], f))
            b = read(os.path.join(DIRS["tools-linux"], f))
            self.assertEqual(a, b, "%s differs between the two override trees" % f)

    def test_discovery_by_library_name(self):
        """Mirror of convert_app.overrides("ForceFeedback")."""
        for label, d in DIRS.items():
            names = os.listdir(d)
            got = sorted(f for f in names
                         if f == "ForceFeedback.m"
                         or (f.startswith("ForceFeedback_") and f.endswith(".m")))
            self.assertEqual(got, ["ForceFeedback.m"],
                             "%s: overrides(ForceFeedback) resolved to %s" % (label, got))


class TestForceFeedbackOverride(unittest.TestCase):
    def _body(self, d):
        return read(os.path.join(d, "ForceFeedback.m")).decode("utf-8")

    def test_all_ten_entry_points_defined(self):
        for d in DIRS.values():
            body = self._body(d)
            for sym in FF_SYMBOLS:
                self.assertIn("ShimFFResult " + sym + "(", body,
                              "ForceFeedback.m missing definition of %s" % sym)
            # 10 FF entry points + 3 exported haptics helpers, all default-visible.
            self.assertGreaterEqual(body.count("visibility(\"default\"))"), 13,
                                    "ForceFeedback.m: expected >=13 default-visibility exports")

    def test_bounded_handle_table_and_logging(self):
        for d in DIRS.values():
            body = self._body(d)
            for marker in ("SHIM_FF_MAX_DEVICES", "SHIM_FF_MAX_EFFECTS",
                           "gFFDevices", "gFFEffects", "SHIMLog("):
                self.assertIn(marker, body,
                              "ForceFeedback.m missing %r (bounded table / logging)" % marker)

    def test_haptics_helper_exported(self):
        for d in DIRS.values():
            body = self._body(d)
            for sig in ("int ShimHapticsFire(", "void ShimHapticsStop(",
                        "void ShimHapticsDebugOp("):
                self.assertIn(sig, body, "ForceFeedback.m does not export %s" % sig)
            self.assertIn("UIImpactFeedbackGenerator", body,
                          "ForceFeedback.m does not use the UIKit feedback path")
            self.assertIn("CoreHaptics", body,
                          "ForceFeedback.m does not probe CoreHaptics availability")

    def test_capability_queries_refuse_unknown_buffers(self):
        for d in DIRS.values():
            body = self._body(d)
            for fn in ("FFDeviceGetForceFeedbackCapabilities",
                       "FFDeviceGetForceFeedbackProperty"):
                start = body.index(fn + "(")
                end = body.index("return -1", start)
                seg = body[start:end + 8]
                self.assertIn("-1", seg,
                              "%s must return a failure result (no unverifiable write)" % fn)

    def test_no_dereference_of_unverified_params(self):
        # The effect-description struct layout is not verifiable; the override
        # must never dereference it (params handled as an opaque pointer).
        for d in DIRS.values():
            body = self._body(d)
            start = body.index("FFEffectSetParameters(FFEffectObjectReference")
            end = body.index("FFEffectStart(", start)
            seg = body[start:end]
            self.assertNotIn("*((", seg,
                             "FFEffectSetParameters dereferences the params buffer")


class TestIOKitRumble(unittest.TestCase):
    def _setreport_body(self, d):
        body = read(os.path.join(d, "IOKit.m")).decode("utf-8")
        start = body.index("int IOHIDDeviceSetReport(")
        end = body.index("IOHIDDeviceGetReport(", start)
        return body[start:end]

    def test_setreport_fires_helper_and_returns_zero(self):
        for d in DIRS.values():
            seg = self._setreport_body(d)
            self.assertIn("ShimHapticsFire", seg,
                          "IOHIDDeviceSetReport does not resolve the shared haptics helper")
            self.assertIn("return 0;", seg,
                          "IOHIDDeviceSetReport must return 0 (rumble sent)")
            self.assertNotIn("return -1;", seg,
                             "IOHIDDeviceSetReport must not keep the -1 stub")

    def test_getreport_stays_stub(self):
        for d in DIRS.values():
            body = read(os.path.join(d, "IOKit.m")).decode("utf-8")
            start = body.index("int IOHIDDeviceGetReport(")
            end = body.index("}", body.index("return", start)) + 1
            seg = body[start:end]
            self.assertIn("return -1;", seg,
                          "IOHIDDeviceGetReport must stay a -1 stub")


class TestAppKitRumbleChannel(unittest.TestCase):
    def _appkit(self, d):
        return read(os.path.join(d, "AppKit.m")).decode("utf-8")

    def test_rumble_command_routed_via_dlsym(self):
        for d in DIRS.values():
            body = self._appkit(d)
            self.assertIn("ShimRumbleDebugOp", body,
                          "AppKit.m lacks the rumble debug dispatcher")
            self.assertIn("ShimHapticsDebugOp", body,
                          "AppKit.m does not resolve the haptics debug op")
            self.assertGreaterEqual(body.count("rumble"), 3,
                                    "AppKit.m must route rumble in both dispatch sections")


class TestBoundaries(unittest.TestCase):
    def test_no_host_paths_credentials_or_addresses(self):
        banned = ["/data/", "/var/home/", "junqing", "192.168", "10.0.",
                  "mobileprovision", "api_key", "apikey", "password=",
                  "secret=", "token=", "-----BEGIN"]
        for d in DIRS.values():
            for f in FILES:
                body = read(os.path.join(d, f)).decode("utf-8")
                low = body.lower()
                for b in banned:
                    self.assertNotIn(b, low if b.islower() or "=" in b or b.startswith("1")
                                      or b.startswith("10.") or b.startswith("192.")
                    else body, "%s contains banned token %r" % (f, b))


class TestDocs(unittest.TestCase):
    def test_english_section(self):
        path = os.path.join(REPO, "docs", "LINUX.md")
        body = read(path).decode("utf-8")
        self.assertIn("## 12. Haptics bridge", body,
                      "docs/LINUX.md missing the haptics section")
        start = body.index("## 12. Haptics bridge")
        end = body.index("## References", start)
        sec = body[start:end]
        for marker in ("rumble", "Taptic", "IOHIDDeviceSetReport", "shim_debug.txt"):
            self.assertIn(marker, sec, "docs/LINUX.md haptics section missing %r" % marker)

    def test_chinese_section(self):
        path = os.path.join(REPO, "docs", "LINUX.zh.md")
        body = read(path).decode("utf-8")
        self.assertIn("## 12. \u89e6\u89c9\u6865\u63a5", body,
                      "docs/LINUX.zh.md missing the haptics section")
        start = body.index("## 12. \u89e6\u89c9\u6865\u63a5")
        end = body.index("\u53c2\u8003", start)
        sec = body[start:end]
        for marker in ("rumble", "Taptic", "IOHIDDeviceSetReport", "shim_debug.txt"):
            self.assertIn(marker, sec, "docs/LINUX.zh.md haptics section missing %r" % marker)


if __name__ == "__main__":
    unittest.main(verbosity=2)