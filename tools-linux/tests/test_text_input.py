#!/usr/bin/env python3
"""Static acceptance tests for the native text input bridge (card: native-text-input).

Standalone — no pytest, no build, no device. Verifies:

  * AppKit.m exists in BOTH override directories and the two trees stay
    byte-identical (the two shim trees must stay in sync);
  * the converter's overrides(name) discovery rule picks the AppKit override
    files up by library name — mirrored here as pure path logic, convert_app.py
    is not imported;
  * AppKit.m carries the generic text-bridge markers: a UIKit text input view
    conforming to UITextInput, the engine text-client contract
    (insertText:replacementRange:), IME composition handling (setMarkedText:/
    unmarkText), delete injection, and the -[NSView interpretKeyEvents:]
    forwarder that lets hardware keyboards produce text;
  * the bridge adds no hardcoded executable offsets of its own (the touch
    path's offsets predate it and are out of scope);
  * the sources carry no absolute host paths (/data/...) or credential-shaped
    strings;
  * card 09d R2 fix markers: the bridge polls for keyboard presentation
    instead of registering NSNotificationCenter observers (cold-start
    registration race), and the addObserver hook serializes forwarded
    registrations and drops malformed input;
  * docs/LINUX.md and docs/LINUX.zh.md each gained the matching section
    (native text input bridge) before their references section.

    python3 tools-linux/tests/test_text_input.py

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
APPKIT_FILES = ["AppKit.m", "AppKit_Flat.m", "AppKit_RuntimeHooks.m", "AppKit_Stats.m"]

# Generic behaviour markers the bridge must carry (app-agnostic API names).
MARKERS = [
    "ShimTextInputView",                      # the UIKit text input view
    "UITextInput",                            # conforms to the UIKit protocol
    "insertText:replacementRange:",           # engine text-client contract
    "setMarkedText:",                         # IME composition entry
    "unmarkText",                             # composition cancel/commit
    "deleteBackward",                         # UIKeyInput delete
    "interpretKeyEvents:",                    # hardware keyboard text forwarder
    "ShimTextBridgeAttach",                   # first-responder / client hook
    "ShimTextBridgeDetach",
    "SHIM text bridge",                       # log prefix
    # Card 09c: keyboard re-raise + injection-target discrimination +
    # debug text injection.
    "imp == (IMP)ShimMissing",                # stub-IMP guard: stubs never clients
    "ShimTextBridgeKeyboardRetry",            # keyboard retry path
    "via=%@",                                 # attach source is logged
    # Card 09d: R2 fix - the bridge polls for keyboard presentation instead
    # of registering NSNotificationCenter observers (cold-start registration
    # race), and the addObserver hook serializes forwarded registrations.
    "ShimTextBridgeKeyboardPollTick",         # polled keyboard trigger
    "ShimTextBridgeRegisterKeyboardRetry",    # polling timer lifecycle
    "@synchronized (gAddObserverLock)",       # serialized registration hook
    "if (!observer || !sel) return",          # malformed-input guard
    "ShimTextInputViewEnsure",                # lazy input-view creation
    'isEqualToString:@"text"',                # debug: text <utf8>
    'isEqualToString:@"mark"',                # debug: mark <text>
    'isEqualToString:@"unmark"',              # debug: unmark (commit)
    'isEqualToString:@"del"',                 # debug: del (deleteBackward)
    'isEqualToString:@"kb"',                  # debug: kb (focus retrigger)
]

CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")
# Hardened image offsets (0x....UL) must not appear in the bridge section: the
# bridge is contract-based, address-free. (The pre-existing touch-path offsets
# live outside the bridge section and are not this test's concern.)
OFFSET = re.compile(r"0x[0-9a-fA-F]{4,}UL")
BRIDGE_BEGIN = "Native text input bridge:"
BRIDGE_END = "@interface ShimAppDelegate"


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
    def test_generic_markers_present(self):
        for d in DIRS.values():
            body = read(os.path.join(d, APPKIT)).decode("utf-8")
            for m in MARKERS:
                self.assertIn(m, body, "%s missing marker %r" % (APPKIT, m))

    def test_bridge_is_address_free(self):
        for d in DIRS.values():
            body = read(os.path.join(d, APPKIT)).decode("utf-8")
            self.assertIn(BRIDGE_BEGIN, body)
            start = body.index(BRIDGE_BEGIN)
            end = body.index(BRIDGE_END, start)
            section = body[start:end]
            self.assertIsNone(OFFSET.search(section),
                              "bridge section contains a hardcoded image offset")

    # Engine-prefixed class names (ALLCAPS/Prefix_Something) would mean the
    # bridge names a particular app's classes; the bridge must stay generic.
    APP_CLASS = re.compile(r"\b[A-Z]{2,}_[A-Za-z][a-z][A-Za-z0-9_]*\b")  # mixed case after the underscore: class-like, not an ALL-CAPS macro

    def test_bridge_names_no_app_classes(self):
        for d in DIRS.values():
            body = read(os.path.join(d, APPKIT)).decode("utf-8")
            start = body.index(BRIDGE_BEGIN)
            end = body.index(BRIDGE_END, start)
            section = body[start:end]
            self.assertIsNone(self.APP_CLASS.search(section),
                              "bridge section names an app-prefixed class")

    def test_no_host_paths_or_credentials(self):
        for d in DIRS.values():
            body = read(os.path.join(d, APPKIT)).decode("utf-8")
            self.assertNotIn("/data/", body,
                             "%s contains an absolute host path" % APPKIT)
            self.assertIsNone(CRED.search(body),
                              "%s contains a credential-shaped string" % APPKIT)


class TestR2Fix(unittest.TestCase):
    """Card 09d: the startup NSNotificationCenter registration race (R2).

    The cold-start crash stack ran through the shim's addObserver hook into
    CoreFoundation's lazy notification-center initialization. The fix has two
    halves, both verified statically here: the hook serializes every forwarded
    registration on one lock and drops malformed input; the text bridge never
    registers observers (it polls the app-active / key-window state instead).
    """

    def _appkit(self, d):
        return read(os.path.join(d, APPKIT)).decode("utf-8")

    def test_observer_hook_is_serialized(self):
        for d in DIRS.values():
            body = self._appkit(d)
            start = body.index("static void ShimAddObserver(")
            end = body.index("__attribute__((constructor)) static void HookLateObservers", start)
            fn = body[start:end]
            self.assertIn("@synchronized (gAddObserverLock)", fn,
                          "%s: ShimAddObserver does not serialize the forwarded registration" % APPKIT)
            self.assertIn("if (!observer || !sel) return", fn,
                          "%s: ShimAddObserver lacks the malformed-input guard" % APPKIT)
            ctor = body[end:]
            self.assertIn("gAddObserverLock = [NSObject new]", ctor,
                          "%s: the lock token is not created before the hook is installed" % APPKIT)

    def test_bridge_polls_instead_of_observing(self):
        for d in DIRS.values():
            body = self._appkit(d)
            self.assertNotIn("ShimKeyboardRetryObserver", body,
                             "%s: the bridge observer class must be gone (poll instead)" % APPKIT)
            start = body.index(BRIDGE_BEGIN)
            end = body.index(BRIDGE_END, start)
            section = body[start:end]
            self.assertNotIn("addObserver:", section,
                             "%s: bridge section must not register NSNotificationCenter observers" % APPKIT)
            self.assertIn("ShimTextBridgeKeyboardPollTick", section,
                          "%s: bridge section lacks the polling tick" % APPKIT)
            self.assertIn("ShimTextBridgeRegisterKeyboardRetry", section,
                          "%s: bridge section lacks the polling lifecycle" % APPKIT)
            self.assertIn("timerWithTimeInterval", section,
                          "%s: the poll must be a plain timer (no registration path)" % APPKIT)


class TestDocsSection(unittest.TestCase):
    def test_section_present_before_references(self):
        specs = [
            (os.path.join(REPO, "docs", "LINUX.md"),
             "## 10. Native text input bridge", "## References"),
            (os.path.join(REPO, "docs", "LINUX.zh.md"),
             "## 10. 原生文本输入桥接", "## 参考"),
        ]
        for path, heading, refs in specs:
            body = read(path).decode("utf-8")
            self.assertIn(heading, body, "%s missing section 10 heading" % path)
            self.assertLess(body.index(heading), body.index(refs),
                            "%s: section 10 must precede %s" % (path, refs))

    def test_section_covers_boundaries(self):
        for path in (os.path.join(REPO, "docs", "LINUX.md"),
                     os.path.join(REPO, "docs", "LINUX.zh.md")):
            body = read(path).decode("utf-8")
            for token in ("UITextInput", "insertText", "IME", "libShim_"):
                self.assertIn(token, body,
                              "%s section coverage missing %r" % (path, token))
            self.assertNotIn("/data/", body,
                             "%s contains an absolute host path" % path)


if __name__ == "__main__":
    unittest.main()
