/*
 * melodiel_helper.c — Melodiel (Windower) audio helper
 *
 * A small Windows console program that owns MCI audio playback for the
 * Melodiel Windower addon. Windower 4 Lua has no FFI and cannot call
 * winmm.dll directly, so the Lua addon talks to this helper over UDP and
 * the helper makes the MCI calls on its behalf.
 *
 * LOOPING (manual, not MCI "repeat"):
 *   Loops are played WITHOUT MCI's "repeat" flag: PLAYLOOP plays the range
 *   [start_ms, end_ms] once, and the helper's main loop polls the MCI
 *   device every 100ms (poll_loops) and re-issues the play when the range
 *   ends. This is deliberate: MCI "repeat" restarts a PAUSED device when
 *   the loop point is reached, so a track paused because the game window
 *   lost focus would start playing again at its loop point even though the
 *   game was still out of focus. With manual looping, poll_loops() simply
 *   skips any alias that is paused, and the Lua addon also refuses to
 *   re-issue a play while focus_paused is set.
 *
 * Protocol (UDP, 127.0.0.1 port 5060, one ASCII line per datagram):
 *
 *   PING
 *     -> PONG melodiel 1.3
 *
 *   PLAY <alias> <full_path> <volume>
 *     alias:  "zone" or "battle"
 *     full_path: absolute path to an .mp3 or .wav file (no spaces issue:
 *                the path is the remainder of the line after the alias and
 *                before the final volume number; quote it if it has spaces)
 *     volume: 0-1000 (MCI scale; 500 = Melodiel default)
 *     Opens the file on the alias (stopping/closing any previous file on
 *     that alias first) and plays it from the start.
 *     -> OK <alias>  |  ERR <message>
 *
 *   PLAYLOOP <alias> <full_path> <start_ms> <end_ms> <volume>
 *     Plays a loop region: the track plays from <start_ms> to <end_ms>
 *     once, and the helper re-plays that range whenever it ends (manual
 *     looping — see above). <end_ms> of 0 means "to the end of the file".
 *     If the file is already open on the alias it is reused (no
 *     close/reopen gap); otherwise it is opened first. Used by the addon
 *     after a track's intro has played once, so the main section loops
 *     instead of restarting from the beginning.
 *     -> OK <alias>  |  ERR <message>
 *
 *   STOP <alias>     stop and close the alias
 *   PAUSE <alias>    pause the alias
 *   RESUME <alias>   resume the alias
 *   VOLUME <alias> <volume>   set volume 0-1000 on a playing alias
 *     -> OK <alias>  |  ERR <message>
 *
 *   DISCORD\t<app_id>\t<details>\t<state>\t<start_epoch>   (v1.3)
 *     Discord Rich Presence: helper opens the Discord IPC named pipe
 *     (discord-ipc-0..9), handshakes with app_id, SET_ACTIVITY with
 *     details=track, state=zone, timestamps.start=start_epoch.
 *     Auto-reconnects if Discord restarts. Tab-separated (fields may
 *     contain spaces). DISCORD_CLEAR clears the activity.
 *
 *   STATUS
 *     -> STATUS zone:<mode>:<file> battle:<mode>:<file>
 *        mode is playing | paused | stopped (from MCI "status <alias> mode")
 *        file is the current file on that alias (or "-" if none)
 *
 * The helper keeps two MCI aliases: mel_zone and mel_battle. It is
 * intentionally dumb: all track-selection, fading, ducking and cutscene
 * logic lives in the Lua addon, which drives this helper with the commands
 * above (fades = repeated VOLUME commands).
 *
 * Build (MinGW cross-compile from Linux):
 *   x86_64-w64-mingw32-gcc -O2 -o melodiel_helper.exe melodiel_helper.c -lwinmm -lws2_32
 *
 * Build (Visual Studio, native Windows):
 *   cl /O2 melodiel_helper.c winmm.lib ws2_32.lib
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winsock2.h>
#include <ws2tcpip.h>
#include <mmsystem.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

#pragma comment(lib, "winmm.lib")
#pragma comment(lib, "ws2_32.lib")

#define HELPER_PORT 5060
#define MAX_LINE 4096
#define MAX_PATH_LEN 1024

/* ------------------------------------------------------------------ */
/* MCI aliases                                                         */
/* ------------------------------------------------------------------ */

typedef struct {
    const char *name;          /* "zone" / "battle" (protocol name)    */
    const char *mci_alias;     /* "mel_zone" / "mel_battle" (MCI alias)*/
    char file[MAX_PATH_LEN];   /* current file on this alias, or ""     */
    int volume;                /* last set volume 0-1000               */
    long loop_start_ms;        /* loop region start (PLAYLOOP), else 0  */
    long loop_end_ms;          /* loop region end (0 = end of file)     */
    int looping;               /* 1 = poll_loops() should restart range */
    int paused;                /* 1 = MCI-paused; never restart a loop  */
    int open;                  /* 1 = MCI alias currently open (v1.2)   */
    DWORD last_loop_ms;        /* GetTickCount() of last (re)start       */
} Alias;

