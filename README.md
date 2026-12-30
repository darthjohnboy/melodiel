# Melodiel

> Boss music, because that crab earned it.

![Melodiel in game](screenshot.png)

**Version 1.9.1** (helper 1.4) — dynamic zone / battle / boss music for
Final Fantasy XI on [Windower 4](https://www.windower.net/).

Melodiel replaces the game's music with your own tracks: a day and night
theme per zone, battle music when you engage, and a boss theme for named
fights — crossfaded, with the game's own BGM silenced while your music plays
and handed back for cutscenes. Formerly named ZoneMusic (melody + Vana'diel);
the design follows ZoneMusic v2.0.2 by MoonRise (Ashita v4), reimplemented
as a Windower addon.

> **No music is included.** Bring your own `.mp3` / `.wav` files — see
> [Naming your music files](#naming-your-music-files). The compiled helper
> (`melodiel_helper.exe`) is also not in this repo; grab it from a release
> asset or build it from `helper/`.

## Features

- **Zone music** — day/night themes switch by Vana'diel time. City districts
  share one track, so walking between districts doesn't restart the music.
  Mog House gets its own day/night theme.
- **Battle music** — solo vs party variants, starting after a short delay
  (default 3s) so chaining mobs doesn't restart the track, with a grace
  period after disengage. `battle_default_solo` / `battle_default_party`
  cover every zone with no specific battle track, so two files give
  full-game battle coverage.
- **Boss themes** — matched by target name, and they also trigger when the
  boss is claimed by your party even if you never engage (Bard/caster).
- **Crossfades and looping** — zone/battle transitions fade; zone tracks
  replay when they finish, with optional per-track loop points
  (`sounds/loops.txt`) and display titles (`sounds/titles.txt`).
- **Engine handoff** — the game's BGM is silenced while a cover plays and
  restored for cutscenes and in zones with no custom track.
- **Focus pause + helper lease** — music pauses when the game window
  loses focus (alt-tab) and resumes when you tab back in. With helper
  1.4 the addon also heartbeats an owner/focus lease every second: if
  the client crashes, hangs, or stalls, the helper pauses both music
  channels and clears Discord presence on its own within 5 seconds.
- **Multibox-safe** — only one client plays music. The focused client owns
  playback; alt-tabbing to another client hands ownership (and the correct
  track for that character) over within a couple of seconds, and swapping
  back resumes the track where you left it instead of restarting it. The
  silent client sends nothing to the helper. `//mel lock on` pins
  ownership to one character so focusing an alt never takes the music over.
- **Now-playing announcements** — the song name prints to chat when a track
  starts (zone-in, day/night change, battle/boss). Toggle with
  `//mel announce off`.
- **Discord Rich Presence** (optional, off by default, new in 1.8.0) —
  your Discord profile shows the current track and zone ("Now playing:
  … / King Ranperre's Tomb", or "Battle: …" in combat, with elapsed
  time). Setup below.
- **In-game browser** (`//mel ui`) — a draggable, clickable panel to browse
  zones/tracks/bosses, preview tracks, and flip settings, with switchable
  skins (`default`, `ffxi`, `xiv`, `ff1`).

## Install

1. Copy the contents of this repo's `addon/` folder into
   `Windower/addons/melodiel/` (so the addon file is
   `Windower/addons/melodiel/melodiel.lua`, with `skins/` and `sounds/`
   beside it).
2. Put `melodiel_helper.exe` in `Windower/addons/melodiel/` (or a `helper/`
   subfolder inside it). The helper is the small companion program that
   actually plays audio — Windower Lua can't call the Windows audio API
   directly, so the addon drives it over UDP on `127.0.0.1:5060`. The addon
   starts it automatically when it isn't running (`//mel helper autostart
   off` if you'd rather start it by hand). Get the exe from a release asset,
   or build it yourself from the source in this repo's `helper/` folder.
3. Put your `.mp3` / `.wav` files in `Windower/addons/melodiel/sounds/`
   using the naming below.
4. In game: `//lua load melodiel` (or add `lua load melodiel` to your
   Windower auto-load / `init.txt`).

### Discord Rich Presence setup (optional, 1.8.0+)

Presence is off by default (opt-in) and needs helper 1.3+ (1.4 for the crash/focus lease). As of
1.8.1 the public Melodiel Discord application id is built in, so
there is no developer-portal setup — just turn it on:

1. **Swap the helper first.** Close the running helper window, replace
   `Windower/addons/melodiel/melodiel_helper.exe` with helper 1.4
   (release asset, or build `helper/`), keeping that exact filename.
   The helper never auto-updates, so this step is by hand. On an older
   helper the addon warns once in chat; music still works, but the
   crash/focus lease needs 1.4.
2. With the Discord desktop app running, in game:
   `//lua reload melodiel`, then `//mel discord on`.
   Check your Discord profile for track + zone + elapsed time.
3. `//mel discord off` disables it, `//mel discord toggle` flips it,
   `//mel discord status` shows the current state.

Notes: only the focused (owner) client publishes presence when
multiboxing, so it follows the character you're actually playing.
Presence clears when you turn it off or unload the addon, and the
helper reconnects on its own if Discord restarts. Prefer your own
Discord application (your own app name/icon on the profile)? Create
one at discord.com/developers/applications and override with
`//mel discord id <application_id>` — optional, most users never
need it. The override is stored in `data/discord_app_id.txt` (not in
`settings.xml` — Windower's config XML mangles 19-digit ids, which
caused load warnings in 1.8.1/1.8.2; fixed in 1.8.3).
`//mel discord id public` clears an override and goes back to the
built-in id.

Optional: `libs/_MelodielHelper.dll` (also a release asset / built from
`helper/`) detects cutscene scores that start client-side with no network
packet, so the cover pauses instead of overlapping them. Without it the
addon still works, falling back to packet-based cutscene detection.
`//mel status` shows whether it's loaded.

## Naming your music files

Drop files in `sounds/` (created on first load if missing), then
`//mel reload`:

| Filename | What it plays |
|---|---|
| `day_<zone>.mp3` / `.wav` | Zone idle theme, daytime (Vana'diel hour 6–17) |
| `night_<zone>.mp3` / `.wav` | Zone idle theme, nighttime (hour 18–5) |
| `battle_<zone>_solo.mp3` / `.wav` | Battle theme when solo |
| `battle_<zone>_party.mp3` / `.wav` | Battle theme when in a party |
| `battle_default_solo.mp3` / `battle_default_party.mp3` | Generic battle fallback for zones with no battle track |
| `day_default.mp3` / `night_default.mp3` | Generic zone fallback (opt-in: `//mel defaultzone on`) |
| `<boss>_battle.mp3` / `.wav` | Boss theme, matched by target name (lowercase, spaces → `_`) |
| `moghouse_day.mp3` / `moghouse_night.mp3` | Mog House theme |

`<zone>` is the zone ID (e.g. `day_100.mp3` = West Ronfaure day theme;
`day_130`/`night_130` = Ru'Aun Gardens). If only one of day/night exists
for a zone it plays for both; same for the battle variants. Specific
zone tracks always win over the generic defaults. Battle defaults are
used as soon as the files exist; day/night defaults stay off until
`//mel defaultzone on`, so uncovered zones keep engine music unless you
opt in. City districts resolve to one canonical zone, so you only
need one file per city: San d'Oria → `day_230`, Bastok → `day_234`,
Windurst → `day_238`, Jeuno → `day_246`, Ronfaure → `day_100`,
Gustaberg → `day_106`, Sarutabaruta → `day_115`.

Boss examples: `behemoth_battle.mp3`, `fafnir_battle.mp3`,
`shadow_battle.mp3` (Shadow Lord).

Loop points go in `sounds/loops.txt`
(`<filename> <start_seconds> [<end_seconds>]` — the intro plays once, then
the region repeats), and display titles in `sounds/titles.txt`
(`<filename> | <title>`). See `addon/README.md` for the full details.

## Commands

`//mel` (also `//melodiel`, or `//zm` as a silent alias):

| Command | What it does |
|---|---|
| `//mel on` / `off` / `toggle` | Enable / disable the addon (off restores engine music) |
| `//mel volume <0-1000>` | Set volume (default 500) |
| `//mel delay <seconds>` | Battle start delay (default 3s) |
| `//mel zone [on\|off\|toggle]` | Turn music on/off for the current zone |
| `//mel defaultzone [on\|off\|toggle]` | Let `day_default`/`night_default` cover every zone (default off) |
| `//mel announce [on\|off\|toggle]` | Print the song name to chat when a track starts (default on) |
| `//mel discord [on\|off\|toggle\|status\|id <application_id>]` | Discord Rich Presence now-playing (default off; `//mel discord on`, app id built in, `id` overrides with your own) |
| `//mel lock [on\|off\|toggle\|status]` | Pin music ownership to this client; other clients never take over on focus (default off) |
| `//mel status` | Zone, current tracks, helper state, and which client owns music when multiboxing |
| `//mel ui` | Toggle the in-game browser (`//mel ui help` for browser keys) |
| `//mel skin [name]` / `//mel skins` | Switch / list browser skins |
| `//mel reload` | Rescan `sounds/` and rebuild the catalog |
| `//mel helper [start\|autostart on\|off]` | Helper status / start it / auto-start toggle |
| `//mel update [auto on\|off]` | Check GitHub for a newer version now / daily auto-check toggle |
| `//mel help` | Command list in chat |

Settings persist per character.

## Auto-update

Melodiel checks GitHub for a newer version once a day, about 15 seconds
after it loads. If one is found, the updated Lua files are downloaded,
syntax-checked, installed (the previous copies are kept beside them as
`.bak` files), and the addon reloads itself. Nothing is printed when
you are already up to date.

- `//mel update` — check right now.
- `//mel update auto off` — turn the daily check off
  (`//mel update auto on` turns it back on). The setting is stored in
  `data/update_state.txt` in the addon folder and shared between
  multibox clients, so only one client checks per day.

Only Lua files auto-update (`melodiel.lua`, `updater.lua`, and the
browser skins). The helper programs (`melodiel_helper.exe`,
`libs/_MelodielHelper.dll`) are never auto-updated — update those by
hand from a release asset. Your `sounds/` folder (music, `titles.txt`,
`loops.txt`) is never touched.

Release checklist (maintainers): bump `_addon.version` in
`addon/melodiel.lua` **and** the `version` line in `update.txt`
together, or clients will not see the update. `update.txt` lists every
auto-updated file as `<path in repo> <path in addon folder>`.

## Repo layout

- `addon/` — the Windower addon (`melodiel.lua`, skins, `sounds/` templates).
  This is what you copy into `Windower/addons/melodiel/`.
- `helper/` — source for `melodiel_helper.exe` and `_MelodielHelper.dll`
  (MinHook vendored under `helper/minhook/`, MIT license).
- `PROTOCOL.md` — the addon↔helper UDP protocol.
- `CHANGELOG.md` — version history.
- `update.txt` — auto-update manifest (version + Lua files to install).
