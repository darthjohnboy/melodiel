# Melodiel Windower — UDP Protocol (Lua addon <-> melodiel_helper.exe)

Transport: UDP, helper listens on **127.0.0.1 port 5060**. One ASCII line per
datagram. The Lua addon sends commands; the helper replies to the sender's
address/port.

## Commands (addon -> helper)

| Command | Reply | Meaning |
|---|---|---|
| `PING` | `PONG melodiel 1.4` | Liveness check. Addon sends on load; if no PONG within ~2s, warn the user the helper is not running. |
| `PLAY <alias> <full_path> <volume>` | `OK <alias>` / `ERR <msg>` | Play a file on an alias. `alias` = `zone` or `battle`. `full_path` = absolute path to .mp3 or .wav (may contain spaces; it is everything between the alias and the final volume token). `volume` = 0-1000 (500 = Melodiel default). Stops/closes any previous file on that alias first, then opens and plays from the start. |
| `PLAYLOOP <alias> <full_path> <start_ms> <end_ms> <volume>` | `OK <alias>` / `ERR <msg>` | Play a loop region. Plays from `<start_ms>` to `<end_ms>` (milliseconds) once; the helper re-plays that range whenever it ends (manual looping — see below). `<end_ms>` of 0 means to the end of the file. If the file is already open on the alias it is reused (no close/reopen gap); otherwise it is opened first. Used by the addon after a track's intro has played once, so the main section loops instead of restarting. |
| `STOP <alias>` | `OK <alias>` / `ERR <msg>` | Stop and close the alias. |
| `PAUSE <alias>` | `OK <alias>` / `ERR <msg>` | Pause the alias. |
| `RESUME <alias>` | `OK <alias>` / `ERR <msg>` | Resume the alias. |
| `VOLUME <alias> <volume>` | `OK <alias>` / `ERR <msg>` | Set volume 0-1000 on a playing alias. Used for fades and ducking. |
| `LEASE <owner_id> <focused 0\|1> <ttl_ms>` | `OK lease` / `ERR lease owned` | Owner/focus heartbeat (helper 1.4), sent every second by the owning instance. Unfocused or expired (no heartbeat for `ttl_ms`, 5000 from the addon) pauses both aliases latched and clears Discord presence; a later focused lease resumes only lease-paused aliases (explicit `PAUSE` stays latched until `RESUME`). A different owner can take the lease only when the old owner is unfocused/expired. On unload the owner releases with `LEASE <id> 0 1`; `ERR lease owned` within the old lease's 5s expiry after a takeover/reload is an expected transient and the addon suppresses it in chat (v1.9.1). Addon only sends this after PONG proves helper >= 1.4. |
| `STATUS` | `STATUS zone:<mode>:<file> battle:<mode>:<file>` | `mode` = `playing` / `paused` / `stopped` (from MCI `status <alias> mode`). `file` = current file path or `-` if none. Addon polls this to detect a finished track (for idle replay). |
| `DISCORD\t<app_id>\t<details>\t<state>\t<start_epoch>` | `OK discord` / `ERR discord ...` | Discord Rich Presence (helper 1.3+; async overlapped pipe I/O in 1.4, READY/ERROR replies parsed and logged). Tab-separated. Helper opens the Discord IPC named pipe (`discord-ipc-0`..`9`), handshakes with `<app_id>`, and sends `SET_ACTIVITY` (details = track, state = zone, timestamps.start = start_epoch). Reconnects automatically if Discord restarts; identical repeats are deduped. |
| `DISCORD_CLEAR` | `OK discord` | Clear the Rich Presence activity (addon unload / `//mel discord off`). |
| `QUIT` | (helper exits) | Helper stops/closes both aliases, clears Discord, and exits. The addon no longer sends this on unload (multibox: another client may need the helper); it is for manual shutdown. |

## MCI aliases (inside the helper)

- `zone` -> MCI alias `mel_zone`
- `battle` -> MCI alias `mel_battle`

File type is picked from the extension: `.wav` -> `waveaudio`, `.mp3` ->
`mpegvideo`. Helper 1.4 validates paths: absolute, `.mp3`/`.wav` only,
no quote/control characters, must exist and not be a directory. Paths
with spaces are quoted in the MCI `open` command by the helper.

## Notes for the Lua side

- Fire-and-forget is fine for PLAY/STOP/PAUSE/RESUME/VOLUME. Read replies
  opportunistically (non-blocking) and surface `ERR` lines in the chat log
  so a bad path is visible instead of silent.
- The addon owns all timing: fades are repeated VOLUME commands from the
  addon's prerender tick; ducking is the same. The helper does no fading
  itself.
- Idle replay: the addon polls STATUS (e.g. once per second) and, when the
  zone alias reports `stopped` while the addon still wants zone music, it
  re-PLAYs the same file after the configured idle replay delay.
- Volume scale is 0-1000 throughout (matches Melodiel's setting).
- Alias-open tracking (helper 1.2 / addon v1.7.5): the helper only
  stop/closes an alias it has open, and PAUSE/RESUME/VOLUME on a closed
  alias are no-ops. MCI error 263 (device not open) is never logged.
  Previously every zone<->battle transition logged two 263s because Lua
  STOPped an alias and the next PLAY on it stop/closed it again.
- Manual looping: the helper plays a PLAYLOOP range once (no MCI `repeat`) and re-issues the play from its 100ms poll when the range ends. MCI `repeat` restarts a *paused* device at the loop point, which resumed the music while the game was out of focus — manual looping never restarts a paused alias, and the addon also refuses to re-issue a play while out of focus.
