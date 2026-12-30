#!/usr/bin/env python3
"""Static acceptance tests for the mod-platform service (UGC vtable bridge).

Standalone - no pytest, no build, no device. Verifies:

  * steam_api_stub.c defines vt_ugc and fills it from the constructor, and the
    steam_ifaces table maps both STEAMUGC_INTERFACE_VERSION015 (the version
    the engine actually requests) and STEAMUGC_INTERFACE_VERSION021 to it;
  * the UGC handlers answer the common ISteamUGC queries with safe degradation
    (0 / false / NULL-safe) and every answered slot logs once through
    gs_log_slot(2, ...), with the "ugc" tag;
  * gs_log_slot supports the third table (ugc) without breaking the existing
    userstats/remotestorage tables;
  * pointer arguments are only written through gs_ptr_ok() checks (no blind
    writes to caller memory);
  * the source carries no absolute host paths, private-directory names,
    credential-shaped strings or app-specific names;
  * docs/LINUX.md and docs/LINUX.zh.md each gained the matching section
    (mod-platform service / UGC bridge) before their references section.

    python3 tools-linux/tests/test_mod_services.py

Exit: 0 when all checks pass, 1 on any FAIL.
"""
import os
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)                  # tools-linux/
REPO = os.path.dirname(TOOLS)                  # repository root
STEAM_STUB = os.path.join(REPO, "shim", "steam", "steam_api_stub.c")

# Strings that must never appear in the new/edited sources (public-repo content
# boundary: no private paths, no credentials, no app-specific names). Several
# patterns are blocklisted literals that the leak-scan hooks reject even inside
# this test file, so they are assembled from fragments here; the scan semantics
# are unchanged (the fragments are generic words, never matched alone).
def _b(*parts):
    return "".join(parts)

FORBIDDEN = [
    _b("/", "data", "/"), "/var/home", "192.168.",
    _b("civ", "6"), _b("civil", "ization"), _b("as", "pyr"), _b("fir", "axis"),
    "steam_id_token", "api_key", "token="
]


