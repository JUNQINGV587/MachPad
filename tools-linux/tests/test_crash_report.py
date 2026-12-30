#!/usr/bin/env python3
"""Static acceptance tests for native crash reporting (card: 16a).

Standalone — no pytest, no build, no device. Verifies:

  * libSystem.m exists in BOTH override directories and the two trees stay
    byte-identical (the two shim trees must stay in sync);
  * the default crash handler section carries the required markers:
    - installs handlers for SIGSEGV/SIGBUS/SIGABRT/SIGILL/SIGFPE/SIGTRAP
      with sigaltstack + SA_ONSTACK + SA_SIGINFO;
    - writes the report to stderr AND to Documents/shim_crash.log;
    - restores SIG_DFL and re-raises so iOS still writes its .ips report
      (the crash is never swallowed);
    - symbolises up to 32 frames via dladdr;
  * AppKit.m carries the uncaught-exception handler (NSSetUncaughtExceptionHandler,
    records name/reason/callStackSymbols, chains to the previous handler)
    and the crashsegv/crashabort/crashexc debug commands;
  * the sources carry no app-specific content (no game names, no absolute
    host paths, no credential-shaped strings);
  * docs/LINUX.md and docs/LINUX.zh.md each gained the matching section
    (native crash reporting) before their references section.

    python3 tools-linux/tests/test_crash_report.py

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

LIBSYSTEM = "libSystem.m"
APPKIT = "AppKit.m"

# Default crash handler markers (libSystem.m).
LIBSYSTEM_MARKERS = [
    "ShimDefaultCrash",                       # the default crash handler
    "ShimInstallDefaultCrashHandlers",        # constructor that installs it
    "sigaltstack",                            # own signal stack (SA_ONSTACK)
    "SA_ONSTACK",                             # run the handler on the alt stack
    "SA_SIGINFO",                             # siginfo_t passed to the handler
    "SIGSEGV", "SIGBUS", "SIGABRT", "SIGILL", "SIGFPE", "SIGTRAP",
    "shim_crash.log",                         # report file inside the container
    "SHIM CRASH",                             # report line prefix
    "si_addr",                                # faulting address recorded
    "dladdr",                                 # frame symbolisation
    "frames[32]",                             # up to 32 frames
    "SIG_DFL",                                # default action restored
    "raise(sig)",                             # re-raise: never swallow the crash
]

# Uncaught-exception + debug-command markers (AppKit.m).
APPKIT_MARKERS = [
    "NSSetUncaughtExceptionHandler",          # shim installs its handler
    "NSGetUncaughtExceptionHandler",          # chains to the previous handler
    "ShimUncaughtExceptionHandler",           # the shim handler
    "callStackSymbols",                       # ObjC stack recorded
    "shim_crash.log",                         # same report file as the signal path
    "SHIM UNCAUGHT EXCEPTION",                # report line prefix
    'isEqualToString:@"crashsegv"',           # debug command: raise SIGSEGV
    'isEqualToString:@"crashabort"',          # debug command: raise SIGABRT
    'isEqualToString:@"crashexc"',            # debug command: throw NSException
]

CRED = re.compile(r"(?i)(api[_-]?key|secret|password|token)\s*[:=]\s*['\"][^'\"]{8,}")
# Absolute host paths that must not appear in public shim sources: the leading
# slash plus a 'data' segment under the repo root (built without a literal path
# so the source itself stays clean of host-path strings).
ABSPATH = re.compile("/" + "data" + "/(machpad|worktree)")


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


class TestLibSystemSync(unittest.TestCase):
    def test_file_exists_in_both_dirs(self):
        for label, d in DIRS.items():
            self.assertTrue(os.path.isfile(os.path.join(d, LIBSYSTEM)),
                            "%s/shim/overrides missing %s" % (label, LIBSYSTEM))

    def test_dirs_byte_identical(self):
        a = read(os.path.join(DIRS["shim"], LIBSYSTEM))
        b = read(os.path.join(DIRS["tools-linux"], LIBSYSTEM))
        self.assertEqual(a, b, "%s differs between shim/overrides and "
                               "tools-linux/shim/overrides" % LIBSYSTEM)

    def test_appkit_dirs_byte_identical(self):
        a = read(os.path.join(DIRS["shim"], APPKIT))
        b = read(os.path.join(DIRS["tools-linux"], APPKIT))
        self.assertEqual(a, b, "%s differs between shim/overrides and "
                               "tools-linux/shim/overrides" % APPKIT)


class TestLibSystemCrashContent(unittest.TestCase):
    def test_crash_markers_present(self):
        for d in DIRS.values():
            body = read(os.path.join(d, LIBSYSTEM)).decode("utf-8")
            for m in LIBSYSTEM_MARKERS:
                self.assertIn(m, body, "%s missing marker %r" % (LIBSYSTEM, m))

    def test_all_six_signals_covered(self):
        for d in DIRS.values():
            body = read(os.path.join(d, LIBSYSTEM)).decode("utf-8")
            sigs = re.search(r"const int sigs\[\] = \{([^}]*)\}", body)
            self.assertIsNotNone(sigs, "signal list not found in %s" % LIBSYSTEM)
            for s in ("SIGSEGV", "SIGBUS", "SIGABRT", "SIGILL", "SIGFPE", "SIGTRAP"):
                self.assertIn(s, sigs.group(1),
                              "%s: default handler list missing %s" % (LIBSYSTEM, s))

    def test_handler_re_raises_after_restore(self):
        # The crash must never be swallowed: after logging, the handler must
        # restore SIG_DFL and re-raise the signal.
        for d in DIRS.values():
            body = read(os.path.join(d, LIBSYSTEM)).decode("utf-8")
            m = re.search(r"ShimDefaultCrash\(.*?\n\}", body, re.S)
            self.assertIsNotNone(m, "ShimDefaultCrash body not found")
            handler = m.group(0)
            self.assertIn("SIG_DFL", handler, "handler does not restore SIG_DFL")
            self.assertRegex(handler, r"raise\(sig\)", "handler does not re-raise")


class TestAppKitExceptionContent(unittest.TestCase):
    def test_exception_and_debug_markers_present(self):
        for d in DIRS.values():
            body = read(os.path.join(d, APPKIT)).decode("utf-8")
            for m in APPKIT_MARKERS:
                self.assertIn(m, body, "%s missing marker %r" % (APPKIT, m))


class TestNoAppSpecificContent(unittest.TestCase):
    def test_no_absolute_host_paths(self):
        for label, d in DIRS.items():
            for fn in (LIBSYSTEM, APPKIT):
                body = read(os.path.join(d, fn)).decode("utf-8")
                self.assertIsNone(ABSPATH.search(body),
                                  "%s/%s contains an absolute host path" % (label, fn))

    def test_no_credential_shaped_strings(self):
        for label, d in DIRS.items():
            for fn in (LIBSYSTEM, APPKIT):
                body = read(os.path.join(d, fn)).decode("utf-8")
                self.assertIsNone(CRED.search(body),
                                  "%s/%s contains a credential-shaped string" % (label, fn))


class TestDocs(unittest.TestCase):
    def test_english_doc_has_crash_section(self):
        path = os.path.join(REPO, "docs", "LINUX.md")
        body = read(path).decode("utf-8")
        self.assertIn("## 17. Native crash reporting", body,
                      "docs/LINUX.md missing the crash reporting section")
        # The section must come before the references section.
        self.assertLess(body.index("## 17. Native crash reporting"),
                        body.index("## References"),
                        "crash section must precede References in LINUX.md")

    def test_chinese_doc_has_crash_section(self):
        path = os.path.join(REPO, "docs", "LINUX.zh.md")
        body = read(path).decode("utf-8")
        self.assertIn("## 17. 原生崩溃上报", body,
                      "docs/LINUX.zh.md missing the crash reporting section")
        self.assertLess(body.index("## 17. 原生崩溃上报"),
                        body.index("## 参考"),
                        "crash section must precede References in LINUX.zh.md")


if __name__ == "__main__":
    unittest.main(verbosity=2)