static Alias g_aliases[2] = {
    { "zone",   "mel_zone",   "", 500, 0, 0, 0, 0, 0, 0 },
    { "battle", "mel_battle", "", 500, 0, 0, 0, 0, 0, 0 },
};

static Alias *find_alias(const char *name)
{
    for (int i = 0; i < 2; i++) {
        if (_stricmp(name, g_aliases[i].name) == 0)
            return &g_aliases[i];
    }
    return NULL;
}

/* Send an MCI command. Returns 0 on success, else the MCI error code. */
static DWORD mci_cmd(const char *fmt, ...)
{
    char cmd[2048];
    char errbuf[256];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(cmd, sizeof(cmd), fmt, ap);
    va_end(ap);

    DWORD rc = mciSendStringA(cmd, NULL, 0, NULL);
    /* 263 = device not open: benign alias-state desync (e.g. PLAY after
     * a STOP already closed the alias). Never spam the console with it;
     * callers guard on a->open so it should not normally occur (v1.2). */
    if (rc != 0 && rc != 263) {
        mciGetErrorStringA(rc, errbuf, sizeof(errbuf));
        fprintf(stderr, "[melodiel_helper] MCI error %lu (%s) for: %s\n",
                (unsigned long)rc, errbuf, cmd);
    }
    return rc;
}

/* Query MCI "status <alias> mode". Returns 0 and fills mode, or -1. */
static int mci_mode(Alias *a, char *mode, size_t cap)
{
    char cmd[256];
    snprintf(cmd, sizeof(cmd), "status %s mode", a->mci_alias);
    DWORD rc = mciSendStringA(cmd, mode, (UINT)cap, NULL);
    return (rc == 0) ? 0 : -1;
}

/* Stop+close an alias ONLY if it is open. Closing an already-closed
 * alias is MCI error 263, which used to spam the console on every
 * zone<->battle transition (Lua STOPs the alias, then the next PLAY on
 * it stop/closed it again before open). (v1.2) */
static void close_alias(Alias *a)
{
    if (!a->open)
        return;
    mci_cmd("stop %s", a->mci_alias);
    mci_cmd("close %s", a->mci_alias);
    a->open = 0;
    a->paused = 0;
    a->looping = 0;
}

static const char *type_for_path(const char *path)
{
    const char *ext = strrchr(path, '.');
    if (ext && _stricmp(ext, ".wav") == 0)
        return "waveaudio";
    return "mpegvideo"; /* .mp3 and anything else: MCI mpegvideo handles mp3 */
}

/* ------------------------------------------------------------------ */
/* Command handlers                                                    */
/* ------------------------------------------------------------------ */

