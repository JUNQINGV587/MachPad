#!/usr/bin/env python3
"""Static acceptance tests for the frame-pacing bridge (card: promotion).

Standalone - no pytest, no build, no device. Verifies:

  * CoreVideo.m exists in BOTH override directories and the two trees stay
    byte-identical;
  * the converter's overrides(name) discovery rule picks the CoreVideo
    override up by library name - mirrored here as pure path logic,
    convert_app.py is not imported;
  * the override implements the CVDisplayLink entry points the app imports
    (Create/GetNominal/Release) plus the full bridge surface (CreateWithActive-
    CGDisplays, CreateWithCGDisplays, SetOutputCallback, Start, Stop, IsRunning,
    GetActualOutputVideoRefreshPeriod, GetCurrentTime) with default visibility;
  * the CADisplayLink path is real: displayLinkWithTarget + addToRunLoop in
    NSRunLoopCommonModes, preferredFrameRateRange 60..screen maximum (ProMotion
    request), invalidate on release, paused for stop/resume;
  * GetNominal answers CVTime{1, screen rate, 0} from maximumFramesPerSecond so
    apps computing timeScale/timeValue get 120 on ProMotion and 60 elsewhere;
  * lifecycle is leak-safe: a bounded handle table (one retained slot per live
    handle, NSLock-guarded), a live-handle counter, idempotent destroy, and
    SHIMLog logging of create/start/stop/invalidate/tick;
  * logging stays CoreFoundation-free so the pre-sign gate dependency check
    keeps matching the known-good package (no CFAbsoluteTimeGetCurrent, no
    shimlog.h import - the file documents why and uses a runtime-resolved NSLog
    gated on the same shim_debug.txt file);
  * the sources carry no absolute host paths, credential-shaped strings,
    private-directory names or local network address literals;
  * docs/LINUX.md and docs/LINUX.zh.md each gained the matching section
    (frame pacing / CADisplayLink bridge) before their references section.

    python3 tools-linux/tests/test_promotion.py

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
FILES = ["CoreVideo.m"]

# The CVDisplayLink surface the override must define. The first three are the
# entry points an importing app binds to (the exact set the generated stub layer
# used to answer 0/NULL for); the rest complete the bridge for apps that also
# set callbacks or drive start/stop themselves.
CV_SYMBOLS = [
    "CVDisplayLinkCreateWithCGDisplay",
    "CVDisplayLinkCreateWithActiveCGDisplays",
    "CVDisplayLinkCreateWithCGDisplays",
    "CVDisplayLinkSetOutputCallback",
    "CVDisplayLinkStart",
    "CVDisplayLinkStop",
    "CVDisplayLinkIsRunning",
    "CVDisplayLinkGetNominalOutputVideoRefreshPeriod",
    "CVDisplayLinkGetActualOutputVideoRefreshPeriod",
    "CVDisplayLinkGetCurrentTime",
    "CVDisplayLinkRelease",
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
        """Mirror of convert_app.overrides("CoreVideo")."""
        for label, d in DIRS.items():
            names = os.listdir(d)
            got = sorted(f for f in names
                         if f == "CoreVideo.m"
                         or (f.startswith("CoreVideo_") and f.endswith(".m")))
            self.assertEqual(got, ["CoreVideo.m"],
                             "%s: overrides(CoreVideo) resolved to %s" % (label, got))


class TestCoreVideoOverride(unittest.TestCase):
    def _body(self, d):
        return read(os.path.join(d, "CoreVideo.m")).decode("utf-8")

    def test_all_entry_points_defined(self):
        for d in DIRS.values():
            body = self._body(d)
            for sym in CV_SYMBOLS:
                self.assertIn(sym + "(", body,
                              "CoreVideo.m missing definition of %s" % sym)
            # every entry point carries the default-visibility export macro
            self.assertGreaterEqual(body.count("SHIM_CV_EXPORT "), len(CV_SYMBOLS),
                                    "CoreVideo.m: expected >=%d default-visibility exports"
                                    % len(CV_SYMBOLS))

    def test_cadisplaylink_path_is_real(self):
        for d in DIRS.values():
            body = self._body(d)
            for marker in ("displayLinkWithTarget", "addToRunLoop", "NSRunLoopCommonModes",
                           "preferredFrameRateRange", "CAFrameRateRangeMake",
                           "maximumFramesPerSecond", "invalidate", "paused"):
                self.assertIn(marker, body,
                              "CoreVideo.m missing CADisplayLink path marker %r" % marker)

    def test_nominal_period_matches_screen_rate(self):
        for d in DIRS.values():
            body = self._body(d)
            start = body.index("CVTime CVDisplayLinkGetNominalOutputVideoRefreshPeriod")
            seg = body[start:start + 450]
            # CVTime{timeValue=1, timeScale=rate, flags=0}: apps dividing
            # timeScale by timeValue get the screen rate (120 / 60).
            self.assertIn("{ 1,", seg,
                          "GetNominal must return CVTime{1, rate, 0}")
            self.assertIn("ShimCVScreenRate", seg,
                          "GetNominal must answer from the screen-rate helper")
            helper = body.index("static int ShimCVScreenRate")
            hseg = body[helper:helper + 300]
            self.assertIn("maximumFramesPerSecond", hseg,
                          "the screen-rate helper must query maximumFramesPerSecond")

    def test_lifecycle_is_leak_safe(self):
        for d in DIRS.values():
            body = self._body(d)
            for marker in ("ShimCVTableAdd", "ShimCVTableRemove", "shimDestroy",
                           "gShimCVSlots", "gShimCVLive", "SHIMCVLog("):
                self.assertIn(marker, body,
                              "CoreVideo.m missing lifecycle marker %r" % marker)
            # Run-loop operations must be marshalled to the main thread.
            self.assertIn("dispatch_get_main_queue", body,
                          "CoreVideo.m must marshal run-loop work to the main thread")
            self.assertIn("pthread_main_np", body,
                          "CoreVideo.m must run inline when already on the main thread")


class TestGateCompatibility(unittest.TestCase):
    def test_no_corefoundation_link_symbols(self):
        # The known-good CoreVideo dylib has no CoreFoundation load command and the
        # gate rejects dependency diffs; these two source-level markers are what would
        # pull CoreFoundation in (shimlog.h uses both). Keep them out.
        for d in DIRS.values():
            body = read(os.path.join(d, "CoreVideo.m")).decode("utf-8")
            code = "\n".join(ln for ln in body.splitlines()
                             if not ln.lstrip().startswith("//"))  # comments may mention them
            self.assertNotIn("CFAbsoluteTimeGetCurrent", code,
                             "CoreVideo.m code must not reference CFAbsoluteTimeGetCurrent (gate deps)")
            self.assertNotIn('#import "shimlog.h"', code,
                             "CoreVideo.m must not import shimlog.h (gate deps: CoreFoundation)")
            # Verified CF pullers in this SDK: the NSRunLoop* mode constants and
            # Foundation containers like NSMutableArray. The run-loop mode is
            # dlsym-resolved instead; the handle table is a plain C array.
            # every NSRunLoopCommonModes occurrence must be the dlsym string argument
            # (the CF-free resolution path), never a linked symbol reference
            n_mode = code.count("NSRunLoopCommonModes")
            n_dlsym = code.count('dlsym(RTLD_DEFAULT, "NSRunLoopCommonModes")')
            self.assertLessEqual(n_mode, n_dlsym,
                                 "CoreVideo.m must only reference NSRunLoopCommonModes via dlsym")
            # the NSRunLoop classref pulls CoreFoundation into the link (unresolvable
            # class symbol in every SDK stub); the class must be looked up by name
            self.assertNotIn("NSRunLoop.mainRunLoop", code,
                             "CoreVideo.m must not reference the NSRunLoop classref (CF puller)")
            self.assertNotIn("NSMutableArray", code,
                             "CoreVideo.m code must not link NSMutableArray (CF puller)")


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
        self.assertIn("## 13. Frame pacing", body,
                      "docs/LINUX.md missing the frame-pacing section")
        start = body.index("## 13. Frame pacing")
        end = body.index("## References", start)
        sec = body[start:end]
        for marker in ("CVDisplayLink", "CADisplayLink", "ProMotion", "shim_debug.txt",
                       "invalidate"):
            self.assertIn(marker, sec, "docs/LINUX.md frame-pacing section missing %r" % marker)

    def test_chinese_section(self):
        path = os.path.join(REPO, "docs", "LINUX.zh.md")
        body = read(path).decode("utf-8")
        self.assertIn("## 13. \u5e27\u8282\u594f", body,
                      "docs/LINUX.zh.md missing the frame-pacing section")
        start = body.index("## 13. \u5e27\u8282\u594f")
        end = body.index("\u53c2\u8003", start)
        sec = body[start:end]
        for marker in ("CVDisplayLink", "CADisplayLink", "ProMotion", "shim_debug.txt",
                       "invalidate"):
            self.assertIn(marker, sec,
                          "docs/LINUX.zh.md frame-pacing section missing %r" % marker)


if __name__ == "__main__":
    unittest.main(verbosity=2)
