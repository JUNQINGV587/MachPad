/*
 * steam_api_stub.c - minimal offline Steam API shim for games the user owns.
 *
 * Installed over the bundled Contents/MacOS/libsteam_api.dylib by
 * convert_app.py --steam-stub so the game gets past its Steam check without a
 * Steam client. Exports exactly the 11 symbols typical games import (and friends)
 * import; every interface method is a zero stub except the few hand-answered
 * ones below (vtable offsets validated against the real libsteam_api).
 *
 * Pure C, arm64-apple-ios17.0 dylib, depends on libSystem only.
 * Log lines are prefixed "SHIM steam:" and go to stderr (console.log); each
 * interface version is logged once.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/stat.h>
#include <pthread.h>
#include <dlfcn.h>

#define VT_SLOTS 256 /* every interface gets an over-sized zero vtable */

/* Default implementation of every unhandled interface method: return 0. */
static uintptr_t zero_stub(void) { return 0; }

/* --- SteamUser023 --- */
static uint64_t user_blogged_on(void *self) { (void)self; return 1; }
static uint64_t user_get_steam_id(void *self) { (void)self; return 76561198000000001ULL; }
static uint64_t user_get_steam_level(void *self) { (void)self; return 1; }

/* --- SteamFriends018 --- */
static const char *friends_persona_name(void *self) { (void)self; return "Junqing"; }
static uint64_t friends_persona_state(void *self) { (void)self; return 1; }

/* --- SteamUtils010 --- */
static uint64_t utils_app_id(void *self) { (void)self; return 0x13c52c; } /* 1295660 */
static uint64_t utils_overlay_disabled(void *self) { (void)self; return 0; }
static const char *utils_ui_language(void *self) { (void)self; return "english"; }

/* --- STEAMAPPS_INTERFACE_VERSION008 --- */
static uint64_t apps_bis_subscribed(void *self) { (void)self; return 1; }
static const char *apps_languages(void *self) { (void)self; return "english"; }
static const char *apps_game_language(void *self) { (void)self; return "english"; }
static uint64_t apps_is_subscribed(void *self) { (void)self; return 1; }

/* --- SteamInput006 string/glyph accessors --- */
static const char *input_glyph_svg(void *self, uint64_t origin, uint64_t flags)
{
    (void)self; (void)origin; (void)flags;
    return "";
}
static const char *input_glyph_png(void *self, uint64_t origin, uint64_t size,
                                    uint64_t flags)
{
    (void)self; (void)origin; (void)size; (void)flags;
    return "";
}
static const char *input_string_action(void *self, uint64_t origin)
{
    (void)self; (void)origin;
    return "";
}
static const char *input_string_handle(void *self, uint64_t handle)
{
    (void)self; (void)handle;
    return "";
}


/* --- SteamController008 (ISteamController): log every legacy call, pretend
 * one Steam controller is connected so the game's gamepad path can be traced. */
static uintptr_t vt_ctrl[VT_SLOTS];
static int ctrl_slot_seen[VT_SLOTS];

static char ctrl_seen_names[32][48];
static int ctrl_seen_name_count;
static int ctrl_name_is_new(const char *nm)
{
    int i;
    for (i = 0; i < ctrl_seen_name_count; i++)
        if (strcmp(ctrl_seen_names[i], nm) == 0) return 0;
    if (ctrl_seen_name_count < 32) {
        strncpy(ctrl_seen_names[ctrl_seen_name_count], nm, 47);
        ctrl_seen_names[ctrl_seen_name_count][47] = 0;
        ctrl_seen_name_count++;
    }
    return 1;
}
static void ctrl_log(int slot, uintptr_t a0, uintptr_t a1, uintptr_t a2)
{
    if (slot >= 0 && slot < VT_SLOTS) {
        if (slot != 11 && ctrl_slot_seen[slot]++) return;
    }
    if (slot == 11) {
        const char *s = (const char *)a1;
        if ((uintptr_t)s > 0x100000UL && (uintptr_t)s < 0x10000000000UL) {
            char buf[48]; int n = 0;
            while (n < 47 && s[n] >= 0x20 && s[n] < 0x7f) { buf[n] = s[n]; n++; }
            buf[n] = 0;
            if (n > 0 && ctrl_name_is_new(buf))
                fprintf(stderr, "SHIM steam ctrl action=%s\n", buf);
        }
        return;
    }
    fprintf(stderr, "SHIM steam ctrl slot=%d this=0x%lx a1=0x%lx a2=0x%lx\n", slot, (unsigned long)a0, (unsigned long)a1, (unsigned long)a2);
    if (slot == 4 || slot == 5 || slot == 11 || slot == 12 || slot == 15) {
        const char *s = (const char *)a1;
        /* Only touch a1 when it is a plausible user-space pointer: handles
         * from our tables look like 0x22.. / 0x11.. and -1 is invalid. */
        if ((uintptr_t)s > 0x100000UL && (uintptr_t)s < 0x10000000000UL) {
            char buf[64]; int n = 0;
            while (n < 63 && s[n] >= 0x20 && s[n] < 0x7f) { buf[n] = s[n]; n++; }
            buf[n] = 0;
            if (n > 0) fprintf(stderr, "SHIM steam ctrl slot=%d name=%s\n", slot, buf);
        }
    }
}

/* SteamController008 vtable order (Proton unix_private_generated.h):
 *  0 Init, 1 Shutdown, 2 RunFrame, 3 GetConnectedControllers,
 *  4 GetActionSetHandle, 5 ActivateActionSet, 6 GetCurrentActionSet,
 *  7-9 layer activate/deactivate, 10 GetActiveActionSetLayers,
 * 11 GetDigitalActionHandle, 12 GetDigitalActionData, 13 GetDigitalActionOrigins,
 * 14 GetAnalogActionHandle, 15 GetAnalogActionData, 16 GetAnalogActionOrigins,
 * 17 GetGlyphForActionOrigin, 18 GetStringForActionOrigin,
 * 19 StopAnalogActionMomentum, 20 GetMotionData, 21-24 haptics/LED,
 * 25 ShowBindingPanel, 26 GetInputTypeForHandle, 27 GetControllerForGamepadIndex,
 * 28 GetGamepadIndexForController, 29 GetStringForXboxOrigin,
 * 30 GetGlyphForXboxOrigin, 31 GetActionOriginFromXboxOrigin,
 * 32 TranslateActionOrigin, 33 GetControllerBindingRevision. */
static uint64_t ctrl_name_hash(const char *p);
static char ctrl_names[128][40];
static uintptr_t ctrl_handles[128];
static int ctrl_name_count;