/* PLAY <alias> <path> <volume> */
static void handle_play(SOCKET s, const struct sockaddr_in *from,
                        const char *args)
{
    /* args: "<alias> <path...> <volume>" — path may contain spaces, so the
     * volume is the last whitespace-separated token, the alias is the
     * first, and everything in between is the path. */
    char buf[MAX_LINE];
    strncpy(buf, args, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';

    /* alias = first token */
    char *p = buf;
    while (*p && isspace((unsigned char)*p)) p++;
    char *alias_end = p;
    while (*alias_end && !isspace((unsigned char)*alias_end)) alias_end++;
    if (*alias_end) *alias_end++ = '\0';
    const char *alias_name = p;

    /* volume = last token */
    char *vol_start = NULL;
    {
        size_t len = strlen(alias_end);
        /* trim trailing whitespace */
        while (len > 0 && isspace((unsigned char)alias_end[len - 1]))
            alias_end[--len] = '\0';
        /* find last space */
        char *sp = strrchr(alias_end, ' ');
        if (sp) {
            vol_start = sp + 1;
            *sp = '\0';
        }
    }
    if (!vol_start) {
        const char *e = "ERR PLAY needs <alias> <path> <volume>";
        sendto(s, e, (int)strlen(e), 0, (const struct sockaddr *)from, sizeof(*from));
        return;
    }
    int volume = atoi(vol_start);
    if (volume < 0) volume = 0;
    if (volume > 1000) volume = 1000;

    /* path = remainder (trim leading spaces, strip surrounding quotes) */
    char *path = alias_end;
    while (*path && isspace((unsigned char)*path)) path++;
    size_t plen = strlen(path);
    if (plen >= 2 && path[0] == '"' && path[plen - 1] == '"') {
        path[plen - 1] = '\0';
        path++;
    }

    Alias *a = find_alias(alias_name);
    if (!a || !*path) {
        const char *e = "ERR PLAY bad alias or empty path";
        sendto(s, e, (int)strlen(e), 0, (const struct sockaddr *)from, sizeof(*from));
        return;
    }

    /* Stop/close anything already on this alias (only if open). */
    close_alias(a);

    /* Open the new file and play from the start. */
    {
        char open_cmd[2048];
        snprintf(open_cmd, sizeof(open_cmd), "open \"%s\" type %s alias %s",
                 path, type_for_path(path), a->mci_alias);
        DWORD rc = mciSendStringA(open_cmd, NULL, 0, NULL);
        if (rc != 0) {
            char errbuf[256];
            mciGetErrorStringA(rc, errbuf, sizeof(errbuf));
            char reply[MAX_LINE];
            snprintf(reply, sizeof(reply), "ERR cannot open %s (%s)", path, errbuf);
            sendto(s, reply, (int)strlen(reply), 0, (const struct sockaddr *)from, sizeof(*from));
            fprintf(stderr, "[melodiel_helper] open failed: %s (%s)\n", path, errbuf);
            a->file[0] = '\0';
            a->open = 0;
            return;
        }
    }
    a->open = 1;

    strncpy(a->file, path, sizeof(a->file) - 1);
    a->file[sizeof(a->file) - 1] = '\0';
    a->volume = volume;

    mci_cmd("setaudio %s volume to %d", a->mci_alias, volume);
    DWORD rc = mci_cmd("play %s from 0", a->mci_alias);
    if (rc != 0) {
        char reply[MAX_LINE];
        snprintf(reply, sizeof(reply), "ERR cannot play %s", path);
        sendto(s, reply, (int)strlen(reply), 0, (const struct sockaddr *)from, sizeof(*from));
        return;
    }

    /* Whole-file play: no loop range, not paused. */
    a->loop_start_ms = 0;
    a->loop_end_ms = 0;
    a->looping = 0;
    a->paused = 0;
    a->last_loop_ms = 0;

    char reply[64];
    snprintf(reply, sizeof(reply), "OK %s", a->name);
    sendto(s, reply, (int)strlen(reply), 0, (const struct sockaddr *)from, sizeof(*from));
    printf("[melodiel_helper] PLAY %s -> %s (vol %d)\n", a->name, path, volume);
    fflush(stdout);
}

/* PLAYLOOP <alias> <path> <start_ms> <end_ms> <volume>
 * Plays the range [start_ms, end_ms] ONCE (no MCI "repeat") and records
 * the range so poll_loops() re-plays it when it ends. end_ms of 0 means
 * "to the end of the file". If the file is already open on the alias it
 * is reused (no close/reopen gap); otherwise it is opened first. */
static void handle_playloop(SOCKET s, const struct sockaddr_in *from,
                            const char *args)
{
    /* args: "<alias> <path...> <start_ms> <end_ms> <volume>" — path may
     * contain spaces, so the three trailing numbers are parsed from the
     * end and everything in between alias and start_ms is the path. */
    char buf[MAX_LINE];
    strncpy(buf, args, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';

    /* alias = first token */
    char *p = buf;
    while (*p && isspace((unsigned char)*p)) p++;
    char *alias_end = p;
    while (*alias_end && !isspace((unsigned char)*alias_end)) alias_end++;
    if (*alias_end) *alias_end++ = '\0';
    const char *alias_name = p;

    /* trailing numbers: volume (last), end_ms, start_ms */
    long volume = 0, end_ms = 0, start_ms = 0;
    {
        size_t len = strlen(alias_end);
        while (len > 0 && isspace((unsigned char)alias_end[len - 1]))
            alias_end[--len] = '\0';
        /* volume = last token */
        char *sp = strrchr(alias_end, ' ');
        if (!sp) goto bad_args;
        volume = atol(sp + 1);
        *sp = '\0';
        len = strlen(alias_end);
        while (len > 0 && isspace((unsigned char)alias_end[len - 1]))
            alias_end[--len] = '\0';
        /* end_ms = new last token */
        sp = strrchr(alias_end, ' ');
        if (!sp) goto bad_args;
        end_ms = atol(sp + 1);
        *sp = '\0';
        len = strlen(alias_end);
        while (len > 0 && isspace((unsigned char)alias_end[len - 1]))
            alias_end[--len] = '\0';
        /* start_ms = new last token */
        sp = strrchr(alias_end, ' ');
        if (!sp) goto bad_args;
        start_ms = atol(sp + 1);
        *sp = '\0';
    }
    if (volume < 0) volume = 0;
    if (volume > 1000) volume = 1000;
    if (start_ms < 0) start_ms = 0;
    if (end_ms < 0) end_ms = 0;

    /* path = remainder (trim leading spaces, strip surrounding quotes) */
    char *path = alias_end;
    while (*path && isspace((unsigned char)*path)) path++;
    size_t plen = strlen(path);
    if (plen >= 2 && path[0] == '"' && path[plen - 1] == '"') {
        path[plen - 1] = '\0';
        path++;
    }

    Alias *a = find_alias(alias_name);
    if (!a || !*path) {
        const char *e = "ERR PLAYLOOP bad alias or empty path";
        sendto(s, e, (int)strlen(e), 0, (const struct sockaddr *)from, sizeof(*from));
        return;
    }

    /* Reuse the file if it is already open on this alias; otherwise
     * stop/close and open it. */
    if (!a->open || strcmp(a->file, path) != 0) {
        close_alias(a);
        char open_cmd[2048];
        snprintf(open_cmd, sizeof(open_cmd), "open \"%s\" type %s alias %s",
                 path, type_for_path(path), a->mci_alias);
        DWORD rc = mciSendStringA(open_cmd, NULL, 0, NULL);
        if (rc != 0) {
            char errbuf[256];
            mciGetErrorStringA(rc, errbuf, sizeof(errbuf));
            char reply[MAX_LINE];
            snprintf(reply, sizeof(reply), "ERR cannot open %s (%s)", path, errbuf);
            sendto(s, reply, (int)strlen(reply), 0, (const struct sockaddr *)from, sizeof(*from));
            fprintf(stderr, "[melodiel_helper] open failed: %s (%s)\n", path, errbuf);
            a->file[0] = '\0';
            a->open = 0;
            return;
        }
        a->open = 1;
        strncpy(a->file, path, sizeof(a->file) - 1);
        a->file[sizeof(a->file) - 1] = '\0';
    } else {
        mci_cmd("stop %s", a->mci_alias);
    }

    a->volume = (int)volume;
    mci_cmd("setaudio %s volume to %d", a->mci_alias, (int)volume);

    /* Play the loop range ONCE (no MCI "repeat"). The helper restarts
     * the range from poll_loops() when it ends. MCI "repeat" restarts a
     * paused device at the loop end, which resumed the music while the
     * game was out of focus — the bug this manual looping fixes. */
    DWORD rc;
    if (end_ms > 0)
        rc = mci_cmd("play %s from %ld to %ld", a->mci_alias, start_ms, end_ms);
    else
        rc = mci_cmd("play %s from %ld", a->mci_alias, start_ms);
    if (rc != 0) {
        char reply[MAX_LINE];
        snprintf(reply, sizeof(reply), "ERR cannot playloop %s", path);
        sendto(s, reply, (int)strlen(reply), 0, (const struct sockaddr *)from, sizeof(*from));
        return;
    }

    /* Manual-loop state: poll_loops() restarts this range when it ends. */
    a->loop_start_ms = start_ms;
    a->loop_end_ms = end_ms;
    a->looping = 1;
    a->paused = 0;
    a->last_loop_ms = GetTickCount();

    char reply[64];
    snprintf(reply, sizeof(reply), "OK %s", a->name);
    sendto(s, reply, (int)strlen(reply), 0, (const struct sockaddr *)from, sizeof(*from));
    printf("[melodiel_helper] PLAYLOOP %s -> %s (%ld-%ld ms, vol %ld)\n",
           a->name, path, start_ms, end_ms, volume);
    fflush(stdout);
    return;

bad_args:
    {
        const char *e = "ERR PLAYLOOP needs <alias> <path> <start_ms> <end_ms> <volume>";
        sendto(s, e, (int)strlen(e), 0, (const struct sockaddr *)from, sizeof(*from));
        return;
    }
}

static void handle_simple(SOCKET s, const struct sockaddr_in *from,
                          const char *verb, const char *alias_name,
                          const char *extra)
{
    Alias *a = find_alias(alias_name);
    if (!a) {
        const char *e = "ERR bad alias";
        sendto(s, e, (int)strlen(e), 0, (const struct sockaddr *)from, sizeof(*from));
        return;
    }

    DWORD rc = 0;
    if (_stricmp(verb, "STOP") == 0) {
        close_alias(a); /* no-op (no MCI 263) if already closed */
        a->file[0] = '\0';
        a->loop_start_ms = 0;
        a->loop_end_ms = 0;
        a->looping = 0;
        a->paused = 0;
        a->last_loop_ms = 0;
    } else if (_stricmp(verb, "PAUSE") == 0) {
        if (a->open) {
            rc = mci_cmd("pause %s", a->mci_alias);
            if (rc == 0)
                a->paused = 1;
        }
    } else if (_stricmp(verb, "RESUME") == 0) {
        if (a->open) {
            rc = mci_cmd("resume %s", a->mci_alias);
            if (rc == 0)
                a->paused = 0;
        }
    } else if (_stricmp(verb, "VOLUME") == 0) {
        int volume = atoi(extra ? extra : "500");
        if (volume < 0) volume = 0;
        if (volume > 1000) volume = 1000;
        a->volume = volume;
        if (a->open)
            rc = mci_cmd("setaudio %s volume to %d", a->mci_alias, volume);
    }

    char reply[64];
    if (rc == 0)
        snprintf(reply, sizeof(reply), "OK %s", a->name);
    else
        snprintf(reply, sizeof(reply), "ERR %s failed", verb);
    sendto(s, reply, (int)strlen(reply), 0, (const struct sockaddr *)from, sizeof(*from));
}

static void handle_status(SOCKET s, const struct sockaddr_in *from)
{
    char out[MAX_LINE];
    char *w = out;
    w += snprintf(w, sizeof(out) - (w - out), "STATUS");
    for (int i = 0; i < 2; i++) {
        Alias *a = &g_aliases[i];
        char mode[64] = "stopped";
        if (a->open && a->file[0]) {
            if (mci_mode(a, mode, sizeof(mode)) != 0)
                strcpy(mode, "stopped");
        }
        w += snprintf(w, sizeof(out) - (w - out), " %s:%s:%s",
                      a->name, mode, a->file[0] ? a->file : "-");
    }
    sendto(s, out, (int)strlen(out), 0, (const struct sockaddr *)from, sizeof(*from));
}

/* ------------------------------------------------------------------ */
/* Manual looping                                                      */
/* ------------------------------------------------------------------ */

/* poll_loops(): called every main-loop iteration (100ms tick). For each
 * alias with a loop range that is NOT paused, restart the range when it
 * has ended — MCI reports mode "stopped" once a from/to play reaches its
 * end, or the position has passed loop_end_ms. A paused alias is NEVER
 * restarted: that is the loop-point focus bug (MCI "repeat" used to
 * restart a paused device at the loop end). The 1000ms guard after the
 * last (re)start avoids an immediate false restart right after PLAYLOOP.
 * On RESUME, MCI picks up from the paused position and polling resumes
 * from there. */
static void poll_loops(void)
{
    for (int i = 0; i < 2; i++) {
        Alias *a = &g_aliases[i];
        if (!a->open || !a->looping || a->paused || !a->file[0])
            continue;
        if ((GetTickCount() - a->last_loop_ms) < 1000)
            continue;

        char mode[64] = "";
        if (mci_mode(a, mode, sizeof(mode)) != 0)
            continue;

        int restart = 0;
        if (_stricmp(mode, "stopped") == 0) {
            restart = 1;
        } else if (a->loop_end_ms > 0) {
            char posbuf[64] = "";
            char cmd[256];
            snprintf(cmd, sizeof(cmd), "status %s position", a->mci_alias);
            if (mciSendStringA(cmd, posbuf, sizeof(posbuf), NULL) == 0) {
                long pos = atol(posbuf);
                if (pos >= a->loop_end_ms)
                    restart = 1;
            }
        }
        if (!restart)
            continue;

        DWORD rc;
        if (a->loop_end_ms > 0)
            rc = mci_cmd("play %s from %ld to %ld",
                         a->mci_alias, a->loop_start_ms, a->loop_end_ms);
        else
            rc = mci_cmd("play %s from %ld", a->mci_alias, a->loop_start_ms);
        if (rc == 0)
            a->last_loop_ms = GetTickCount();
    }
}


/* ------------------------------------------------------------------ */
/* Discord Rich Presence (v1.3)                                        */
/*                                                                     */
/* The Lua addon sends DISCORD lines over UDP; the helper owns the     */
/* Discord IPC named pipe (\\.\pipe\discord-ipc-N). Framing: u32 LE    */
/* opcode + u32 LE length + JSON. Opcode 0 = handshake                 */
/* {"v":1,"client_id":"<app_id>"}, opcode 1 = SET_ACTIVITY frame.      */
/* Discord may not be running yet / may restart: connection is lazy,   */
/* retried every 15s while presence is wanted, and the last activity  */
/* is re-sent on reconnect. Sends are floored at one per 4s (Discord   */
/* rate-limits presence updates); the addon already dedupes, so this   */
/* only coalesces zone/battle flip-flops.                              */
/* ------------------------------------------------------------------ */

static HANDLE g_discord_pipe = INVALID_HANDLE_VALUE;
static char g_discord_app_id[32] = "";
static char g_discord_details[160] = "";
static char g_discord_state[160] = "";
static long long g_discord_start = 0;
static int g_discord_wanted = 0;        /* presence should be shown    */
static int g_discord_pending = 0;       /* activity needs (re)sending  */
static int g_discord_clear_pending = 0; /* activity:null needs sending */
static DWORD g_discord_next_retry = 0;
static DWORD g_discord_last_send = 0;
static unsigned long g_discord_nonce = 0;

static void discord_disconnect(void)
{
    if (g_discord_pipe != INVALID_HANDLE_VALUE) {
        CloseHandle(g_discord_pipe);
        g_discord_pipe = INVALID_HANDLE_VALUE;
    }
    g_discord_next_retry = GetTickCount() + 15000;
    if (g_discord_wanted)
        g_discord_pending = 1; /* re-send after reconnect */
}

static int discord_write_frame(int opcode, const char *json)
{
    unsigned int header[2];
    header[0] = (unsigned int)opcode;
    header[1] = (unsigned int)strlen(json);
    DWORD written = 0;
    if (!WriteFile(g_discord_pipe, header, sizeof(header), &written, NULL) ||
        written != sizeof(header))
        return 0;
    if (!WriteFile(g_discord_pipe, json, header[1], &written, NULL) ||
        written != header[1])
        return 0;
    return 1;
}

static int discord_connect(void)
{
    char name[64];
    for (int i = 0; i <= 9; i++) {
        snprintf(name, sizeof(name), "\\\\.\\pipe\\discord-ipc-%d", i);
        HANDLE h = CreateFileA(name, GENERIC_READ | GENERIC_WRITE, 0, NULL,
                               OPEN_EXISTING, 0, NULL);
        if (h == INVALID_HANDLE_VALUE)
            continue;
        g_discord_pipe = h;
        char hs[96];
        snprintf(hs, sizeof(hs), "{\"v\":1,\"client_id\":\"%s\"}",
                 g_discord_app_id);
        if (!discord_write_frame(0, hs)) {
            discord_disconnect();
            return 0;
        }
        printf("[melodiel_helper] Discord IPC connected (%s)\n", name);
        fflush(stdout);
        return 1;
    }
    g_discord_next_retry = GetTickCount() + 15000;
    return 0;
}

/* JSON-escape src into dst (quotes, backslash, control chars). */
static void discord_json_escape(char *dst, size_t cap, const char *src)
{
    size_t w = 0;
    for (const unsigned char *p = (const unsigned char *)src; *p; p++) {
        const char *esc = NULL;
        char ubuf[8];
        if (*p == '"') esc = "\\\"";
        else if (*p == '\\') esc = "\\\\";
        else if (*p < 0x20) {
            snprintf(ubuf, sizeof(ubuf), "\\u%04x", *p);
            esc = ubuf;
        }
        if (esc) {
            size_t n = strlen(esc);
            if (w + n + 1 > cap) break;
            memcpy(dst + w, esc, n);
            w += n;
        } else {
            if (w + 2 > cap) break;
            dst[w++] = (char)*p;
        }
    }
    dst[w] = '\0';
}

static void discord_send_activity(void)
{
    char json[1200];
    if (g_discord_clear_pending) {
        snprintf(json, sizeof(json),
                 "{\"cmd\":\"SET_ACTIVITY\",\"args\":{\"pid\":%lu,"
                 "\"activity\":null},\"nonce\":\"%lu\"}",
                 (unsigned long)GetCurrentProcessId(), ++g_discord_nonce);
    } else {
        char details[512], state[512];
        discord_json_escape(details, sizeof(details), g_discord_details);
        discord_json_escape(state, sizeof(state), g_discord_state);
        snprintf(json, sizeof(json),
                 "{\"cmd\":\"SET_ACTIVITY\",\"args\":{\"pid\":%lu,"
                 "\"activity\":{\"details\":\"%s\",\"state\":\"%s\","
                 "\"timestamps\":{\"start\":%lld}}},\"nonce\":\"%lu\"}",
                 (unsigned long)GetCurrentProcessId(), details, state,
                 g_discord_start, ++g_discord_nonce);
    }
    if (!discord_write_frame(1, json)) {
        discord_disconnect();
        return;
    }
    g_discord_last_send = GetTickCount();
    g_discord_pending = 0;
    g_discord_clear_pending = 0;
}

/* Called every main-loop tick (100ms): drain Discord replies (READY /
 * SET_ACTIVITY acks, discarded), reconnect when due, send pending
 * presence subject to the 4s floor. Never blocks the audio loop:
 * PeekNamedPipe only, reads only what is already there. */
static void poll_discord(void)
{
    if (g_discord_pipe != INVALID_HANDLE_VALUE) {
        DWORD avail = 0;
        if (!PeekNamedPipe(g_discord_pipe, NULL, 0, NULL, &avail, NULL)) {
            discord_disconnect(); /* Discord closed / restarted */
        } else if (avail > 0) {
            char buf[4096];
            DWORD got = 0;
            DWORD want = avail < sizeof(buf) ? avail : sizeof(buf);
            if (!ReadFile(g_discord_pipe, buf, want, &got, NULL))
                discord_disconnect();
        }
    }
    if (!g_discord_wanted && !g_discord_clear_pending)
        return;
    if (g_discord_pipe == INVALID_HANDLE_VALUE) {
        if ((long)(GetTickCount() - g_discord_next_retry) < 0)
            return;
        if (!discord_connect())
            return;
    }
    if ((g_discord_pending || g_discord_clear_pending) &&
        (g_discord_last_send == 0 ||
         GetTickCount() - g_discord_last_send >= 4000))
        discord_send_activity();
}

/* DISCORD\t<app_id>\t<details>\t<state>\t<start_epoch> */
static void handle_discord(SOCKET s, const struct sockaddr_in *from,
                           const char *args)
{
    char buf[MAX_LINE];
    strncpy(buf, args, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    char *fields[4];
    int n = 0;
    char *p = buf;
    fields[n++] = p;
    while (n < 4 && (p = strchr(p, '\t')) != NULL) {
        *p++ = '\0';
        fields[n++] = p;
    }
    int app_ok = (n == 4 && fields[0][0]);
    if (app_ok) {
        for (const char *q = fields[0]; *q; q++)
            if (!isdigit((unsigned char)*q)) app_ok = 0;
    }
    if (!app_ok) {
        const char *e = "ERR DISCORD needs <app_id>\\t<details>\\t<state>\\t<start_epoch>";
        sendto(s, e, (int)strlen(e), 0, (const struct sockaddr *)from, sizeof(*from));
        return;
    }
    if (strcmp(g_discord_app_id, fields[0]) != 0) {
        /* New application id: drop the old pipe, re-handshake. */
        if (g_discord_pipe != INVALID_HANDLE_VALUE) {
            CloseHandle(g_discord_pipe);
            g_discord_pipe = INVALID_HANDLE_VALUE;
        }
        g_discord_next_retry = 0;
        strncpy(g_discord_app_id, fields[0], sizeof(g_discord_app_id) - 1);
        g_discord_app_id[sizeof(g_discord_app_id) - 1] = '\0';
    }
    strncpy(g_discord_details, fields[1], sizeof(g_discord_details) - 1);
    g_discord_details[sizeof(g_discord_details) - 1] = '\0';
    strncpy(g_discord_state, fields[2], sizeof(g_discord_state) - 1);
    g_discord_state[sizeof(g_discord_state) - 1] = '\0';
    g_discord_start = strtoll(fields[3], NULL, 10);
    g_discord_wanted = 1;
    g_discord_clear_pending = 0;
    g_discord_pending = 1;
    poll_discord(); /* send now if the 4s floor allows */
    const char *r = "OK discord";
    sendto(s, r, (int)strlen(r), 0, (const struct sockaddr *)from, sizeof(*from));
}

static void handle_discord_clear(SOCKET s, const struct sockaddr_in *from)
{
    g_discord_wanted = 0;
    g_discord_pending = 0;
    if (g_discord_pipe != INVALID_HANDLE_VALUE) {
        g_discord_clear_pending = 1;
        g_discord_last_send = 0; /* clear promptly, ignore the floor */
        poll_discord();
    }
    const char *r = "OK discord";
    sendto(s, r, (int)strlen(r), 0, (const struct sockaddr *)from, sizeof(*from));
}

/* ------------------------------------------------------------------ */
/* Main loop                                                           */
/* ------------------------------------------------------------------ */

int main(void)
{
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
        fprintf(stderr, "[melodiel_helper] WSAStartup failed\n");
        return 1;
    }

    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) {
        fprintf(stderr, "[melodiel_helper] socket() failed: %d\n", WSAGetLastError());
        WSACleanup();
        return 1;
    }

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK); /* 127.0.0.1 only */
    addr.sin_port = htons(HELPER_PORT);

    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) == SOCKET_ERROR) {
        fprintf(stderr, "[melodiel_helper] bind() failed (port %d in use?): %d\n",
                HELPER_PORT, WSAGetLastError());
        closesocket(s);
        WSACleanup();
        return 1;
    }

    printf("[melodiel_helper] ZoneMusic audio helper listening on 127.0.0.1:%d\n", HELPER_PORT);
    printf("[melodiel_helper] Keep this window open while you play. Close it to stop the music helper.\n");
    fflush(stdout);

    for (;;) {
        /* select() with a 100ms timeout: the helper must wake up
         * periodically to poll loop ends (poll_loops) even when no UDP
         * packet arrives. A blocking recvfrom would never notice a loop
         * finishing. */
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(s, &rfds);
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 100000; /* 100ms */
        int ready = select(0, &rfds, NULL, NULL, &tv);
        if (ready == SOCKET_ERROR) {
            int e = WSAGetLastError();
            if (e == WSAEINTR) continue;
            fprintf(stderr, "[melodiel_helper] select failed: %d\n", e);
            continue;
        }

        /* No packet this tick: just poll the loops and wait again. */
        if (ready == 0) {
            poll_loops();
            poll_discord();
            continue;
        }

        char buf[MAX_LINE];
        struct sockaddr_in from;
        int fromlen = sizeof(from);
        int n = recvfrom(s, buf, sizeof(buf) - 1, 0,
                         (struct sockaddr *)&from, &fromlen);
        if (n == SOCKET_ERROR) {
            int e = WSAGetLastError();
            if (e == WSAEINTR) continue;
            fprintf(stderr, "[melodiel_helper] recvfrom failed: %d\n", e);
            continue;
        }
        buf[n] = '\0';

        /* Trim trailing CR/LF/space. */
        while (n > 0 && (buf[n-1] == '\r' || buf[n-1] == '\n' ||
                         buf[n-1] == ' ' || buf[n-1] == '\t'))
            buf[--n] = '\0';
        if (n == 0) continue;

        /* DISCORD lines are tab-separated and contain spaces inside
         * fields, so they must be matched before the verb split. */
        if (strncmp(buf, "DISCORD\t", 8) == 0) {
            handle_discord(s, &from, buf + 8);
            poll_loops();
            poll_discord();
            continue;
        }
        if (strcmp(buf, "DISCORD_CLEAR") == 0) {
            handle_discord_clear(s, &from);
            poll_loops();
            poll_discord();
            continue;
        }

        /* Split verb from the rest. */
        char *sp = strchr(buf, ' ');
        char verb[32];
        const char *args = "";
        if (sp) {
            size_t vlen = (size_t)(sp - buf);
            if (vlen >= sizeof(verb)) vlen = sizeof(verb) - 1;
            memcpy(verb, buf, vlen);
            verb[vlen] = '\0';
            args = sp + 1;
            while (*args && isspace((unsigned char)*args)) args++;
        } else {
            strncpy(verb, buf, sizeof(verb) - 1);
            verb[sizeof(verb) - 1] = '\0';
        }

        if (_stricmp(verb, "PING") == 0) {
            const char *r = "PONG melodiel 1.3";
            sendto(s, r, (int)strlen(r), 0, (const struct sockaddr *)&from, sizeof(from));
        } else if (_stricmp(verb, "PLAY") == 0) {
            handle_play(s, &from, args);
        } else if (_stricmp(verb, "PLAYLOOP") == 0) {
            handle_playloop(s, &from, args);
        } else if (_stricmp(verb, "STOP") == 0 || _stricmp(verb, "PAUSE") == 0 ||
                   _stricmp(verb, "RESUME") == 0) {
            /* args = alias */
            char alias[32];
            sscanf(args, "%31s", alias);
            handle_simple(s, &from, verb, alias, NULL);
        } else if (_stricmp(verb, "VOLUME") == 0) {
            /* args = "<alias> <volume>" */
            char alias[32], vol[16];
            if (sscanf(args, "%31s %15s", alias, vol) == 2)
                handle_simple(s, &from, verb, alias, vol);
            else {
                const char *e = "ERR VOLUME needs <alias> <volume>";
                sendto(s, e, (int)strlen(e), 0, (const struct sockaddr *)&from, sizeof(from));
            }
        } else if (_stricmp(verb, "STATUS") == 0) {
            handle_status(s, &from);
        } else if (_stricmp(verb, "QUIT") == 0) {
            break;
        } else {
            const char *e = "ERR unknown command";
            sendto(s, e, (int)strlen(e), 0, (const struct sockaddr *)&from, sizeof(from));
        }

        /* Every iteration ends by polling the loops (a packet may have
         * arrived just as a loop ended). */
        poll_loops();
        poll_discord();
    }

    /* Clear Discord presence before exiting. */
    if (g_discord_pipe != INVALID_HANDLE_VALUE) {
        g_discord_wanted = 0;
        g_discord_pending = 0;
        g_discord_clear_pending = 1;
        discord_send_activity();
        CloseHandle(g_discord_pipe);
        g_discord_pipe = INVALID_HANDLE_VALUE;
    }
    /* Clean up: stop/close both aliases (only if open), close socket. */
    for (int i = 0; i < 2; i++)
        close_alias(&g_aliases[i]);
    closesocket(s);
    WSACleanup();
    printf("[melodiel_helper] stopped.\n");
    return 0;
}
