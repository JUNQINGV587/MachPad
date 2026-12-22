/*
 * steam_api_stub.c - minimal offline Steam API shim for games the user owns.
 *
 * Installed over the bundled Contents/MacOS/libsteam_api.dylib by
 * convert_app.py --steam-stub so the game gets past its Steam check without a
 * Steam client. Exports exactly the 11 symbols CivilizationVII (and friends)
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
static const char *apps_game_language(void *self) { (void)self; return "english"; }
static uint64_t apps_is_subscribed(void *self) { (void)self; return 1; }

/* Non-const vtables, filled by the constructor below. */
static uintptr_t vt_default[VT_SLOTS];
static uintptr_t vt_user[VT_SLOTS];
static uintptr_t vt_friends[VT_SLOTS];
static uintptr_t vt_utils[VT_SLOTS];
static uintptr_t vt_apps[VT_SLOTS];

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
    vt_apps[6] = (uintptr_t)apps_is_subscribed;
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
    { "SteamUtils010", vt_utils },
    { "STEAMAPPS_INTERFACE_VERSION008", vt_apps },
    { "STEAMUGC_INTERFACE_VERSION021", vt_default },
    { "SteamInput006", vt_default },
    { "SteamController008", vt_default },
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

void *SteamInternal_ContextInit(void *p)
{
    /* The real implementation returns (char *)p + 0x10 and leaves the qword
     * there 0; callers that find a NULL interface skip Steam features. Do not
     * call anything through p and do not initialise the structure. */
    return (char *)p + 0x10;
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