static uintptr_t ctrl_intern_action(const char *nm, uintptr_t base)
{
    int i;
    if (!nm) return base;
    for (i = 0; i < ctrl_name_count; i++)
        if (i < 128 && strncmp(ctrl_names[i], nm, 39) == 0) return ctrl_handles[i];
    if (ctrl_name_count < 128) {
        strncpy(ctrl_names[ctrl_name_count], nm, 39);
        ctrl_names[ctrl_name_count][39] = 0;
        ctrl_handles[ctrl_name_count] = base + (uintptr_t)ctrl_name_count + 1;
        return ctrl_handles[ctrl_name_count++];
    }
    return base | (ctrl_name_hash(nm) & 0xFF);
}

static uintptr_t ctrl_press_handle(void)
{
    static time_t last_check;
    static uintptr_t cached;
    time_t now = time(NULL);
    if (now != last_check) {
        const char *home = getenv("HOME");
        char path[400];
        last_check = now;
        cached = 0;
        if (home) {
            snprintf(path, sizeof(path), "%s/Documents/shim_ctrl.txt", home);
            struct stat st;
            if (stat(path, &st) == 0 && (now - st.st_mtime) <= 3) {
                char nm[40];
                FILE *f = fopen(path, "rb");
                if (f) {
                    if (fgets(nm, sizeof(nm), f)) {
                        int n = (int)strlen(nm);
                        while (n > 0 && (nm[n-1] == '\n' || nm[n-1] == '\r' || nm[n-1] == ' ')) nm[--n] = 0;
                        if (n > 0) {
                            int i;
                            for (i = 0; i < ctrl_name_count && i < 128; i++)
                                if (strcmp(ctrl_names[i], nm) == 0) { cached = ctrl_handles[i]; break; }
                        }
                    }
                    fclose(f);
                }
            }
        }
    }
    return cached;
}
static uint64_t ctrl_name_hash(const char *p)
{
    uint64_t h = 5381;
    if (!p) return 0;
    for (; *p; p++) h = h * 33 + (unsigned char)*p;
    return h ? h : 1;
}

#define CTRL_FN(n) static uintptr_t ctrl_fn_##n(uintptr_t a0, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4) { \
    (void)a3; (void)a4; ctrl_log(n, a0, a1, a2); \
    (void)a1; (void)a2; \
    switch (n) { \
    case 0: case 1: return 1;                                  /* Init / Shutdown */ \
    case 3: if (a1) { ((uint64_t *)a1)[0] = 1; } return 1;     /* GetConnectedControllers */ \
    case 4: return 0x100;                                      /* GetActionSetHandle */ \
    case 5: return 0;                                          /* ActivateActionSet (void) */ \
    case 6: return 0x100;                                      /* GetCurrentActionSet */ \
    case 7: case 8: case 9: return 0;                          /* layers (void) */ \
    case 10: return 0;                                         /* GetActiveActionSetLayers */ \
    case 11: return (uintptr_t)ctrl_intern_action((const char *)a1, 0x200); /* GetDigitalActionHandle */ \
    case 12: { uintptr_t h = ctrl_press_handle(); if (h && (uint64_t)a2 == (uint64_t)h) return 0x0101; return 0; } /* GetDigitalActionData */ \
    case 13: return 0;                                         /* GetDigitalActionOrigins */ \
    case 14: return (uintptr_t)ctrl_intern_action((const char *)a1, 0x300); /* GetAnalogActionHandle */ \
    case 15: return 0;                                         /* GetAnalogActionData (inactive) */ \
    case 16: return 0;                                         /* GetAnalogActionOrigins */ \
    case 17: case 18: return (uintptr_t)"";                    /* glyph/string for origin */ \
    case 19: return 0;                                         /* StopAnalogActionMomentum */ \
    case 20: return 0;                                         /* GetMotionData */ \
    case 21: case 22: case 23: case 24: return 0;              /* haptics/LED */ \
    case 25: return 0;                                         /* ShowBindingPanel */ \
    case 26: return 2;                                         /* GetInputTypeForHandle (XBox360) */ \
    case 27: return 1;                                         /* GetControllerForGamepadIndex */ \
    case 28: return 0;                                         /* GetGamepadIndexForController */ \
    case 29: case 30: return (uintptr_t)"";                    /* Xbox origin string/glyph */ \
    case 31: case 32: return 0;                                /* origin translation */ \
    case 33: return 0;                                         /* GetControllerBindingRevision */ \
    default: return 0; \
    } }

CTRL_FN(0) CTRL_FN(1) CTRL_FN(2) CTRL_FN(3) CTRL_FN(4) CTRL_FN(5) CTRL_FN(6) CTRL_FN(7)
CTRL_FN(8) CTRL_FN(9) CTRL_FN(10) CTRL_FN(11) CTRL_FN(12) CTRL_FN(13) CTRL_FN(14) CTRL_FN(15)
CTRL_FN(16) CTRL_FN(17) CTRL_FN(18) CTRL_FN(19) CTRL_FN(20) CTRL_FN(21) CTRL_FN(22) CTRL_FN(23)
CTRL_FN(24) CTRL_FN(25) CTRL_FN(26) CTRL_FN(27) CTRL_FN(28) CTRL_FN(29) CTRL_FN(30) CTRL_FN(31)
CTRL_FN(32) CTRL_FN(33)

/* --- SteamInput006 minimal semantics (same shape as the controller probe) --- */
static uintptr_t input_si_ret1(void *a, void *b, void *c, void *d)
{ (void)a; (void)b; (void)c; (void)d; return 1; }
static uintptr_t input_si_ret100(void *a, void *b, void *c)
{ (void)a; (void)b; (void)c; return 0x100; }
static uintptr_t input_si_connected(void *self, uint64_t *out)
{ (void)self; if (out) { out[0] = 1; } return 1; }
static uintptr_t input_si_handle(void *self, const char *name)
{ (void)self; return (uintptr_t)(0x200 | (ctrl_name_hash(name) & 0xFF)); }

/* --- Game-services bridge routing (achievements / cloud storage) ---
 *
 * The bridge lives in the AppKit shim dylib (shim/overrides/AppKit_GameServices.m,
 * exported as ShimGS_* symbols). We resolve it at call time via dlsym(RTLD_DEFAULT)
 * - the same pattern the shim itself uses for its cross-dylib debug ops - so this
 * stub keeps its libSystem-only link dependency set (no new LC_LOAD_DYLIB). When the
 * bridge is absent (AppKit shim not loaded, or symbol missing) every slot below
 * keeps its original zero-stub result and the degradation is logged once.
 *
 * Slot indices for ISteamUserStats / ISteamRemoteStorage are INFERRED from the
 * Steamworks SDK header declaration order (steam_api_steamuserstats.h and the
 * remote-storage header); they were not verified against a live Steam client.
 * Every call is logged (slot= name=) so a device run can confirm or correct the
 * mapping; slots we are not confident about stay zero_stub. Stats have no
 * Game Center counterpart, so stat slots only log (they never change behaviour).
 *
 * The engine in the wild requests STEAMUSERSTATS_INTERFACE_VERSION012 (string
 * verified inside the game binary); 013 is mapped for newer builds. Both share
 * one vtable: the 012->013 delta is additive and does not touch the answered
 * slots. No binary in the current package references STEAMREMOTESTORAGE_*
 * (verified), so that vtable is dormant here; it exists so a cloud-capable
 * build can route file ops to the bridge.
 */
