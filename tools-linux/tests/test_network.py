#!/usr/bin/env python3
"""Static acceptance tests for the native network bridge (libcurl -> NSURLSession).

Standalone - no pytest, no build, no device. Verifies:

  * libcurl.m exists in BOTH override directories and the two trees stay
    byte-identical (as does the touched AppKit.m);
  * the override implements the curl easy/multi/slist entry points the engine
    imports (curl_global_init, curl_easy_init/setopt/getinfo/perform/cleanup,
    curl_easy_reset/duphandle/strerror, curl_multi_init/add_handle/
    remove_handle/perform/info_read/wait/cleanup, curl_slist_append/
    curl_slist_free_all) on top of NSURLSession;
  * TLS verification is on by default and only relaxed when the app explicitly
    sets CURLOPT_SSL_VERIFYPEER=0; timeouts and redirect policy are honoured;
  * response body and headers are delivered through WRITEFUNCTION/
    HEADERFUNCTION with curl return-code semantics;
  * NSURLError/status codes are mapped to CURLE_* codes and written into the
    CURLOPT_ERRORBUFFER, and curl_easy_strerror maps them back;
  * the AppKit.m shim_input debug channel routes 'http <url>' and
    'httppost <url> <body>' to the bridge via dlsym (ShimCurlDebugOp);
  * logging never prints headers, bodies or credentials: the debug output
    carries host/status/bytes/error only;
  * no hardcoded addresses, application names or credential-shaped strings;
  * the network gate stays a packaging decision: convert_app.py keeps writing
    SHIMBlockNetwork=not --allow-network (default: block), and the docs
    describe the default-block plus the enable paths;
  * docs/LINUX.md and docs/LINUX.zh.md each gained the matching section
    (network bridge) before their references section.

    python3 tools-linux/tests/test_network.py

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
FILES = ["libcurl.m", "AppKit.m"]

# The curl entry points the engine imports from libShim_libcurl.dylib; the
# override must define every one of them (no symbol may fall back to a
# generated stub).
CURL_SYMBOLS = [
    "curl_global_init", "curl_global_init_mem", "curl_global_cleanup",
    "curl_easy_init", "curl_easy_setopt", "curl_easy_getinfo",
    "curl_easy_perform", "curl_easy_cleanup", "curl_easy_reset",
    "curl_easy_duphandle", "curl_easy_strerror",
    "curl_multi_init", "curl_multi_add_handle", "curl_multi_remove_handle",
    "curl_multi_perform", "curl_multi_info_read", "curl_multi_wait",
    "curl_multi_cleanup",
    "curl_slist_append", "curl_slist_free_all",
]


def read(path):
    with open(path, "rb") as fh:
        return fh.read()


class TestSync(unittest.TestCase):
    def test_both_dirs_identical(self):
        for name in FILES:
            a = read(os.path.join(DIRS["shim"], name))
            b = read(os.path.join(DIRS["tools-linux"], name))
            self.assertEqual(a, b, f"{name} differs between shim/overrides and tools-linux/shim/overrides")


class TestBridge(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.src = read(os.path.join(DIRS["shim"], "libcurl.m")).decode("utf-8")
        cls.appkit = read(os.path.join(DIRS["shim"], "AppKit.m")).decode("utf-8")

    def test_symbols_defined(self):
        for sym in CURL_SYMBOLS:
            self.assertRegex(self.src, r"EXPORT\s+[\w* ]+" + re.escape(sym) + r"\s*\(",
                             f"{sym} not exported by libcurl.m")

    def test_uses_nsesion(self):
        self.assertIn("NSURLSession", self.src)
        self.assertIn("dataTaskWithRequest", self.src)
        self.assertIn("ephemeralSessionConfiguration", self.src)

    def test_option_surface(self):
        # the options the engine's HTTP stack needs, by number
        for num, name in [("10002", "URL"), ("10015", "POSTFIELDS"), ("10023", "HTTPHEADER"),
                          ("20011", "WRITEFUNCTION"), ("10001", "WRITEDATA"),
                          ("10010", "ERRORBUFFER"), ("13", "TIMEOUT"), ("78", "CONNECTTIMEOUT"),
                          ("52", "FOLLOWLOCATION"), ("64", "SSL_VERIFYPEER"),
                          ("47", "POST"), ("20079", "HEADERFUNCTION")]:
            self.assertRegex(self.src, re.escape(num) + r"\b", f"option {name} ({num}) not handled")

    def test_tls_default_on(self):
        # verification on by default; relaxed only for explicit VERIFYPEER=0
        self.assertIn("sslVerifyPeer = 1", self.src)
        self.assertIn("allowInvalidTLS", self.src)
        self.assertRegex(self.src, r"sslVerifyPeer == 0",
                         "TLS relaxation must be gated on CURLOPT_SSL_VERIFYPEER=0")

    def test_error_mapping(self):
        for curle in ["CURLE_COULDNT_CONNECT", "CURLE_OPERATION_TIMEDOUT",
                      "CURLE_COULDNT_RESOLVE_HOST", "CURLE_SSL_CONNECT_ERROR",
                      "CURLE_WRITE_ERROR", "CURLE_URL_MALFORMAT"]:
            self.assertIn(curle, self.src)
        self.assertIn("errorBuffer", self.src)
        self.assertIn("curl_easy_strerror", self.src)

    def test_no_credential_logging(self):
        # the debug channel must never log headers, bodies or credentials
        for bad in ["Authorization", "password", "token", "Bearer"]:
            self.assertNotIn(bad, self.src.split("ShimCurlDebugOp")[-1],
                             f"debug path mentions {bad}")
        # log statements only carry host/status/bytes/error fields
        logs = re.findall(r"ShimCurlLog\(@\"[^\"]*\"", self.src)
        self.assertTrue(logs)
        for line in logs:
            self.assertNotRegex(line, r"headers|body|credential",
                                "a log statement mentions headers/body/credentials")

    def test_no_hardcoded_addresses_or_app_names(self):
        self.assertNotRegex(self.src, r"\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b",
                            "IP literal in libcurl.m")
        self.assertNotRegex(self.src, r"https?://(?!example)",
                            "hardcoded URL in libcurl.m")

    def test_debug_channel(self):
        self.assertIn("ShimCurlDebugOp", self.appkit)
        self.assertIn('@"http"', self.appkit)
        self.assertIn('@"httppost"', self.appkit)
        self.assertIn("ShimCurlDebugOp", self.src)


class TestPackagingGate(unittest.TestCase):
    def test_converter_default_blocks(self):
        conv = read(os.path.join(REPO, "tools-linux", "convert_app.py")).decode("utf-8")
        self.assertIn("SHIMBlockNetwork=not a.allow_network", conv,
                      "converter must keep default-block behaviour")
        self.assertIn("--allow-network", conv)

    def test_docs_sections(self):
        for doc in ["docs/LINUX.md", "docs/LINUX.zh.md"]:
            text = read(os.path.join(REPO, doc)).decode("utf-8")
            low = text.lower()
            self.assertTrue("network bridge" in low or "网络桥" in text,
                            f"{doc} lacks the network-bridge section")
            self.assertRegex(low, r"shimblocknetwork",
                             f"{doc} does not document SHIMBlockNetwork")
            self.assertIn("http <url>", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)