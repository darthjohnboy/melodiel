/*
 * _MelodielHelper.cpp — Melodiel engine-music sentinel (Windower Lua C module)
 *
 * PROBLEM THIS SOLVES:
 *   FFXI cutscene scores can be started by CLIENT-SIDE event scripts with
 *   zero network traffic. No packet-based addon can see them, which made
 *   Melodiel's covers overlap scored cutscenes. The client streams every
 *   track from a .bgw file under .../win/music/... — this module watches
 *   those file opens and reports each one to the Melodiel addon through
 *   a signal file:
 *
 *       <Windower>\addons\melodiel\engine_music.signal
 *       format:  "<counter> <music_id> <tickcount>\n"
 *
 * WINDOWER LOADING:
 *   This is a Lua 5.1 C module, not a Windower plugin. Windower 4 plugins
 *   are closed-source with no public SDK, so MelodielHelper ships the way
 *   XIPivot ships its native half: the Lua addon does require('_MelodielHelper')
 *   and Windower loads libs/_MelodielHelper.dll into the game process. The DLL
 *   installs its hooks when luaopen runs and removes them when the addon
 *   unloads (DllMain detach).
 *
 *   32-bit only: FFXI is a 32-bit process. Build with i686-w64-mingw32-g++.
 *
 * HOOKS (MinHook; the logic ports the original ZMHelper v1.1):
 *   Inline hooks on fopen_s / _fsopen / fopen in every loaded CRT flavor
 *   plus kernel32 CreateFileA. When the game opens a .bgw under a \music\
 *   path the hook writes the signal file. Hooks never modify paths or
 *   results. MinHook handles the trampoline and thread-safe patching.
 *
 *   MinHook is vendored in minhook/ under its MIT license (LICENSE.txt).
 *   Detours was the original hooking library but is MSVC-only and does
 *   not compile under MinGW; MinHook is the portable replacement.
 *
 * SAFE COEXISTENCE: hooking libraries chain multiple hooks on the same
 * function (XIPivot + MelodielHelper). MelodielHelper never modifies paths or results.
 *
 * LUA API:
 *   None. This module intentionally calls NO Lua functions and links
 *   against NO Lua library, so it loads in any Lua 5.1 host (Windower's
 *   LuaCore) without an import library. luaopen just installs the hooks
 *   and returns 0 (require then yields true). The addon learns the hook
 *   state by polling the signal file, whose path it already knows
 *   (<addon folder>\engine_music.signal).
 *
 * Build (MinGW cross-compile from Linux, 32-bit):
 *   i686-w64-mingw32-g++ -O2 -shared -o _MelodielHelper.dll _MelodielHelper.cpp \
 *       minhook/src/hook.c minhook/src/buffer.c minhook/src/trampoline.c \
 *       minhook/src/hde/hde32.c \
 *       -Iminhook/include -Iminhook/src -DWIN32 -D_WINDOWS -static-libgcc -static-libstdc++
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <cctype>
#include <cstdint>
#include <cstdarg>
#include <cstdio>
#include <cstring>

#include "MinHook.h"

/* No Lua headers and no Lua library: luaopen is declared against an
 * opaque lua_State so the module links with zero Lua imports. */

/* ------------------------------------------------------------------ */
/* signal state                                                        */
/* ------------------------------------------------------------------ */

static CRITICAL_SECTION g_lock;
static bool             g_lockInit = false;
static char             g_signalPath[MAX_PATH] = { 0 };
static volatile LONG    g_counter = 0;
static bool             g_hooked = false;
static HMODULE          g_self = nullptr;

/* kernel32's real CreateFileA — resolved via GetProcAddress, also used to
 * write the signal file so our writes never re-enter any hook chain. */
typedef HANDLE(WINAPI* pFnCreateFileA)(LPCSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, DWORD, DWORD, HANDLE);
static pFnCreateFileA g_realCreateFileA = nullptr;

/* ------------------------------------------------------------------ */
/* music path matching                                                 */
/* ------------------------------------------------------------------ */

/*
 * Returns:
 *   >= 0 : music id parsed from the basename digits (musicNNN.bgw -> NNN)
 *   -2   : a .bgw under a music dir with no parseable number (still music)
 *   -1   : not a music file — ignore
 */
