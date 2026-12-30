#!/usr/bin/env python3
"""Static acceptance tests for the audio override layers (card: audio-shim, phase A).

Standalone — no pytest, no build, no device. Verifies:

  * the three audio overrides (AudioToolbox.m, AudioUnit.m, CoreAudio.m) exist
    in BOTH override directories and are byte-identical between them (the two
    shim trees must stay in sync);
  * the converter's overrides(name) discovery rule (a library's shim compiles
    every shim/overrides/<Name>.m and <Name>_*.m) picks each file up by library
    name — mirrored here as pure path logic, convert_app.py is not imported;
  * the sources carry the generic audio-bridge markers and contain no absolute
    host paths (/data/...) or credential-shaped strings;
  * docs/LINUX.md and docs/LINUX.zh.md each gained the matching section 9
    (audio bridge) before their references section.

    python3 -m unittest discover -s tools-linux/tests -p 'test_audio_overrides.py'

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
AUDIO = ["AudioToolbox.m", "AudioUnit.m", "CoreAudio.m"]

# Generic behaviour markers each source must carry (app-agnostic API names).
MARKERS = {
    "AudioToolbox.m": ["SHIM Audio", "kAudioUnitSubType_RemoteIO", "AVAudioSession",
                       "AUGraphAddNode", "AudioUnitSetProperty"],
    "AudioUnit.m": ["SHIM Audio", "kAudioUnitSubType_RemoteIO", "AVAudioSession",
                    "AudioObjectGetPropertyData", "AUGraphAddNode"],
    "CoreAudio.m": ["SHIM Audio", "AudioObjectGetPropertyData",
                    "AudioObjectSetPropertyData", "AudioObjectAddPropertyListener"],
}
CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


class TestAudioOverridesSync(unittest.TestCase):
    def test_files_exist_in_both_dirs(self):
        for label, d in DIRS.items():
            for name in AUDIO:
                self.assertTrue(os.path.isfile(os.path.join(d, name)),
                                "%s/shim/overrides missing %s" % (label, name))

    def test_dirs_byte_identical(self):
        for name in AUDIO:
            a = read(os.path.join(DIRS["shim"], name))
            b = read(os.path.join(DIRS["tools-linux"], name))
            self.assertEqual(a, b, "%s differs between shim/overrides and "
                                   "tools-linux/shim/overrides" % name)


class TestAudioOverridesDiscovery(unittest.TestCase):
    """Mirror of convert_app.overrides(name): a library's shim compiles every
    <Name>.m / <Name>_*.m in the overrides dir. Each audio library must resolve
    to exactly its own file, so no audio override leaks into another library."""

    def test_discovery_by_library_name(self):
        expected = {"AudioToolbox": ["AudioToolbox.m"],
                    "AudioUnit": ["AudioUnit.m"],
                    "CoreAudio": ["CoreAudio.m"]}
        for label, d in DIRS.items():
            names = os.listdir(d)
            for lib, want in expected.items():
                got = sorted(f for f in names
                             if f == "%s.m" % lib
                             or (f.startswith("%s_" % lib) and f.endswith(".m")))
                self.assertEqual(got, want,
                                 "%s: overrides(%s) resolved to %s" % (label, lib, got))


class TestAudioOverridesContent(unittest.TestCase):
    def test_generic_markers_present(self):
        for name, marks in MARKERS.items():
            body = read(os.path.join(DIRS["shim"], name)).decode("utf-8")
            for m in marks:
                self.assertIn(m, body, "%s missing marker %r" % (name, m))

    def test_no_host_paths_or_credentials(self):
        for d in DIRS.values():
            for name in AUDIO:
                body = read(os.path.join(d, name)).decode("utf-8")
                self.assertNotIn("/data/", body,
                                 "%s contains an absolute host path" % name)
                self.assertIsNone(CRED.search(body),
                                  "%s contains a credential-shaped string" % name)


class TestDocsSection9(unittest.TestCase):
    def test_section9_present_before_references(self):
        specs = [
            (os.path.join(REPO, "docs", "LINUX.md"),
             "## 9. Audio bridge for macOS apps", "## References"),
            (os.path.join(REPO, "docs", "LINUX.zh.md"),
             "## 9. 音频桥接（macOS 应用）", "## 参考"),
        ]
        for path, heading, refs in specs:
            body = read(path).decode("utf-8")
            self.assertIn(heading, body, "%s missing section 9 heading" % path)
            self.assertLess(body.index(heading), body.index(refs),
                            "%s: section 9 must precede %s" % (path, refs))

    def test_section9_covers_boundaries(self):
        for path in (os.path.join(REPO, "docs", "LINUX.md"),
                     os.path.join(REPO, "docs", "LINUX.zh.md")):
            body = read(path).decode("utf-8")
            for token in ("RemoteIO", "AVAudioSession", "CoreAudio", "AudioQueue",
                          "AudioFile", "libShim_"):
                self.assertIn(token, body,
                              "%s section coverage missing %r" % (path, token))
            self.assertNotIn("/data/", body,
                             "%s contains an absolute host path" % path)


if __name__ == "__main__":
    unittest.main()