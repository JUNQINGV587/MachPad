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
        # the loader path must never resolve dlsym through RTLD_NEXT (it would
        # re-enter the shim's own entry); RealLibc's dlopen+dlsym handle is used
        # for the real loader instead (see the shim_dlsym section below).
        self.assertNotIn("RealLibc(\"dlsym\")(RTLD_NEXT", text,
                         "RTLD_NEXT resolution can re-enter the interposed entry")
        # whitelist gate: only redirectable paths enter Redirect(); others pass through
        self.assertIn("ShimDlShouldRedirect", text,
                      "whitelist gate missing")
        self.assertIn("int redirected = ShimDlShouldRedirect(path);", text,
                      "dlopen whitelist gate missing")
        self.assertIn("redirected = ShimDlShouldRedirect(path);", text,
                      "dlopen_preflight whitelist gate missing")

    def test_thread_local_buffer(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        self.assertIn("_Thread_local", text, "redirected path buffer must be thread-local")

    def test_bundle_fallback_present_both_dirs(self):
        for label, d in DIRS.items():
            text = open(os.path.join(d, self.LIBSYS), encoding="utf-8").read()
            self.assertIn("ShimDlopenFallback", text,
                          "%s: no dlopen bundle fallback" % label)
            self.assertIn("ShimDlopenPreflightFallback", text,
                          "%s: no dlopen_preflight bundle fallback" % label)

    def test_fallback_calls_redirect_then_bundle(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        # dlopen: redirected load first, fallback only when it failed
        self.assertIn("r = ShimRealDlopen(p, flags);\n        if (!r) r = ShimDlopenFallback(p, flags);",
                      text, "dlopen must try the redirect first, then the fallback")
        # dlopen_preflight: same order
        self.assertIn("r = ShimRealDlopenPreflight(p);\n        if (!r) r = ShimDlopenPreflightFallback(p);",
                      text, "dlopen_preflight must try the redirect first, then the fallback")

    def test_fallback_applies_to_all_failure_paths(self):
        # The bundle fallback must cover EVERY failed dlopen/dlopen_preflight,
        # including paths the redirect whitelist does not know: a bare failure
        # there used to leave a silently missing module. The dyld-init and
        # re-entrancy windows stay pure pass-through (no config/file access).
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        self.assertIn("r = ShimRealDlopen(path, flags);\n        if (!r) r = ShimDlopenFallback(path, flags);",
                      text, "dlopen: non-redirectable failure must also fall back")
        self.assertIn("r = ShimRealDlopenPreflight(path);\n        if (!r) r = ShimDlopenPreflightFallback(path);",
                      text, "dlopen_preflight: non-redirectable failure must also fall back")
        self.assertIn("ShimDlTraceDlopen(path, redirected ? \"redirected\" : \"direct\", r ? \"ok\" : \"fail\");",
                      text, "entry/exit trace missing")
        self.assertIn("ShimDlTraceDlopen(path, \"pass\", r ? \"ok\" : \"fail\");",
                      text, "pass-through window trace missing")

    def test_fallback_uses_basename_and_bundle_dirs(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        block = text[text.index("static void *ShimDlopenFallback"):]
        block = block[:block.index("static void *ShimDlopen(const char *path")]
        self.assertIn("strrchr(p, '/')", block, "fallback must take the basename")
        self.assertIn("ShimBundleDir()", block, "fallback must resolve the bundle directory")
        self.assertIn("Frameworks", block, "fallback must try Frameworks/ before the bundle root")
        # the bundle root candidate comes after the Frameworks loop
        self.assertLess(block.index("Frameworks"), block.rindex('"%s/%s"'),
                        "bundle-root candidate must come after Frameworks/")

    def test_fallback_does_not_reenter_redirect_chain(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        block = text[text.index("static void *ShimDlopenFallback"):]
        block = block[:block.index("static void *ShimDlopen(const char *path")]
        # the fallback hands absolute bundle paths straight to the real loader;
        # it must never call Redirect() (that would re-enter the chain and recurse)
        self.assertNotIn("Redirect(", block, "fallback must not re-enter the redirect chain")
        self.assertIn("ShimRealDlopen(", block, "fallback must load through the real loader")
        # both fallbacks sit inside the re-entrancy guard window (guard set before,
        # cleared after the fallback call in each interposed entry)
        self.assertIn("if (!r) r = ShimDlopenFallback(p, flags);   // redirected load failed: bundle copy\n        tInLoader = 0;", text,
                      "dlopen fallback must run under the re-entrancy guard")
        self.assertIn("if (!r) r = ShimDlopenPreflightFallback(p); // preflight failed: bundle copy\n        tInLoader = 0;", text,
                      "dlopen_preflight fallback must run under the re-entrancy guard")

    def test_fallback_logs_are_debug_gated(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        self.assertIn('ShimUELog("SHIM dlopen %s: in=%s %s', text,
                      "dlopen trace must be logged (gated on shim_debug.txt)")
        self.assertIn('ShimDlTraceDlopen(p, "fallback-hit", buf)', text,
                      "fallback success must be traced")
        self.assertIn('ShimDlTraceDlopen(p, "preflight-fallback-hit", buf)', text,
                      "preflight fallback success must be traced")
        self.assertIn('ShimDlTraceDlopen(p, "fallback-miss", "")', text,
                      "fallback miss must be traced (silent failures need a trace)")

    def test_no_app_specific_content(self):
        text = open(os.path.join(DIRS["shim"], self.LIBSYS), encoding="utf-8").read()
        block = text[text.index("MARK: Dynamic-library loading"):]
        block = block[:block.index("MARK: Path redirects") + 100] if "MARK: Path redirects" in block else block
        self.assertNotRegex(block, PRIVATE_PATH, "dlopen section carries a private path")
        self.assertNotRegex(block, CRED, "dlopen section carries a credential")


class TestDlsymIntercept(unittest.TestCase):
    LIBSYS = "libSystem.m"

    def _text(self, label="shim"):
        p = os.path.join(DIRS[label], self.LIBSYS)
        self.assertTrue(os.path.isfile(p), "%s missing %s" % (label, self.LIBSYS))
        with open(p, encoding="utf-8") as fh:
            return fh.read()

    def test_slot_config_parsed_both_dirs(self):
        for label, d in DIRS.items():
            p = os.path.join(d, self.LIBSYS)
            self.assertTrue(os.path.isfile(p), "%s missing %s" % (label, self.LIBSYS))
            text = open(p, encoding="utf-8").read()
            self.assertIn("dlsymSlot", text,
                          "%s: config struct missing dlsymSlot field" % label)
            self.assertIn('PlistString(dict, "SHIMDlsymSlot")', text,
                          "%s: ParseShimConfig does not read SHIMDlsymSlot" % label)

    def test_shim_dlsym_answers_file_functions(self):
        text = self._text()
        self.assertIn("void *shim_dlsym(void *handle, const char *name)", text,
                      "shim_dlsym definition missing")
        self.assertIn("handle == RTLD_NEXT", text,
                      "shim_dlsym must only answer RTLD_NEXT lookups")
        # the file functions the redirected libc entries cover must be answered here
        for fn in ["open", "fopen", "stat", "lstat", "access", "chdir", "mkdir",
                   "rmdir", "unlink", "remove", "rename", "readlink", "realpath",
                   "statfs", "opendir", "freopen", "utimes"]:
            self.assertIn('"%s"' % fn, text,
                          "shim_dlsym table missing %r" % fn)
        # everything else must be forwarded to the real dlsym, resolved via real libc
        self.assertIn('RealLibc("dlsym")', text,
                      "shim_dlsym must forward to the real dlsym via RealLibc")

    def test_constructor_patches_slot(self):
        text = self._text()
        self.assertIn("ShimPatchGameDlsym", text,
                      "ShimPatchGameDlsym constructor missing")
        self.assertIn("_dyld_get_image_header(0)", text,
                      "constructor must locate the main executable header")
        self.assertIn("strtoull(gShimCfg.dlsymSlot, NULL, 0)", text,
                      "constructor must parse the slot offset")
        self.assertIn("*slot = (void *)&shim_dlsym;", text,
                      "constructor must rewrite the lazy-pointer slot")
        self.assertIn("SHIM dlsym slot patched", text,
                      "constructor must log the patched slot")
        # the patch must be a no-op when SHIMDlsymSlot is absent (apps without it)
        self.assertIn("if (!gShimCfg.dlsymSlot || !*gShimCfg.dlsymSlot) return;", text,
                      "constructor must no-op when SHIMDlsymSlot is absent")

    def test_no_app_specific_content(self):
        text = self._text()
        start = text.index("MARK: dlsym interception")
        block = text[start:start + 4000]
        self.assertNotRegex(block, PRIVATE_PATH, "dlsym section carries a private path")
        self.assertNotRegex(block, CRED, "dlsym section carries a credential")
        self.assertNotRegex(block, OFFSET, "dlsym section hardcodes an image offset")


class TestVirtualRootMap(unittest.TestCase):
    LIBSYS = "libSystem.m"

    def _text(self, label="shim"):
        p = os.path.join(DIRS[label], self.LIBSYS)
        self.assertTrue(os.path.isfile(p), "%s missing %s" % (label, self.LIBSYS))
        with open(p, encoding="utf-8") as fh:
            return fh.read()

    def test_virtual_root_map_present_both_dirs(self):
        for label, d in DIRS.items():
            p = os.path.join(d, self.LIBSYS)
            self.assertTrue(os.path.isfile(p), "%s missing %s" % (label, self.LIBSYS))
            text = open(p, encoding="utf-8").read()
            self.assertIn("VirtualRootMap", text,
                          "%s: VirtualRootMap missing" % label)
            self.assertIn("ShimBundleDir", text,
                          "%s: ShimBundleDir missing" % label)

    def test_redirect_only_chains_virtual_root_map(self):
        text = self._text()
        # the last link of RedirectOnly must be the virtual-root mapping
        self.assertIn("return VirtualRootMap(path, buf, size);", text,
                      "RedirectOnly must end with VirtualRootMap")

    def test_real_roots_pass_through(self):
        text = self._text()
        for root in ["/var/", "/private/", "/usr/", "/System/", "/Library/",
                     "/Applications/", "/dev/", "/etc/", "/bin/", "/sbin/",
                     "/opt/", "/cores/", "/tmp/"]:
            self.assertIn('"%s"' % root, text,
                          "VirtualRootMap must pass through %s" % root)

    def test_existing_paths_pass_through(self):
        text = self._text()
        self.assertIn("if (realAccess(path, F_OK) == 0) return path;", text,
                      "VirtualRootMap must not rewrite paths that exist")

    def test_probes_container_and_bundle_roots(self):
        text = self._text()
        # container roots are probed as full format strings
        for probe in ["%s/Documents", "%s/Documents/Assets"]:
            self.assertIn('"%s"' % probe, text,
                          "VirtualRootMap must probe %s" % probe)
        # bundle platform-root subdirectories are probed through a candidate table
        self.assertIn('"Contents/Resources"', text,
                      "VirtualRootMap must probe Contents/Resources")
        self.assertIn('"Contents/Assets"', text,
                      "VirtualRootMap must probe Contents/Assets")
        self.assertIn('"Contents"', text,
                      "VirtualRootMap must probe Contents")
        self.assertIn("%s/%s/%s", text,
                      "VirtualRootMap must build bundle probes from the table")
        self.assertIn("%s/Documents%s", text,
                      "VirtualRootMap fallback must live in the data container")

    def test_no_app_specific_content(self):
        text = self._text()
        start = text.index("// Virtual-root mapping")
        block = text[start:start + 4000]
        self.assertNotRegex(block, PRIVATE_PATH, "VirtualRootMap section carries a private path")
        self.assertNotRegex(block, CRED, "VirtualRootMap section carries a credential")
        self.assertNotRegex(block, OFFSET, "VirtualRootMap section hardcodes an image offset")


if __name__ == "__main__":
    unittest.main(verbosity=2)