static void *gs_sym(const char *name) { return dlsym(RTLD_DEFAULT, name); }

static int gs_unavailable_logged;
static int gs_missing_log(void)
{
    if (!gs_unavailable_logged++)
        fprintf(stderr, "SHIM steam: game-services bridge unavailable; keeping "
                "zero-stub behaviour (load a shim dylib exporting ShimGS_*)\n");
    return 0;
}

/* Local unlock cache (SetAchievement adds, GetAchievement reads). Bounded. */
#define GS_CACHE_MAX 64
static char gs_cache[GS_CACHE_MAX][64];
static int gs_cache_count;

static int gs_cache_add(const char *name)
{
    int i;
    for (i = 0; i < gs_cache_count; i++)
        if (strcmp(gs_cache[i], name) == 0) return 0;
    if (gs_cache_count < GS_CACHE_MAX) {
        strncpy(gs_cache[gs_cache_count], name, 63);
        gs_cache[gs_cache_count][63] = 0;
        gs_cache_count++;
    }
    return 1;
}
static int gs_cache_has(const char *name)
{
    int i;
    for (i = 0; i < gs_cache_count; i++)
        if (strcmp(gs_cache[i], name) == 0) return 1;
    return 0;
}
static void gs_cache_remove(const char *name)
{
    int i;
    for (i = 0; i < gs_cache_count; i++)
        if (strcmp(gs_cache[i], name) == 0) {
            gs_cache_count--;
            memmove(&gs_cache[i], &gs_cache[i + 1],
                    (gs_cache_count - i) * sizeof(gs_cache[0]));
            return;
        }
}

/* Plausible user-space pointer check (same shape as the controller logger). */
static int gs_ptr_ok(uintptr_t p)
{
    return p > 0x100000UL && p < 0x10000000000UL;
}

/* Log the first call of each slot (per table), with the name string when a1
 * looks like one. Names are deduped across the whole stub. */
static int us_slot_seen[VT_SLOTS];
static int rs_slot_seen[VT_SLOTS];
static int ugc_slot_seen[VT_SLOTS];
static char gs_seen_names[32][64];
static int gs_seen_name_count;

static void gs_log_slot(int table, int slot, uintptr_t a0, uintptr_t a1)
{
    int *seen;
    const char *tag;
    if (table == 0) { seen = us_slot_seen; tag = "userstats"; }
    else if (table == 1) { seen = rs_slot_seen; tag = "remotestorage"; }
    else { seen = ugc_slot_seen; tag = "ugc"; }
    char buf[64];
    int n = 0;
    if (slot < 0 || slot >= VT_SLOTS || seen[slot]++) return;
    if (gs_ptr_ok(a1)) {
        const char *s = (const char *)a1;
        while (n < 63 && s[n] >= 0x20 && s[n] < 0x7f) { buf[n] = s[n]; n++; }
        buf[n] = 0;
    }
    if (n > 0) {
        int i, fresh = 1;
        for (i = 0; i < gs_seen_name_count; i++)
            if (strcmp(gs_seen_names[i], buf) == 0) { fresh = 0; break; }
        if (fresh && gs_seen_name_count < 32) {
            strncpy(gs_seen_names[gs_seen_name_count], buf, 63);
            gs_seen_names[gs_seen_name_count][63] = 0;
            gs_seen_name_count++;
        }
        fprintf(stderr, "SHIM steam: %s slot=%d name=%s\n", tag, slot, buf);
        return;
    }
    fprintf(stderr, "SHIM steam: %s slot=%d this=0x%lx a1=0x%lx\n",
            tag, slot, (unsigned long)a0, (unsigned long)a1);
}

/* --- ISteamUserStats slots (inferred layout; see the routing note above) --- */

/* Slot 0 RequestCurrentStats: always 0. The engine tolerates a failed request
 * today (verified: achievements UI opens and reports 0/0); answering 1 without
 * the UserStatsReceived_t callback the engine then waits for could change its
 * flow, so we keep the original offline behaviour. */
static uint64_t us_request_current(void *self)
{ (void)self; gs_log_slot(0, 0, 0, 0); return 0; }

/* Slots 1-6 (GetStat/SetStat int+float, avg-rate pair): log only, always the
 * zero-stub result. Stats live on the Steam server; there is no local or
 * Game Center store for them, and inventing values would change offline
 * behaviour. The slot log shows which stats a game actually touches. */
#define US_STAT_FN(n) \
static uint64_t us_stat_##n(void *self, uintptr_t a1, uintptr_t a2, uintptr_t a3) { \
    (void)self; (void)a2; (void)a3; gs_log_slot(0, n, (uintptr_t)self, a1); return 0; }
US_STAT_FN(1) US_STAT_FN(2) US_STAT_FN(3) US_STAT_FN(4) US_STAT_FN(5) US_STAT_FN(6)

/* Slot 7 GetAchievement(const char*, bool*): the bridge cannot query Game
 * Center per-achievement without loading the whole list, so it answers
 * "unknown" and we serve the local unlock cache. Bridge absent -> zero stub. */
static uint64_t us_get_achievement(void *self, const char *name, uint8_t *out)
{
    gs_log_slot(0, 7, (uintptr_t)self, (uintptr_t)name);
    int (*getfn)(const char *, int *) = gs_sym("ShimGS_GetAchievement");
    if (!getfn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name)) return 0;
    int achieved = 0;
    if (getfn(name, &achieved) != 0) {          /* bridge answered (not unknown) */
        if (out && gs_ptr_ok((uintptr_t)out)) *out = achieved ? 1 : 0;
        return 1;
    }
    if (out && gs_ptr_ok((uintptr_t)out)) *out = gs_cache_has(name) ? 1 : 0;
    return 1;
}

/* Slot 8 SetAchievement(const char*): cache + route to the bridge. */
static uint64_t us_set_achievement(void *self, const char *name)
{
    gs_log_slot(0, 8, (uintptr_t)self, (uintptr_t)name);
    int (*fn)(const char *) = gs_sym("ShimGS_ReportAchievement");
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name)) return 0;
    if (fn(name)) { gs_cache_add(name); return 1; }
    return 0;
}

/* Slot 9 ClearAchievement(const char*): local cache clear; Game Center itself
 * has no revoke API (the bridge logs that once). */
static uint64_t us_clear_achievement(void *self, const char *name)
{
    gs_log_slot(0, 9, (uintptr_t)self, (uintptr_t)name);
    int (*fn)(const char *) = gs_sym("ShimGS_ClearAchievement");
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name)) return 0;
    fn(name);
    gs_cache_remove(name);
    return 1;
}

