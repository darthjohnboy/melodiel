# Rename: ZoneMusic → Melodiel (v1.5.8)

Renamed December 6, 2026. The old name collided with an existing addon
by someone else; the new name is **Melodiel** (melody + Vana'diel).

## What changed

- Addon folder: `addons/zonemusic/` → `addons/melodiel/`
- Lua file: `zonemusic.lua` → `melodiel.lua`
  (`_addon.name = 'melodiel'`, `_addon.author = 'Bruno'`)
- Commands: `//mel` and `//melodiel` (primary). `//zm` still works as a
  silent alias, so existing muscle memory keeps working.
- Helper exe: `zm_helper.exe` → `melodiel_helper.exe`
  (searched at `addons/melodiel/melodiel_helper.exe`,
  `addons/melodiel/helper/melodiel_helper.exe`, or
  `Windower/melodiel_helper.exe`).
- Sentinel DLL: `_ZMHelper.dll` → `_MelodielHelper.dll`
  (`require('_MelodielHelper')`). The DLL's signal-path logic looked for
  `\addons\zonemusic\libs\` in its own path and fell back to
  `\addons\zonemusic\engine_music.signal` — it was rebuilt with the
  `melodiel` paths, or engine-music (cutscene-score) detection would
  silently write the signal file to the wrong place.
- PING reply: `PONG zmhelper 1.1` → `PONG melodiel 1.1`
  (the Lua only checks the `PONG` prefix, so this is cosmetic).
- MCI aliases inside the helper: `zm_zone` / `zm_battle` →
  `mel_zone` / `mel_battle`.
- README.md and PROTOCOL.md updated to the new name. The historical
  notes (formerly named ZoneMusic; design follows ZoneMusic v2.0.2 by
  MoonRise) are kept on purpose.

## Loop-point focus bug — fixed in this release

**Bug:** when the game window was out of focus, the addon correctly
sent PAUSE and the helper paused the MCI device — but when the track
reached its loop point, the music started playing again even though the
game was still out of focus.

**Cause:** the helper played loops with MCI
`play <alias> from <start> to <end> repeat`. MCI `repeat` restarts a
paused device when the loop end is reached; the pause does not cancel
the pending repeat.

**Fix (helper, `melodiel_helper.c`):**
- `PLAYLOOP` now plays the range **once** (no `repeat`) and records the
  loop range (`loop_start_ms`, `loop_end_ms`, `looping`, `paused`,
  `last_loop_ms` on each alias).
- The main loop uses `select()` with a 100ms timeout instead of blocking
  forever on `recvfrom`, and calls `poll_loops()` every iteration.
- `poll_loops()` restarts a loop range only when the alias is looping,
  **not paused**, at least 1000ms have passed since the last (re)start,
  and MCI reports mode `stopped` or position >= `loop_end_ms`. A paused
  alias is never restarted; on RESUME, MCI picks up from the paused
  position and polling resumes from there.
- `PLAY` clears the loop state; `STOP` clears it; `PAUSE`/`RESUME` set
  and clear `paused`.

**Fix (Lua, defence in depth):** `check_idle_replay` and
`check_battle_loop` now return early when `focus_paused` is true, so
the addon never re-issues a play while the game is out of focus.

## Settings note

Windower stores settings per addon name, so after the rename the addon
loads fresh defaults from `addons/melodiel/data/` instead of the old
`addons/zonemusic/data/`. To keep your volume and settings, copy the
old `data/` folder contents into `addons/melodiel/data/`.

## Still needs a Windows / in-game test

The helper exe and DLL were verified by cross-compilation on Linux only
(they cannot run here). Before a public release, confirm in FFXI that:
the helper auto-starts, `//mel status` shows the helper connected and
MelodielHelper loaded, music plays, and — the bug fix — pausing via
alt-tab stays paused past a loop point.