static int music_id_from_path(const char* p)
{
    if (p == nullptr)
        return -1;

    const size_t len = strlen(p);
    if (len < 5)
        return -1;

    const char* ext = p + len - 4;
    if (_stricmp(ext, ".bgw") != 0)
        return -1;

    if (strstr(p, "\\music\\") == nullptr && strstr(p, "/music/") == nullptr)
        return -1;

    int id = 0, mul = 1, digits = 0;
    for (const char* c = ext - 1; c >= p && isdigit(static_cast<unsigned char>(*c)); --c)
    {
        id += (*c - '0') * mul;
        mul *= 10;
        if (++digits >= 6)
            break;
    }
    return (digits > 0) ? id : -2;
}

static void write_signal(int musicId)
{
    if (g_signalPath[0] == '\0' || !g_lockInit || g_realCreateFileA == nullptr)
        return;

    EnterCriticalSection(&g_lock);

    const LONG n = InterlockedIncrement(&g_counter);

    HANDLE h = g_realCreateFileA(g_signalPath, GENERIC_WRITE, FILE_SHARE_READ,
                                 nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h != INVALID_HANDLE_VALUE)
    {
        char buf[64];
        const int blen = _snprintf_s(buf, sizeof(buf), _TRUNCATE,
                                     "%ld %d %lu\n", n, musicId,
                                     static_cast<unsigned long>(GetTickCount()));
        if (blen > 0)
        {
            DWORD written = 0;
            WriteFile(h, buf, static_cast<DWORD>(blen), &written, nullptr);
        }
        CloseHandle(h);
    }

    LeaveCriticalSection(&g_lock);
}

/* ------------------------------------------------------------------ */
/* hook slots — one detour + original per hooked address               */
/* ------------------------------------------------------------------ */

typedef errno_t(__cdecl* pFnFOpenS)(FILE**, const char*, const char*);
typedef FILE*(__cdecl* pFnFOpen)(const char*, const char*);
typedef FILE*(__cdecl* pFnFsOpen)(const char*, const char*, int);

#define MAX_SLOTS 4

static pFnFOpenS g_fopen_s_real[MAX_SLOTS] = { 0 };
static pFnFOpen  g_fopen_real[MAX_SLOTS]   = { 0 };
static pFnFsOpen g_fsopen_real[MAX_SLOTS]  = { 0 };
static int g_fopen_s_count = 0, g_fopen_count = 0, g_fsopen_count = 0;

/* fopen_s detours */
#define DEF_FOPEN_S(i)                                                              \
    static errno_t __cdecl dFOpenS##i(FILE** f, const char* path, const char* mode) \
    {                                                                               \
        const int id = music_id_from_path(path);                                    \
        const errno_t r = g_fopen_s_real[i](f, path, mode);                         \
        if (id != -1 && r == 0 && f != nullptr && *f != nullptr)                    \
            write_signal(id);                                                       \
        return r;                                                                   \
    }
DEF_FOPEN_S(0) DEF_FOPEN_S(1) DEF_FOPEN_S(2) DEF_FOPEN_S(3)
static const LPVOID g_fopen_s_detours[MAX_SLOTS] = { (LPVOID)dFOpenS0, (LPVOID)dFOpenS1, (LPVOID)dFOpenS2, (LPVOID)dFOpenS3 };

/* fopen detours */
#define DEF_FOPEN(i)                                                    \
    static FILE* __cdecl dFOpen##i(const char* path, const char* mode)  \
    {                                                                   \
        const int id = music_id_from_path(path);                        \
        FILE* r = g_fopen_real[i](path, mode);                          \
        if (id != -1 && r != nullptr)                                   \
            write_signal(id);                                           \
        return r;                                                       \
    }
DEF_FOPEN(0) DEF_FOPEN(1) DEF_FOPEN(2) DEF_FOPEN(3)
static const LPVOID g_fopen_detours[MAX_SLOTS] = { (LPVOID)dFOpen0, (LPVOID)dFOpen1, (LPVOID)dFOpen2, (LPVOID)dFOpen3 };

/* _fsopen detours */
#define DEF_FSOPEN(i)                                                              \
    static FILE* __cdecl dFsOpen##i(const char* path, const char* mode, int sh)    \
    {                                                                              \
        const int id = music_id_from_path(path);                                   \
        FILE* r = g_fsopen_real[i](path, mode, sh);                                \
        if (id != -1 && r != nullptr)                                              \
            write_signal(id);                                                      \
        return r;                                                                  \
    }