/* Slot 10 IndicateAchievementProgress(const char*, uint32 cur, uint32 max). */
static uint64_t us_indicate_progress(void *self, const char *name,
                                     uint32_t cur, uint32_t max)
{
    gs_log_slot(0, 10, (uintptr_t)self, (uintptr_t)name);
    int (*fn)(const char *, unsigned, unsigned) = gs_sym("ShimGS_IndicateProgress");
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name)) return 0;
    return fn(name, cur, max) ? 1 : 0;
}

/* --- ISteamRemoteStorage slots (inferred layout; dormant for packages that
 * never request this interface). Every op routes to the cloud bridge; absent
 * bridge -> zero-stub result. */
static uint64_t rs_get_quota(void *self, uint32_t *out)
{
    gs_log_slot(1, 0, (uintptr_t)self, 0);
    const char *(*bfn)(void) = gs_sym("ShimGS_CloudBackend");
    if (!bfn) return (uint64_t)gs_missing_log();
    if (out && gs_ptr_ok((uintptr_t)out)) *out = 1048576; /* conservative cap */
    return 1;
}
static uint64_t rs_file_write(void *self, const char *name, const void *data, int32_t len)
{
    gs_log_slot(1, 1, (uintptr_t)self, (uintptr_t)name);
    int (*fn)(const char *, const void *, size_t) = gs_sym("ShimGS_CloudPut");
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name) || !data || len < 0) return 0;
    return fn(name, data, (size_t)len) ? 1 : 0;
}
static uint64_t rs_file_read(void *self, const char *name, void *buf, int32_t want)
{
    gs_log_slot(1, 2, (uintptr_t)self, (uintptr_t)name);
    int (*fn)(const char *, void *, size_t, size_t *) = gs_sym("ShimGS_CloudGet");
    size_t len = 0;
    int r;
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name) || !buf || want <= 0) return 0;
    r = fn(name, buf, (size_t)want, &len);
    return (uint64_t)(r == 1 || r == 2 ? (int32_t)len : 0);
}
static uint64_t rs_file_forget(void *self, const char *name)
{
    gs_log_slot(1, 3, (uintptr_t)self, (uintptr_t)name);
    int (*fn)(const char *) = gs_sym("ShimGS_CloudDel");
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name)) return 0;
    return fn(name) ? 1 : 0;
}
static uint64_t rs_file_delete(void *self, const char *name)
{
    gs_log_slot(1, 4, (uintptr_t)self, (uintptr_t)name);
    int (*fn)(const char *) = gs_sym("ShimGS_CloudDel");
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name)) return 0;
    return fn(name) ? 1 : 0;
}
static uint64_t rs_file_exists(void *self, const char *name)
{
    gs_log_slot(1, 5, (uintptr_t)self, (uintptr_t)name);
    int (*fn)(const char *) = gs_sym("ShimGS_CloudExists");
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name)) return 0;
    return fn(name) ? 1 : 0;
}
static uint64_t rs_get_file_size(void *self, const char *name)
{
    gs_log_slot(1, 6, (uintptr_t)self, (uintptr_t)name);
    long long (*fn)(const char *) = gs_sym("ShimGS_CloudSize");
    long long n;
    if (!fn) return (uint64_t)gs_missing_log();
    if (!name || !gs_ptr_ok((uintptr_t)name)) return 0;
    n = fn(name);
    return n > 0 ? (uint64_t)n : 0;
}
static uint64_t rs_cloud_enabled_account(void *self)
{
    gs_log_slot(1, 9, (uintptr_t)self, 0);
    const char *(*fn)(void) = gs_sym("ShimGS_CloudBackend");
    const char *b;
    if (!fn) return (uint64_t)gs_missing_log();
    b = fn();
    return (b && strcmp(b, "kvs") == 0) ? 1 : 0;
}
static uint64_t rs_cloud_enabled_app(void *self)
{
    gs_log_slot(1, 10, (uintptr_t)self, 0);
    const char *(*fn)(void) = gs_sym("ShimGS_CloudBackend");
    const char *b;
    if (!fn) return (uint64_t)gs_missing_log();
    b = fn();
    return (b && strcmp(b, "kvs") == 0) ? 1 : 0;
}

/* --- ISteamUGC slots (inferred v015 layout; see routing note above) ---
 *
 * The engine's child process requests STEAMUGC_INTERFACE_VERSION015 in the
 * wild (string verified inside the child process binary); the older stub only mapped
 * ...021 to the all-zero vt_default, so every workshop call returned 0 with no
 * logging and the DLC/"Extra Content" UI stayed empty. vt_ugc answers the
 * common queries with safe degradation: "no subscribed items, nothing to
 * download, no query results" - the same offline posture the zero stub had,
 * but now each answered slot logs once so a device run can confirm or correct
 * the inferred slot mapping. Slot indices are INFERRED from the Steamworks
 * v015 header declaration order (CreateQueryUGCRequest .. GetItemBanned);
 * every handler calls gs_log_slot(2, slot, ...) first, so the log line order
 * on device reveals the true mapping. Unknown slots keep the zero stub.
 * Pointer arguments are only written through when gs_ptr_ok() says they look
 * like plausible user-space pointers, so a bogus handle can never corrupt the
 * caller's memory.
 */
#define UGC_MAX_QUERY_ITEMS 256 /* conservative; GetQueryUGCResult bounds-checks */

