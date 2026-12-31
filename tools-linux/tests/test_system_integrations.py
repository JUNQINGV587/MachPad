#!/usr/bin/env python3
"""Static acceptance tests for the system-integration bridges (card 10a).

Standalone — no pytest, no build, no device. Verifies:

  * AppKit.m exists in BOTH override directories and the two trees stay
    byte-identical (the two shim trees must stay in sync);
  * the converter's overrides(name) discovery rule picks the AppKit override
    files up by library name — mirrored here as pure path logic, convert_app.py
    is not imported;
  * the NSPasteboard / NSAlert / NSOpenPanel / NSSavePanel bridges exist and
    are backed by UIPasteboard / UIAlertController /
    UIDocumentPickerViewController, with the API surface the macOS contracts
    need (changeCount, declareTypes/addTypes, setString:/stringForType:,
    writeObjects:/readObjectsForClasses:, addButtonWithTitle:, runModal,
    beginSheetModalForWindow:, URLs/URL, allowsMultipleSelection,
    allowedFileTypes/allowedContentTypes, nameFieldStringValue);
  * the shim_input debug channel carries the deterministic-verification
    commands pbwrite/pbread/alert/alertok/pbdismiss/pick/pickok/pickcancel;
  * the logged-only NSAlert stub ("no UI yet") is gone;
  * the bridge section adds no hardcoded image offsets, no absolute host
    paths and no app-specific class names;
  * docs/LINUX.md and docs/LINUX.zh.md each gained the matching section
    (system integration bridges) before their references section.

    python3 tools-linux/tests/test_system_integrations.py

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
APPKIT = "AppKit.m"
APPKIT_FILES = ["AppKit.m", "AppKit_Flat.m", "AppKit_GameServices.m", "AppKit_RuntimeHooks.m", "AppKit_Stats.m"]

# Generic behaviour markers the bridges must carry (app-agnostic API names).
MARKERS = [
    # NSPasteboard -> UIPasteboard
    "UIPasteboard",
    "generalPasteboard",
    "pasteboardWithName:",
    "changeCount",
    "clearContents",
    "declareTypes:",
    "addTypes:",
    "setString:",
    "stringForType:",
    "writeObjects:",
    "readObjectsForClasses:",
    # NSAlert -> UIAlertController
    "UIAlertController",
    "addButtonWithTitle:",
    "beginSheetModalForWindow:",
    "NSAlertFirstButtonReturn",
    # NSOpenPanel / NSSavePanel -> UIDocumentPickerViewController
    "UIDocumentPickerViewController",
    "didPickDocumentsAtURLs:",
    "documentPickerWasCancelled:",
    "NSModalResponseOK",
    "allowsMultipleSelection",
    "allowedFileTypes",
    "allowedContentTypes",
    "nameFieldStringValue",
    # shim_input debug channel (deterministic on-device verification)
    'isEqualToString:@"pbwrite"',
    'isEqualToString:@"pbread"',
    'isEqualToString:@"alert"',
    'isEqualToString:@"alertok"',
    'isEqualToString:@"pbdismiss"',
    'isEqualToString:@"pick"',
    'isEqualToString:@"pickok"',
    'isEqualToString:@"pickcancel"',
]

CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")
# Hardened image offsets (0x....UL) must not appear in the bridge section: the
# bridges are contract-based, address-free.
OFFSET = re.compile(r"0x[0-9a-fA-F]{4,}UL")
# Engine-prefixed class names (ALLCAPS/Prefix_Something) would mean the bridges
# name a particular app's classes; they must stay generic.
APP_CLASS = re.compile(r"\b[A-Z]{2,}_[A-Za-z][a-z][A-Za-z0-9_]*\b")
BRIDGE_BEGIN = "// MARK: System integration bridges"
BRIDGE_END = "// MARK: NSBitmapImageRep"
PRIVATE_PATH = re.compile(r"/(data|var/home|home|root|Users)/")


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


class TestAppKitSync(unittest.TestCase):
    def test_file_exists_in_both_dirs(self):
        for label, d in DIRS.items():
            self.assertTrue(os.path.isfile(os.path.join(d, APPKIT)),
                            "%s/shim/overrides missing %s" % (label, APPKIT))

    def test_dirs_byte_identical(self):
        a = read(os.path.join(DIRS["shim"], APPKIT))
        b = read(os.path.join(DIRS["tools-linux"], APPKIT))
        self.assertEqual(a, b, "%s differs between shim/overrides and "
                               "tools-linux/shim/overrides" % APPKIT)

    def test_discovery_by_library_name(self):
        """Mirror of convert_app.overrides("AppKit")."""
        for label, d in DIRS.items():
            names = os.listdir(d)
            got = sorted(f for f in names
                         if f == "AppKit.m"
                         or (f.startswith("AppKit_") and f.endswith(".m")))
            self.assertEqual(got, APPKIT_FILES,
                             "%s: overrides(AppKit) resolved to %s" % (label, got))


class TestBridgeContent(unittest.TestCase):
    def body(self):
        return read(os.path.join(DIRS["shim"], APPKIT)).decode("utf-8")

    def test_generic_markers_present(self):
        body = self.body()
        for m in MARKERS:
            self.assertIn(m, body, "missing marker %r" % m)

    def test_old_logged_stub_removed(self):
        body = self.body()
        self.assertNotIn("NSAlert (logged; no UI yet)", body,
                         "the logged-only NSAlert stub must be replaced by the bridge")

    def test_bridge_section_present_and_ordered(self):
        body = self.body()
        self.assertIn(BRIDGE_BEGIN, body)
        self.assertIn(BRIDGE_END, body)
        self.assertLess(body.index(BRIDGE_BEGIN), body.index(BRIDGE_END))

    def test_bridge_is_address_free(self):
        body = self.body()
        section = body[body.index(BRIDGE_BEGIN):body.index(BRIDGE_END)]
        self.assertIsNone(OFFSET.search(section),
                          "bridge section contains a hardcoded image offset")

    def test_bridge_has_no_private_paths_or_credentials(self):
        body = self.body()
        section = body[body.index(BRIDGE_BEGIN):body.index(BRIDGE_END)]
        self.assertIsNone(PRIVATE_PATH.search(section),
                          "bridge section contains an absolute host path")
        self.assertIsNone(CRED.search(section),
                          "bridge section contains a credential-shaped string")

    def test_bridge_names_no_app_classes(self):
        body = self.body()
        section = body[body.index(BRIDGE_BEGIN):body.index(BRIDGE_END)]
        m = APP_CLASS.search(section)
        self.assertIsNone(m, "bridge section names an app-specific class: %r" % (m.group(0) if m else None))

    def test_bridges_backed_by_uikit(self):
        body = self.body()
        for pair in [("NSPasteboard", "UIPasteboard"),
                     ("NSAlert", "UIAlertController"),
                     ("NSOpenPanel", "UIDocumentPickerViewController"),
                     ("NSSavePanel", "UIDocumentPickerViewController")]:
            cls, backing = pair
            self.assertIn("@interface %s : " % cls, body, "%s class missing" % cls)
            self.assertIn(backing, body, "%s not backed by %s" % (cls, backing))

    def test_debug_commands_routed_from_input_poll(self):
        """The debug channel must route the commands from ShimPollInputFile."""
        body = self.body()
        poll_start = body.index("static void ShimPollInputFile(void)")
        poll_end = body.index("// MARK: Generic gamepad", poll_start)
        poll = body[poll_start:poll_end]
        self.assertIn("ShimSystemIntegrationOp", poll,
                      "ShimPollInputFile does not route to the system-integration entry point")


class TestDocs(unittest.TestCase):
    def test_english_section(self):
        path = os.path.join(REPO, "docs", "LINUX.md")
        text = open(path, encoding="utf-8").read()
        self.assertIn("## 11.", text, "LINUX.md missing section 11")
        start = text.index("## 11.")
        self.assertIn("System integration bridges", text[start:start + 200])
        ref = text.index("## References")
        self.assertLess(start, ref, "section 11 must come before References")
        for term in ["UIPasteboard", "UIAlertController", "UIDocumentPickerViewController",
                     "shim_input", "pbwrite", "pickcancel"]:
            self.assertIn(term, text[start:ref], "LINUX.md section 11 missing %r" % term)

    def test_chinese_section(self):
        path = os.path.join(REPO, "docs", "LINUX.zh.md")
        text = open(path, encoding="utf-8").read()
        self.assertIn("## 11.", text, "LINUX.zh.md missing section 11")
        start = text.index("## 11.")
        ref = text.index("## 参考")
        self.assertLess(start, ref, "section 11 must come before 参考")
        for term in ["UIPasteboard", "UIAlertController", "UIDocumentPickerViewController",
                     "shim_input", "pbwrite", "pickcancel"]:
            self.assertIn(term, text[start:ref], "LINUX.zh.md section 11 missing %r" % term)



class TestDlopenRedirect(unittest.TestCase):
    LIBSYS = "libSystem.m"

    def test_interpose_table_present_both_dirs(self):
        for label, d in DIRS.items():
            p = os.path.join(d, self.LIBSYS)
            self.assertTrue(os.path.isfile(p), "%s missing %s" % (label, self.LIBSYS))
            text = open(p, encoding="utf-8").read()
            self.assertIn("__DATA,__interpose", text,
                          "%s: no interpose table" % label)
            self.assertIn("ShimDlopen", text, "%s: no ShimDlopen" % label)
            self.assertIn("ShimDlopenPreflight", text, "%s: no ShimDlopenPreflight" % label)

    def test_dirs_byte_identical(self):
        a = read(os.path.join(DIRS["shim"], self.LIBSYS))
        b = read(os.path.join(DIRS["tools-linux"], self.LIBSYS))
        self.assertEqual(a, b, "%s differs between shim/overrides and "
                         "tools-linux/shim/overrides" % self.LIBSYS)

    def test_real_loader_not_shim_entry(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        # the real loader must be resolved through the real libc, never through
        # the shim's own interposed symbol
        # the real loader is called directly: dyld interpose does not apply to bindings inside
        # the interposing image itself, so a direct dlopen() call binds to real libSystem
        self.assertIn("return dlopen(path, flags);", text,
                      "real dlopen not called directly")
        self.assertIn("return dlopen_preflight(path);", text,
                      "real dlopen_preflight not called directly")
        self.assertIn("tInLoader", text,
                      "re-entrancy guard missing")
        self.assertNotIn("dlsym(RTLD_NEXT", text,
                         "RTLD_NEXT resolution can re-enter the interposed entry")
        # whitelist gate: only redirectable paths enter Redirect(); others pass through
        self.assertIn("ShimDlShouldRedirect", text,
                      "whitelist gate missing")
        self.assertIn("if (!ShimDlShouldRedirect(path)) return ShimRealDlopen(path, flags);", text,
                      "dlopen whitelist bypass missing")
        self.assertIn("if (!ShimDlShouldRedirect(path)) return ShimRealDlopenPreflight(path);", text,
                      "dlopen_preflight whitelist bypass missing")

    def test_thread_local_buffer(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        self.assertIn("_Thread_local", text, "redirected path buffer must be thread-local")

    def test_no_app_specific_content(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        block = text[text.index("MARK: Dynamic-library loading"):]
        block = block[:block.index("MARK: Path redirects") + 100] if "MARK: Path redirects" in block else block
        self.assertNotRegex(block, PRIVATE_PATH, "dlopen section carries a private path")
        self.assertNotRegex(block, CRED, "dlopen section carries a credential")


if __name__ == "__main__":
    unittest.main(verbosity=2)