DEF_FSOPEN(0) DEF_FSOPEN(1) DEF_FSOPEN(2) DEF_FSOPEN(3)
static const LPVOID g_fsopen_detours[MAX_SLOTS] = { (LPVOID)dFsOpen0, (LPVOID)dFsOpen1, (LPVOID)dFsOpen2, (LPVOID)dFsOpen3 };

/* CreateFileA detour (kernel32 — single canonical address) */
static pFnCreateFileA g_createfile_real = nullptr;
static HANDLE WINAPI dCreateFileA(LPCSTR path, DWORD access, DWORD share,
                                  LPSECURITY_ATTRIBUTES sa, DWORD disp,
                                  DWORD flags, HANDLE tmpl)
{
    const int id = music_id_from_path(path);
    const HANDLE h = g_createfile_real(path, access, share, sa, disp, flags, tmpl);
    if (id != -1 && h != INVALID_HANDLE_VALUE && (access & GENERIC_READ) != 0)
        write_signal(id);
    return h;
}

/* ------------------------------------------------------------------ */
/* install / remove                                                    */
/* ------------------------------------------------------------------ */

static char g_report[512] = { 0 };

static bool install_hooks(void)
{
    if (g_hooked)
        return true;

    InitializeCriticalSection(&g_lock);
    g_lockInit = true;

    /* Signal path: the signal file always goes in the melodiel addon
     * folder (<Windower>\addons\melodiel\engine_music.signal), wherever
     * this DLL itself lives. Two layouts are supported:
     *   addons\melodiel\libs\_MelodielHelper.dll  -> addon folder is parent of libs\
     *   plugins\libs\_MelodielHelper.dll          -> Windower root is parent of plugins\
     * Anything else falls back to the DLL's own folder. */
    if (g_self != nullptr)
    {
        char selfPath[MAX_PATH] = { 0 };
        if (GetModuleFileNameA(g_self, selfPath, sizeof(selfPath)) > 0)
        {
            /* lower-case copy for the path tests (paths are case-insensitive) */
            char lower[MAX_PATH] = { 0 };
            size_t slen = strlen(selfPath);
            if (slen < sizeof(lower))
            {
                for (size_t i = 0; i <= slen; ++i)
                    lower[i] = (char)tolower((unsigned char)selfPath[i]);
            }
            const char* p = strstr(lower, "\\addons\\melodiel\\libs\\");
            if (p != nullptr)
            {
                /* addon folder = everything before "\libs\" */
                size_t cut = (size_t)(p - lower) + strlen("\\addons\\melodiel");
                selfPath[cut] = '\0';
                _snprintf_s(g_signalPath, sizeof(g_signalPath), _TRUNCATE,
                            "%s\\engine_music.signal", selfPath);
            }
            else
            {
                p = strstr(lower, "\\plugins\\libs\\");
                if (p != nullptr)
                {
                    /* Windower root = everything before "\plugins\" */
                    size_t cut = (size_t)(p - lower);
                    selfPath[cut] = '\0';
                    _snprintf_s(g_signalPath, sizeof(g_signalPath), _TRUNCATE,
                                "%s\\addons\\melodiel\\engine_music.signal", selfPath);
                }
                else
                {
                    /* fallback: next to the DLL */
                    char* last = strrchr(selfPath, '\\');
                    if (last != nullptr)
                        *last = '\0';
                    _snprintf_s(g_signalPath, sizeof(g_signalPath), _TRUNCATE,
                                "%s\\engine_music.signal", selfPath);
                }
            }
        }
    }

    /* resolve kernel32 CreateFileA canonically */
    HMODULE k32 = GetModuleHandleA("kernel32.dll");
    if (k32 != nullptr)
    {
        g_realCreateFileA = (pFnCreateFileA)GetProcAddress(k32, "CreateFileA");
        g_createfile_real = g_realCreateFileA;
    }

    /* collect fopen_s / _fsopen / fopen from every loaded CRT flavor */
    const char* crtNames[] = {
        "msvcrt.dll", "ucrtbase.dll",
        "msvcr70.dll", "msvcr71.dll", "msvcr80.dll", "msvcr90.dll",
        "msvcr100.dll", "msvcr110.dll", "msvcr120.dll",
        "api-ms-win-crt-stdio-l1-1-0.dll",
    };

    char found[400] = { 0 };
    for (const char* name : crtNames)
    {
        HMODULE mod = GetModuleHandleA(name);
        if (mod == nullptr)
            continue;

        FARPROC p;
        if (g_fopen_s_count < MAX_SLOTS && (p = GetProcAddress(mod, "fopen_s")) != nullptr)
        {
            g_fopen_s_real[g_fopen_s_count++] = (pFnFOpenS)p;
            size_t u = strlen(found);
            _snprintf_s(found + u, sizeof(found) - u, _TRUNCATE, "%s:fopen_s ", name);
        }
        if (g_fsopen_count < MAX_SLOTS && (p = GetProcAddress(mod, "_fsopen")) != nullptr)
        {
            g_fsopen_real[g_fsopen_count++] = (pFnFsOpen)p;
            size_t u = strlen(found);
            _snprintf_s(found + u, sizeof(found) - u, _TRUNCATE, "%s:_fsopen ", name);
        }
        if (g_fopen_count < MAX_SLOTS && (p = GetProcAddress(mod, "fopen")) != nullptr)
        {
            g_fopen_real[g_fopen_count++] = (pFnFOpen)p;
            size_t u = strlen(found);
            _snprintf_s(found + u, sizeof(found) - u, _TRUNCATE, "%s:fopen ", name);
        }
    }

    /* Create one MinHook per collected address, then enable them all. */
    MH_STATUS st = MH_Initialize();
    if (st != MH_OK && st != MH_ERROR_ALREADY_INITIALIZED)
    {
        _snprintf_s(g_report, sizeof(g_report), _TRUNCATE,
                    "MelodielHelper FAILED (MinHook init %d)", (int)st);
        return false;
    }

    bool ok = true;
    for (int i = 0; i < g_fopen_s_count; ++i)
    {
        if (MH_CreateHook((LPVOID)g_fopen_s_real[i], g_fopen_s_detours[i],
                          (LPVOID*)&g_fopen_s_real[i]) != MH_OK)
            ok = false;
    }
    for (int i = 0; i < g_fsopen_count; ++i)
    {
        if (MH_CreateHook((LPVOID)g_fsopen_real[i], g_fsopen_detours[i],
                          (LPVOID*)&g_fsopen_real[i]) != MH_OK)
            ok = false;
    }
    for (int i = 0; i < g_fopen_count; ++i)
    {
        if (MH_CreateHook((LPVOID)g_fopen_real[i], g_fopen_detours[i],
                          (LPVOID*)&g_fopen_real[i]) != MH_OK)
            ok = false;
    }
    if (g_createfile_real != nullptr)
    {
        if (MH_CreateHook((LPVOID)g_createfile_real, (LPVOID)dCreateFileA,
                          (LPVOID*)&g_createfile_real) != MH_OK)
            ok = false;
    }

    if (ok && MH_EnableHook(MH_ALL_HOOKS) == MH_OK)
        g_hooked = true;

    _snprintf_s(g_report, sizeof(g_report), _TRUNCATE,
                "MelodielHelper %s — hooked: kernel32:CreateFileA %s",
                g_hooked ? "active" : "FAILED TO ATTACH",
                found[0] ? found : "(no CRT stdio exports found!)");

    return g_hooked;
}

static void remove_hooks(void)
{
    if (g_hooked)
    {
        MH_DisableHook(MH_ALL_HOOKS);
        MH_Uninitialize();
        g_hooked = false;
    }
    if (g_lockInit)
    {
        DeleteCriticalSection(&g_lock);
        g_lockInit = false;
    }
}

/* ------------------------------------------------------------------ */
/* Lua module entry point                                              */
/* ------------------------------------------------------------------ */

/* Opaque Lua state — we never call into Lua, so no lua.h / liblua needed. */
struct lua_State;

extern "C" int __declspec(dllexport) luaopen__MelodielHelper(struct lua_State* L)
{
    (void)L;
    install_hooks();
    /* Return 0 values: require('_MelodielHelper') yields true. The hooks and the
     * signal file are the whole interface; the addon polls the signal file
     * directly and needs no functions from this module. */
    return 0;
}

BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID reserved)
{
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH)
    {
        g_self = (HMODULE)hinst;
        DisableThreadLibraryCalls((HMODULE)hinst);
    }
    else if (reason == DLL_PROCESS_DETACH)
    {
        remove_hooks();
    }
    return TRUE;
}