static uint64_t ugc_create_query_request(void *self, uint64_t appid,
                                         uint64_t match_type)
{
    gs_log_slot(2, 0, (uintptr_t)self, appid);
    (void)match_type;
    return 0; /* no query handle: no results, engine shows an empty list */
}
static uint64_t ugc_get_query_ugc_result(void *self, uint64_t handle,
                                         uint64_t index, void *result)
{
    gs_log_slot(2, 1, (uintptr_t)self, handle);
    (void)index;
    (void)result;
    return 0; /* query handle is always 0 (CreateQueryUGCRequest) */
}
static uint64_t ugc_release_query_ugc_request(void *self, uint64_t handle)
{
    gs_log_slot(2, 2, (uintptr_t)self, handle);
    return 0;
}
static uint64_t ugc_get_query_ugc_num_items(void *self, uint64_t handle)
{
    gs_log_slot(2, 3, (uintptr_t)self, handle);
    return 0; /* no query results */
}
static uint64_t ugc_get_query_ugc_preview_name(void *self, uint64_t handle,
                                               uint64_t index, char *dest,
                                               uint64_t dest_max)
{
    gs_log_slot(2, 4, (uintptr_t)self, handle);
    (void)index;
    if (dest && gs_ptr_ok((uintptr_t)dest) && dest_max > 0)
        dest[0] = 0;
    return 0;
}
static uint64_t ugc_get_query_ugc_short_description(void *self, uint64_t handle,
                                                    uint64_t index, char *dest,
                                                    uint64_t dest_max)
{
    gs_log_slot(2, 5, (uintptr_t)self, handle);
    (void)index;
    if (dest && gs_ptr_ok((uintptr_t)dest) && dest_max > 0)
        dest[0] = 0;
    return 0;
}
static uint64_t ugc_get_num_subscribed_items(void *self)
{
    gs_log_slot(2, 6, (uintptr_t)self, 0);
    return 0; /* nothing subscribed offline */
}
static uint64_t ugc_get_subscribed_items(void *self, uint64_t *items,
                                         uint64_t max_items)
{
    uint64_t i;
    gs_log_slot(2, 7, (uintptr_t)self, 0);
    if (items && gs_ptr_ok((uintptr_t)items))
        for (i = 0; i < max_items && i < UGC_MAX_QUERY_ITEMS; i++)
            items[i] = 0;
    return 0; /* zero items returned */
}
static uint64_t ugc_get_item_state(void *self, uint64_t item)
{
    gs_log_slot(2, 8, (uintptr_t)self, item);
    return 0; /* k EWorkshopItemStateNone: not installed / unknown */
}
static uint64_t ugc_get_item_install_info(void *self, uint64_t item,
                                          uint64_t *size_on_disk,
                                          char *folder, uint64_t folder_max)
{
    gs_log_slot(2, 9, (uintptr_t)self, item);
    if (size_on_disk && gs_ptr_ok((uintptr_t)size_on_disk))
        *size_on_disk = 0;
    if (folder && gs_ptr_ok((uintptr_t)folder) && folder_max > 0)
        folder[0] = 0;
    return 0; /* false: nothing installed */
}
static uint64_t ugc_get_item_download_info(void *self, uint64_t item,
                                           uint64_t *bytes_downloaded,
                                           uint64_t *bytes_total,
                                           uint64_t *downloaded)
{
    gs_log_slot(2, 10, (uintptr_t)self, item);
    if (bytes_downloaded && gs_ptr_ok((uintptr_t)bytes_downloaded))
        *bytes_downloaded = 0;
    if (bytes_total && gs_ptr_ok((uintptr_t)bytes_total))
        *bytes_total = 0;
    if (downloaded && gs_ptr_ok((uintptr_t)downloaded))
        *downloaded = 0;
    return 0; /* false: nothing downloading */
}
static uint64_t ugc_get_item_tags(void *self, uint64_t item, char *dest,
                                  uint64_t dest_max)
{
    gs_log_slot(2, 11, (uintptr_t)self, item);
    if (dest && gs_ptr_ok((uintptr_t)dest) && dest_max > 0)
        dest[0] = 0;
    return 0;
}
static uint64_t ugc_get_item_title(void *self, uint64_t item, char *dest,
                                   uint64_t dest_max)
{
    gs_log_slot(2, 12, (uintptr_t)self, item);
    if (dest && gs_ptr_ok((uintptr_t)dest) && dest_max > 0)
        dest[0] = 0;
    return 0; /* no title */
}
static uint64_t ugc_get_item_metadata(void *self, uint64_t item, void *metadata)
{
    gs_log_slot(2, 13, (uintptr_t)self, item);
    (void)metadata;
    return 0;
}
static uint64_t ugc_get_item_url(void *self, uint64_t item, char *dest,
                                 uint64_t dest_max)
{
    gs_log_slot(2, 14, (uintptr_t)self, item);
    if (dest && gs_ptr_ok((uintptr_t)dest) && dest_max > 0)
        dest[0] = 0;
    return 0;
}
static uint64_t ugc_get_item_owner_steam_id(void *self, uint64_t item)
{
    gs_log_slot(2, 15, (uintptr_t)self, item);
    return 0;
}
static uint64_t ugc_get_item_time_created(void *self, uint64_t item)
{
    gs_log_slot(2, 16, (uintptr_t)self, item);
    return 0;
}
static uint64_t ugc_get_item_time_updated(void *self, uint64_t item)
{
    gs_log_slot(2, 17, (uintptr_t)self, item);
    return 0;
}
static uint64_t ugc_get_item_time_added_to_user_files(void *self, uint64_t item)
{
    gs_log_slot(2, 18, (uintptr_t)self, item);
    return 0;
}
static uint64_t ugc_get_item_voting_status(void *self, uint64_t item)
{
    gs_log_slot(2, 19, (uintptr_t)self, item);
    return 0; /* no vote data */
}
static uint64_t ugc_get_item_update_progress(void *self, uint64_t item)
{
    gs_log_slot(2, 20, (uintptr_t)self, item);
    return 0; /* k_EItemUpdateProgress_INVALID */
}
static uint64_t ugc_subscribe_item(void *self, uint64_t item)
{
    gs_log_slot(2, 21, (uintptr_t)self, item);
    return 0; /* cannot subscribe offline; no callback fires */
}
static uint64_t ugc_unsubscribe_item(void *self, uint64_t item)
{
    gs_log_slot(2, 22, (uintptr_t)self, item);
    return 0;
}
static uint64_t ugc_set_user_item_vote(void *self, uint64_t item, uint64_t vote)
{
    gs_log_slot(2, 23, (uintptr_t)self, item);
    (void)vote;
    return 0;
}
static uint64_t ugc_get_user_item_vote(void *self, uint64_t item,
                                       uint64_t *vote)
{
    gs_log_slot(2, 24, (uintptr_t)self, item);
    if (vote && gs_ptr_ok((uintptr_t)vote))
        *vote = 0;
    return 0; /* false: no vote recorded */
}
static uint64_t ugc_download_item(void *self, uint64_t item,
                                  uint64_t high_priority)
{
    gs_log_slot(2, 25, (uintptr_t)self, item);
    (void)high_priority;
    return 0; /* false: no download possible offline */
}

/* Non-const vtables, filled by the constructor below. */
static uintptr_t vt_default[VT_SLOTS];
static uintptr_t vt_user[VT_SLOTS];
static uintptr_t vt_friends[VT_SLOTS];
static uintptr_t vt_utils[VT_SLOTS];
static uintptr_t vt_apps[VT_SLOTS];
static uintptr_t vt_input[VT_SLOTS];
static uintptr_t vt_userstats[VT_SLOTS];
static uintptr_t vt_remotestorage[VT_SLOTS];
static uintptr_t vt_ugc[VT_SLOTS];

