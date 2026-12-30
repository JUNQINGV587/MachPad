#!/usr/bin/env python3
"""Static acceptance tests for the native text input bridge (card: native-text-input).

Standalone — no pytest, no build, no device. Verifies:

  * AppKit.m exists in BOTH override directories and the two trees stay
    byte-identical (the two shim trees must stay in sync);
  * the converter's overrides(name) discovery rule picks the AppKit override
    files up by library name — mirrored here as pure path logic, convert_app.py
    is not imported;
  * AppKit.m carries the generic text-bridge markers: a hidden real UITextField
    input surface (the one UIKit view that reliably raises the system keyboard)
    with a UITextFieldDelegate that captures committed text (insertText:
    replacementRange: engine contract), detects IME composition via
    markedTextRange, re-injects backspace as the delete key, and the
    -[NSView interpretKeyEvents:] forwarder that lets hardware keyboards
    produce text;
  * the bridge adds no hardcoded executable offsets of its own (the touch
    path's offsets predate it and are out of scope);
  * the sources carry no absolute host paths (/data/...) or credential-shaped
    strings;
  * card 09d R2 hardening markers: the addObserver hook serializes forwarded
    registrations and drops malformed input;
  * card 09e R2 fix markers: attach is inert (records the client pointer only —
    no UIKit view creation, no first-responder call), the input surface is
    created by a deferred, app-active-gated creator, and the only notification
    registration is the block-API keyboard-show diagnostic taken at
    deferred-creation time (after the cold-start race window);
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
APPKIT_FILES = ["AppKit.m", "AppKit_Flat.m", "AppKit_GameServices.m", "AppKit_RuntimeHooks.m", "AppKit_Stats.m"]

# Generic behaviour markers the bridge must carry (app-agnostic API names).
MARKERS = [
    "ShimTextInputField",                   # the hidden UITextField input surface
    "UITextFieldDelegate",                  # delegate captures committed text
    "shouldChangeCharactersInRange",        # commit capture point
    "markedTextRange",                      # IME composition detection
    "insertText:replacementRange:",         # engine text-client contract
    "ShimTextBridgeInjectDelete",           # delete re-injection (delete key)
    "interpretKeyEvents:",                  # hardware keyboard text forwarder
    "ShimTextBridgeAttach",                 # first-responder / client hook
    "ShimTextBridgeDetach",
    "SHIM text bridge",                     # log prefix
    # Card 09c: injection-target discrimination + debug text injection.
    "imp == (IMP)ShimMissing",              # stub-IMP guard: stubs never clients
    "via=%@",                               # attach source is logged
    # Card 09e: deferred input-surface creation (R2) + hidden-field traits.
    "ShimTextBridgeScheduleDeferred",       # attach only schedules creation
    "ShimTextBridgeDeferredCreate",         # post-startup surface creation
    "ShimTextInputFieldEnsure",             # lazy field creation (deferred/kb only)
    "UIKeyboardWillShowNotification",       # keyboard-show diagnostic (block API)
    "UITextAutocorrectionTypeNo",           # traits off: the app owns editing
    'isEqualToString:@"text"',              # debug: text <utf8>
    'isEqualToString:@"mark"',              # debug: mark <text>
    'isEqualToString:@"unmark"',            # debug: unmark (commit)
    'isEqualToString:@"del"',               # debug: del (delete injection)
    'isEqualToString:@"kb"',                # debug: kb (raise keyboard)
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
    """Cards 09d/09e: the cold-start registration race (R2).

    The crash stack ran through the shim's addObserver hook into CoreFoundation's
    lazy notification-center initialization, racing the engine's own startup
    registrations. Hardening (09d): the hook serializes every forwarded
    registration on one lock and drops malformed input. Card 09e: the text
    bridge no longer creates any UIKit view or touches first responder at
    attach time — the input surface is created only after startup (deferred,
    app-active gated) or on an explicit debug command — removing the
    startup UIKit/CF work that raced those registrations.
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

    def test_attach_is_inert(self):
        """Attach records the client pointer only — no UIKit work (R2)."""
        for d in DIRS.values():
            body = self._appkit(d)
            # Anchor inside the bridge section: the symbols are also
            # forward-declared near the top of the file.
            sec_start = body.index(BRIDGE_BEGIN)
            start = body.index("static void ShimTextBridgeAttach(", sec_start)
            end = body.index("static void ShimTextBridgeDetach(", start)
            fn = body[start:end]
            for banned in ("ShimTextInputFieldEnsure", "becomeFirstResponder",
                           "resignFirstResponder", "addSubview",
                           "timerWithTimeInterval", "dispatch_after"):
                self.assertNotIn(banned, fn,
                                 "%s: attach path must be inert, found %r" % (APPKIT, banned))
            self.assertIn("gShimTextClient = client", fn,
                          "%s: attach must record the client pointer" % APPKIT)
            self.assertIn("ShimTextBridgeScheduleDeferred", fn,
                          "%s: attach must schedule the deferred creator" % APPKIT)

    def test_surface_creation_is_deferred_and_gated(self):
        for d in DIRS.values():
            body = self._appkit(d)
            start = body.index("static void ShimTextBridgeDeferredCreate(void) {")
            end = body.index("static void ShimTextBridgeScheduleDeferred(", start)
            fn = body[start:end]
            self.assertIn("UIApplicationStateActive", fn,
                          "%s: deferred creation must gate on app-active state" % APPKIT)
            self.assertIn("ShimTextInputFieldEnsure", fn,
                          "%s: deferred creator must create the input surface" % APPKIT)
            self.assertIn("becomeFirstResponder", fn,
                          "%s: deferred creator must make the surface first responder" % APPKIT)
            sched_start = end
            sched = body[sched_start:sched_start + 500]
            self.assertIn("dispatch_after", sched,
                          "%s: scheduling must be a delayed recheck, not an immediate create" % APPKIT)

    def test_no_hooked_registration_in_bridge(self):
        for d in DIRS.values():
            body = self._appkit(d)
            start = body.index(BRIDGE_BEGIN)
            end = body.index(BRIDGE_END, start)
            section = body[start:end]
            # The hooked path is addObserver:selector:name:object: — a bridge
            # call through it would contain "addObserver:". The block API
            # (addObserverForName:...) does not, and is only taken at
            # deferred-creation time (post-startup).
            self.assertNotIn("addObserver:", section,
                             "%s: bridge registers through the hooked path" % APPKIT)
            self.assertIn("addObserverForName:", section,
                          "%s: keyboard-show diagnostic missing" % APPKIT)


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
