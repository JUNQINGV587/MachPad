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

/* Non-const vtables, filled by the constructor below. */
static uintptr_t vt_default[VT_SLOTS];
static uintptr_t vt_user[VT_SLOTS];
static uintptr_t vt_friends[VT_SLOTS];
static uintptr_t vt_utils[VT_SLOTS];
static uintptr_t vt_apps[VT_SLOTS];
static uintptr_t vt_input[VT_SLOTS];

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
    { "STEAMUGC_INTERFACE_VERSION021", vt_default },
    { "SteamInput006", vt_input },
    { "SteamController008", vt_ctrl },
    { "STEAMUSERSTATS_INTERFACE_VERSION013", vt_default },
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