__attribute__((constructor))
static void steam_stub_init(void)
{
    int i;
    for (i = 0; i < VT_SLOTS; i++) {
        vt_default[i] = (uintptr_t)zero_stub;
        vt_user[i] = (uintptr_t)zero_stub;
        vt_friends[i] = (uintptr_t)zero_stub;
        vt_utils[i] = (uintptr_t)zero_stub;
        vt_apps[i] = (uintptr_t)zero_stub;
        vt_input[i] = (uintptr_t)zero_stub;
        vt_userstats[i] = (uintptr_t)zero_stub;
        vt_remotestorage[i] = (uintptr_t)zero_stub;
        vt_ugc[i] = (uintptr_t)zero_stub;
    }
    /* SteamUser023: 1=BLoggedOn, 2=GetSteamID, 3=GetPlayerSteamLevel */
    vt_user[1] = (uintptr_t)user_blogged_on;
    vt_user[2] = (uintptr_t)user_get_steam_id;
    vt_user[3] = (uintptr_t)user_get_steam_level;
    /* SteamFriends018: 0=GetPersonaName, 1=GetPersonaState */
    vt_friends[0] = (uintptr_t)friends_persona_name;
    vt_friends[1] = (uintptr_t)friends_persona_state;
    /* SteamUtils010: 9=GetAppID, 17=IsOverlayEnabled, 23=GetSteamUILanguage */
    vt_utils[9] = (uintptr_t)utils_app_id;
    vt_utils[17] = (uintptr_t)utils_overlay_disabled;
    vt_utils[23] = (uintptr_t)utils_ui_language;
    /* STEAMAPPS_INTERFACE_VERSION008: 4=GetCurrentGameLanguage, 6=BIsSubscribedApp */
    vt_apps[4] = (uintptr_t)apps_game_language;
    vt_apps[0] = (uintptr_t)apps_bis_subscribed;
    vt_apps[5] = (uintptr_t)apps_languages;
    vt_apps[6] = (uintptr_t)apps_is_subscribed;
    /* SteamInput006 string/glyph methods return paths/names, never NULL. */
    vt_input[19] = (uintptr_t)input_string_handle; /* GetStringForDigitalActionName */
    vt_input[23] = (uintptr_t)input_glyph_png;     /* GetGlyphPNGForActionOrigin */
    vt_input[24] = (uintptr_t)input_glyph_svg;     /* GetGlyphSVGForActionOrigin */
    vt_input[26] = (uintptr_t)input_string_action; /* GetStringForActionOrigin */
    vt_input[27] = (uintptr_t)input_string_handle; /* GetStringForAnalogActionName */
    vt_input[40] = (uintptr_t)input_string_action; /* GetStringForXboxOrigin */
    vt_input[41] = (uintptr_t)input_string_action; /* GetGlyphForXboxOrigin */
    vt_input[25] = (uintptr_t)input_string_action; /* GetGlyphForActionOrigin_Legacy */
    vt_input[0] = (uintptr_t)input_si_ret1;        /* Init */
    vt_input[1] = (uintptr_t)input_si_ret1;        /* Shutdown */
    vt_input[2] = (uintptr_t)input_si_ret1;        /* SetInputActionManifestFilePath */
    vt_input[6] = (uintptr_t)input_si_connected;   /* GetConnectedControllers */
    vt_input[9] = (uintptr_t)input_si_ret100;      /* GetActionSetHandle */
    vt_input[11] = (uintptr_t)input_si_ret100;     /* GetCurrentActionSet */
    vt_input[16] = (uintptr_t)input_si_handle;     /* GetDigitalActionHandle */
    vt_input[20] = (uintptr_t)input_si_handle;     /* GetAnalogActionHandle */
    {
        int c;
        for (c = 0; c < 32; c++) vt_ctrl[c] = (uintptr_t)zero_stub;
        vt_ctrl[0] = (uintptr_t)ctrl_fn_0; vt_ctrl[1] = (uintptr_t)ctrl_fn_1; vt_ctrl[2] = (uintptr_t)ctrl_fn_2;
        vt_ctrl[3] = (uintptr_t)ctrl_fn_3; vt_ctrl[4] = (uintptr_t)ctrl_fn_4; vt_ctrl[5] = (uintptr_t)ctrl_fn_5;
        vt_ctrl[6] = (uintptr_t)ctrl_fn_6; vt_ctrl[7] = (uintptr_t)ctrl_fn_7; vt_ctrl[8] = (uintptr_t)ctrl_fn_8;
        vt_ctrl[9] = (uintptr_t)ctrl_fn_9; vt_ctrl[10] = (uintptr_t)ctrl_fn_10; vt_ctrl[11] = (uintptr_t)ctrl_fn_11;
        vt_ctrl[12] = (uintptr_t)ctrl_fn_12; vt_ctrl[13] = (uintptr_t)ctrl_fn_13; vt_ctrl[14] = (uintptr_t)ctrl_fn_14;
        vt_ctrl[15] = (uintptr_t)ctrl_fn_15; vt_ctrl[16] = (uintptr_t)ctrl_fn_16; vt_ctrl[17] = (uintptr_t)ctrl_fn_17;
        vt_ctrl[18] = (uintptr_t)ctrl_fn_18; vt_ctrl[19] = (uintptr_t)ctrl_fn_19; vt_ctrl[20] = (uintptr_t)ctrl_fn_20;
        vt_ctrl[21] = (uintptr_t)ctrl_fn_21; vt_ctrl[22] = (uintptr_t)ctrl_fn_22; vt_ctrl[23] = (uintptr_t)ctrl_fn_23;
        vt_ctrl[24] = (uintptr_t)ctrl_fn_24; vt_ctrl[25] = (uintptr_t)ctrl_fn_25; vt_ctrl[26] = (uintptr_t)ctrl_fn_26;
        vt_ctrl[27] = (uintptr_t)ctrl_fn_27; vt_ctrl[28] = (uintptr_t)ctrl_fn_28; vt_ctrl[29] = (uintptr_t)ctrl_fn_29;
        vt_ctrl[30] = (uintptr_t)ctrl_fn_30; vt_ctrl[31] = (uintptr_t)ctrl_fn_31;
        vt_ctrl[32] = (uintptr_t)ctrl_fn_32; vt_ctrl[33] = (uintptr_t)ctrl_fn_33;
    }
    /* ISteamUserStats (inferred v013 layout - see the routing note above; every
     * call is logged so device runs can confirm/correct the slot mapping). */
    vt_userstats[0] = (uintptr_t)us_request_current;
    vt_userstats[1] = (uintptr_t)us_stat_1;
    vt_userstats[2] = (uintptr_t)us_stat_2;
    vt_userstats[3] = (uintptr_t)us_stat_3;
    vt_userstats[4] = (uintptr_t)us_stat_4;
    vt_userstats[5] = (uintptr_t)us_stat_5;
    vt_userstats[6] = (uintptr_t)us_stat_6;
    vt_userstats[7] = (uintptr_t)us_get_achievement;
    vt_userstats[8] = (uintptr_t)us_set_achievement;
    vt_userstats[9] = (uintptr_t)us_clear_achievement;
    vt_userstats[10] = (uintptr_t)us_indicate_progress;
    /* ISteamRemoteStorage (inferred v001 layout; dormant unless a package
     * requests the interface). */
    vt_remotestorage[0] = (uintptr_t)rs_get_quota;
    vt_remotestorage[1] = (uintptr_t)rs_file_write;
    vt_remotestorage[2] = (uintptr_t)rs_file_read;
    vt_remotestorage[3] = (uintptr_t)rs_file_forget;
    vt_remotestorage[4] = (uintptr_t)rs_file_delete;
    vt_remotestorage[5] = (uintptr_t)rs_file_exists;
    vt_remotestorage[6] = (uintptr_t)rs_get_file_size;
    vt_remotestorage[9] = (uintptr_t)rs_cloud_enabled_account;
    vt_remotestorage[10] = (uintptr_t)rs_cloud_enabled_app;
    /* ISteamUGC (inferred v015 layout; every slot logs so device runs can
     * confirm/correct the mapping). 015 is the version the engine actually
     * requests; 021 is mapped to the same table for newer builds. */
    vt_ugc[0] = (uintptr_t)ugc_create_query_request;
    vt_ugc[1] = (uintptr_t)ugc_get_query_ugc_result;
    vt_ugc[2] = (uintptr_t)ugc_release_query_ugc_request;
    vt_ugc[3] = (uintptr_t)ugc_get_query_ugc_num_items;
    vt_ugc[4] = (uintptr_t)ugc_get_query_ugc_preview_name;
    vt_ugc[5] = (uintptr_t)ugc_get_query_ugc_short_description;
    vt_ugc[6] = (uintptr_t)ugc_get_num_subscribed_items;
    vt_ugc[7] = (uintptr_t)ugc_get_subscribed_items;
    vt_ugc[8] = (uintptr_t)ugc_get_item_state;
    vt_ugc[9] = (uintptr_t)ugc_get_item_install_info;
    vt_ugc[10] = (uintptr_t)ugc_get_item_download_info;
    vt_ugc[11] = (uintptr_t)ugc_get_item_tags;
    vt_ugc[12] = (uintptr_t)ugc_get_item_title;
    vt_ugc[13] = (uintptr_t)ugc_get_item_metadata;
    vt_ugc[14] = (uintptr_t)ugc_get_item_url;
    vt_ugc[15] = (uintptr_t)ugc_get_item_owner_steam_id;
    vt_ugc[16] = (uintptr_t)ugc_get_item_time_created;
    vt_ugc[17] = (uintptr_t)ugc_get_item_time_updated;
    vt_ugc[18] = (uintptr_t)ugc_get_item_time_added_to_user_files;
    vt_ugc[19] = (uintptr_t)ugc_get_item_voting_status;
    vt_ugc[20] = (uintptr_t)ugc_get_item_update_progress;
    vt_ugc[21] = (uintptr_t)ugc_subscribe_item;
    vt_ugc[22] = (uintptr_t)ugc_unsubscribe_item;
    vt_ugc[23] = (uintptr_t)ugc_set_user_item_vote;
    vt_ugc[24] = (uintptr_t)ugc_get_user_item_vote;
    vt_ugc[25] = (uintptr_t)ugc_download_item;
    fprintf(stderr, "SHIM steam: stub loaded (offline)\n");
}