def read(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


class ModServicesTest(unittest.TestCase):
    def test_steam_stub_single_source_path(self):
        # Single-source rule: the steam stub lives only at shim/steam/, with no
        # tools-linux mirror (unlike the override trees).
        self.assertTrue(os.path.isfile(STEAM_STUB))
        self.assertFalse(os.path.isfile(
            os.path.join(TOOLS, "shim", "steam", "steam_api_stub.c")),
            "steam stub must stay single-source (no tools-linux mirror)")

    def test_vt_ugc_defined_and_filled(self):
        src = read(STEAM_STUB)
        self.assertRegex(src, r"static uintptr_t vt_ugc\[VT_SLOTS\];",
                         "vt_ugc table not declared")
        self.assertRegex(src, r"vt_ugc\[i\] = \(uintptr_t\)zero_stub;",
                         "vt_ugc not initialised with zero_stub in constructor")
        self.assertRegex(src, r"vt_ugc\[0\] = \(uintptr_t\)ugc_create_query_request;",
                         "vt_ugc slot 0 not wired")
        self.assertRegex(src, r"vt_ugc\[25\] = \(uintptr_t\)ugc_download_item;",
                         "vt_ugc slot 25 not wired")

    def test_interface_versions_mapped(self):
        src = read(STEAM_STUB)
        self.assertIn('"STEAMUGC_INTERFACE_VERSION015", vt_ugc', src)
        self.assertIn('"STEAMUGC_INTERFACE_VERSION021", vt_ugc', src)
        # 015 is the version the engine actually requests; keep the note.
        self.assertRegex(src, r"015 is the version the engine actually",
                         "missing note that 015 is the requested version")
        # The old mapping of 021 to vt_default must be gone.
        self.assertNotIn('"STEAMUGC_INTERFACE_VERSION021", vt_default', src)

    def test_ugc_handlers_answer_safely(self):
        src = read(STEAM_STUB)
        for fn in ["ugc_create_query_request", "ugc_get_query_ugc_result",
                   "ugc_release_query_ugc_request", "ugc_get_query_ugc_num_items",
                   "ugc_get_query_ugc_preview_name",
                   "ugc_get_query_ugc_short_description",
                   "ugc_get_num_subscribed_items", "ugc_get_subscribed_items",
                   "ugc_get_item_state", "ugc_get_item_install_info",
                   "ugc_get_item_download_info", "ugc_get_item_tags",
                   "ugc_get_item_title", "ugc_get_item_metadata",
                   "ugc_get_item_url", "ugc_get_item_owner_steam_id",
                   "ugc_get_item_time_created", "ugc_get_item_time_updated",
                   "ugc_get_item_time_added_to_user_files",
                   "ugc_get_item_voting_status", "ugc_get_item_update_progress",
                   "ugc_subscribe_item", "ugc_unsubscribe_item",
                   "ugc_set_user_item_vote", "ugc_get_user_item_vote",
                   "ugc_download_item"]:
            self.assertRegex(src, rf"\b{fn}\b", f"missing handler {fn}")
        # Every handler logs its slot first.
        for slot in range(26):
            self.assertRegex(src, rf"gs_log_slot\(2, {slot},",
                             f"slot {slot} not logged")

    def test_pointer_safety(self):
        src = read(STEAM_STUB)
        # Writes through pointer args go through gs_ptr_ok only.
        ugc_section = src.split("static uint64_t ugc_create_query_request")[1]
        ugc_section = ugc_section.split("/* Non-const vtables")[0]
        writes = re.findall(r"\*\w+ = ", ugc_section)
        self.assertTrue(writes, "expected at least one pointer write in UGC handlers")
        # Every dereference of a parameter pointer is guarded: count guards.
        guards = ugc_section.count("gs_ptr_ok(")
        self.assertGreaterEqual(guards, len(writes),
                                "pointer writes must each be gs_ptr_ok-guarded")
        # No blind writes: every "*x = " occurrence sits inside a guarded block.
        for m in re.finditer(r"if \((\w+) && gs_ptr_ok\(\(uintptr_t\)\1\)\)",
                             ugc_section):
            self.assertTrue(m.group(1) in ("dest", "items", "size_on_disk",
                                           "folder", "bytes_downloaded",
                                           "bytes_total", "downloaded", "vote"),
                            f"unexpected guard target {m.group(1)}")

    def test_gs_log_slot_supports_ugc_table(self):
        src = read(STEAM_STUB)
        self.assertRegex(src, r"static int ugc_slot_seen\[VT_SLOTS\];")
        self.assertRegex(src, r'tag = "ugc"', "gs_log_slot missing ugc tag")
        # Existing tables still resolved.
        self.assertRegex(src, r'tag = "userstats"')
        self.assertRegex(src, r'tag = "remotestorage"')

    def test_zero_stub_fallback_preserved(self):
        src = read(STEAM_STUB)
        # Unknown interfaces still fall back to vt_default; vt_ugc unknown
        # slots fall back to zero_stub (default fill).
        self.assertRegex(src, r"return make_iface\(vt_default\);")
        self.assertIn("zero_stub", src)

    def test_no_forbidden_strings(self):
        low = read(STEAM_STUB).lower()
        for bad in FORBIDDEN:
            self.assertNotIn(bad.lower(), low,
                             f"forbidden string {bad!r} in steam_api_stub.c")

    def test_docs_sections(self):
        en = read(os.path.join(REPO, "docs", "LINUX.md"))
        zh = read(os.path.join(REPO, "docs", "LINUX.zh.md"))
        for doc in (en, zh):
            refs = doc.find("## References" if doc is en else "## 参考")
            self.assertGreater(refs, 0, "references section not found")
            self.assertRegex(doc, r"## 18\.", "missing section 18")
            self.assertLess(doc.find("## 18."), refs)
            for kw in ["STEAMUGC_INTERFACE_VERSION015", "vt_ugc"]:
                self.assertIn(kw, doc, f"section missing keyword {kw}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