/* Known interface versions -> vtable. Versions not listed here (and any
 * unknown version string) get the all-zero default vtable. */
struct steam_iface {
    const char *version;
    uintptr_t *vt;
};

static const struct steam_iface steam_ifaces[] = {
    { "SteamUser023", vt_user },
    { "SteamFriends018", vt_friends },
    { "SteamFriends017", vt_friends },
    { "SteamUtils010", vt_utils },
    { "STEAMAPPS_INTERFACE_VERSION008", vt_apps },
    /* The engine in the wild requests 015 (string verified in the child
     * process binary); 021 is mapped for newer builds. Both share vt_ugc. */
    { "STEAMUGC_INTERFACE_VERSION015", vt_ugc },
    { "STEAMUGC_INTERFACE_VERSION021", vt_ugc },
    { "SteamInput006", vt_input },
    { "SteamController008", vt_ctrl },
    /* The engine in the wild requests 012 (string verified in the game binary);
     * 013 is mapped for newer builds. Both share vt_userstats. */
    { "STEAMUSERSTATS_INTERFACE_VERSION012", vt_userstats },
    { "STEAMUSERSTATS_INTERFACE_VERSION013", vt_userstats },
    { "STEAMREMOTESTORAGE_INTERFACE_VERSION001", vt_remotestorage },
};

/* Log each version string at most once (no console spam). */
static char logged_versions[16][64];
static int n_logged_versions;

static int version_fresh(const char *v)
{
    int i;
    for (i = 0; i < n_logged_versions; i++) {
        if (strcmp(logged_versions[i], v) == 0)
            return 0;
    }
    if (n_logged_versions < 16) {
        strncpy(logged_versions[n_logged_versions], v, 63);
        logged_versions[n_logged_versions][63] = 0;
        n_logged_versions++;
    }
    return 1;
}

/* Fake interface object: word 0 is the vtable pointer, the rest zeroed so
 * any field the game reads comes back NULL/0. */
static void *make_iface(uintptr_t *vt)
{
    void **obj = calloc(1, 64 * sizeof(void *));
    if (!obj)
        return NULL;
    obj[0] = (void *)vt;
    return obj;
}

/* ---- the 11 exported symbols ---- */

int SteamAPI_RestartAppIfNecessary(uint32_t appid)
{
    static int logged;
    if (!logged++)
        fprintf(stderr, "SHIM steam: bypass restart (appid %u)\n", appid);
    return 0; /* 0 = do not restart under Steam */
}

int SteamInternal_SteamAPI_Init(const char *version, void *errMsg)
{
    (void)version;
    (void)errMsg;
    static int logged;
    if (!logged++)
        fprintf(stderr, "SHIM steam: init ok (offline)\n");
    return 0; /* SDK convention: 0 = success (game does cmp w0,#0) */
}


/* ---- SteamAPI_Init + GameServer entry points ----
 * The game binary imports these from libsteam_api; a dylib missing any of
 * them fails dyld binding at launch. */
int SteamAPI_Init(void)
{
    return SteamInternal_SteamAPI_Init("SteamAPI_017", NULL) == 0 ? 1 : 0;
}
int SteamGameServer_GetHSteamUser(void) { return 0; }
void SteamGameServer_RunCallbacks(void) { }
void SteamGameServer_Shutdown(void) { }
int SteamInternal_GameServer_Init(void) { return 0; }
void *SteamInternal_FindOrCreateGameServerInterface(void *ctx, const char *v, const char *d, void *e)
{
    (void)ctx; (void)v; (void)d; (void)e;
    return make_iface(vt_default);
}

/* ---- SteamInternal_ContextInit ----
 *
 * The real libsteam_api lays out every global ContextInitData as:
 *   p[0x00] = initialiser function pointer (lives in the game binary)
 *   p[0x08] = state qword
 *   p[0x10] = context slot; the initialiser stores the interface here
 * and _SteamInternal_ContextInit runs the initialiser at most once, then
 * returns p+0x10. The game's initialiser does
 *   *context = SteamInternal_FindOrCreateUserInterface(
 *                 SteamAPI_GetHSteamUser(), "SteamInput006");
 * and the game dereferences *context right after SetupMetaprogression-
 * Services, so a stub that only returned p+0x10 left *context NULL and
 * crashed (EXC_BAD_ACCESS at 0x0 on the AppHost thread).
 *
 * Concurrency choices:
 * - One global mutex, recursive, created lazily with pthread_once. The
 *   initialiser runs while holding it, which cannot deadlock here: the
 *   mutex is recursive (a same-thread re-entry cannot self-deadlock), and
 *   the only callbacks an initialiser makes are into this dylib's
 *   SteamAPI_GetHSteamUser / SteamInternal_FindOrCreateUserInterface,
 *   neither of which takes this mutex. A same-thread re-entry landing
 *   here while its own initialiser is running sees state RUNNING and
 *   returns the context as-is instead of recursing or blocking (the real
 *   library deadlocks in that case). Another thread simply blocks on the
 *   mutex until the first initialisation finishes - serialisation, not
 *   deadlock (one lock, no lock-order cycle).
 * - Every state read/write happens under the mutex, so no lock-free fast
 *   path needs acquire/release fencing; ContextInit runs a handful of
 *   times per launch, so an uncontended mutex costs nothing.
 * - Per-context state lives in this shim's own slot table and is never
 *   keyed off the game's initial state-qword value (unknown to us), so a
 *   surprise value there can never make us skip the initialiser. The
 *   state qword is still marked with a done sentinel afterwards,
 *   mirroring the real library for debuggability.
 *
 * NULL handling (conservative, no call through a null pointer):
 * - p == NULL: return NULL. There is no context to point at; the real
 *   library would crash dereferencing [NULL+8], so this is strictly
 *   safer. Purely defensive - adrp/add codegen always passes a valid
 *   address.
 * - p[0] == NULL: log once and still return p+0x10 (the real contract
 *   for a valid p). *context stays NULL as the data itself dictates;
 *   inventing an interface here would be out of scope.
 */
#define STEAM_CTX_SLOTS 32
#define STEAM_CTX_QWORD_DONE 0xFFFFFFFFFFFFFFFFULL

enum { STEAM_CTX_NEW = 0, STEAM_CTX_RUNNING = 1, STEAM_CTX_DONE = 2 };

struct steam_ctx_slot {
    void *p;
    int state;
};
static struct steam_ctx_slot steam_ctx_slots[STEAM_CTX_SLOTS];
static int steam_ctx_nslots;

static pthread_once_t steam_ctx_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t steam_ctx_mutex;

static void steam_ctx_mutex_create(void)
{
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&steam_ctx_mutex, &attr);
    pthread_mutexattr_destroy(&attr);
}

void *SteamInternal_ContextInit(void *p)
{
    void *context;
    void (*initializer)(void *);
    struct steam_ctx_slot *slot = NULL;
    int i;

    if (!p)
        return NULL; /* defensive only; see NULL handling above */

    context = (char *)p + 0x10;
    initializer = *(void (**)(void *))p; /* function pointer at p[0] */

    pthread_once(&steam_ctx_once, steam_ctx_mutex_create);
    pthread_mutex_lock(&steam_ctx_mutex);

    for (i = 0; i < steam_ctx_nslots; i++) {
        if (steam_ctx_slots[i].p == p) {
            slot = &steam_ctx_slots[i];
            break;
        }
    }
    if (!slot && steam_ctx_nslots < STEAM_CTX_SLOTS) {
        slot = &steam_ctx_slots[steam_ctx_nslots];
        steam_ctx_nslots++;
        slot->p = p;
        slot->state = STEAM_CTX_NEW;
    }

    if (slot && slot->state == STEAM_CTX_DONE) {
        /* already initialised by an earlier call; nothing to do */
    } else if (slot && slot->state == STEAM_CTX_RUNNING) {
        /* Same-thread re-entry while our own initialiser is running (the
         * mutex is recursive, so only we can be here). Hand back the
         * context as-is; *context may still be NULL until the initialiser
         * finishes. The real library deadlocks in this case. */
    } else {
        static int logged_no_init, logged_overflow;
        if (slot) {
            slot->state = STEAM_CTX_RUNNING;
        } else if (!logged_overflow++) {
            fprintf(stderr, "SHIM steam: ContextInit slot table full; "
                    "re-initialising %p on every call\n", p);
        }
        if (initializer) {
            /* x0 = p+0x10 on arm64; runs exactly once per p */
            initializer(context);
        } else if (!logged_no_init++) {
            fprintf(stderr, "SHIM steam: ContextInit %p has no initialiser; "
                    "context left NULL\n", p);
        }
        if (slot)
            slot->state = STEAM_CTX_DONE;
        /* Mirror the real library: mark the structure's own state qword. */
        *(uint64_t *)((char *)p + 8) = STEAM_CTX_QWORD_DONE;
    }

    pthread_mutex_unlock(&steam_ctx_mutex);
    return context;
}

int SteamAPI_GetHSteamUser(void)
{
    return 1; /* pretend a user handle exists, matching BLoggedOn = 1 */
}

void *SteamInternal_FindOrCreateUserInterface(int hSteamUser, const char *version)
{
    size_t i;
    (void)hSteamUser;
    if (!version)
        version = "";
    for (i = 0; i < sizeof(steam_ifaces) / sizeof(steam_ifaces[0]); i++) {
        if (strcmp(version, steam_ifaces[i].version) == 0) {
            if (version_fresh(version))
                fprintf(stderr, "SHIM steam: interface %s\n", version);
            return make_iface(steam_ifaces[i].vt);
        }
    }
    if (version_fresh(version))
        fprintf(stderr, "SHIM steam: interface %s (unknown, generic zero vtable)\n", version);
    return make_iface(vt_default);
}

void SteamAPI_RegisterCallback(void *cb, int id)
{
    (void)cb;
    (void)id;
}

void SteamAPI_UnregisterCallback(void *cb)
{
    (void)cb;
}

void SteamAPI_RegisterCallResult(void *cb, uint64_t call)
{
    (void)cb;
    (void)call;
}

void SteamAPI_UnregisterCallResult(void *cb, uint64_t call)
{
    (void)cb;
    (void)call;
}

void SteamAPI_RunCallbacks(void)
{
}

void SteamAPI_Shutdown(void)
{
    static int logged;
    if (!logged++)
        fprintf(stderr, "SHIM steam: shutdown\n");
}
