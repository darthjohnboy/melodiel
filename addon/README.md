# Melodiel for Windower 4 — v1.9.1 (helper 1.4)

Formerly named ZoneMusic; renamed to Melodiel (melody + Vana'diel) for public release.

Dynamic zone / battle / boss music for Final Fantasy XI on Windower 4.
A clean-room port of ZoneMusic v2.0.2 by MoonRise (Ashita v4) — same design,
rewritten as a focused Windower addon.

## What it does

- Plays a different track per zone, switching between **day** and **night**
  themes by Vana'diel time.
- Plays **battle** music when you engage (solo vs party), after a short
  delay so chaining mobs doesn't restart the track.
- Plays a **boss** theme when your current target matches a `<boss>_battle`
  file (e.g. Shadow Lord -> `shadow_battle.mp3`). It also plays the boss
  theme when a boss is **claimed by your party** even if you never engage
  (Bard/caster who only casts) — see `boss_on_party_claim`, on by default;
  turn it off with `//mel ui toggle claim` for exactly v1.5.9 behaviour.
- Silences the game's own music while a cover plays, and hands audio back
  to the game for cutscenes (pauses on event start, resumes on release).
  Starting a cover also silences engine music that is already playing
  (e.g. field music in a zone that has a battle cover but no day/night
  cover), and it resumes when the cover ends.
- Pauses the cover when the game window loses focus (alt-tab) and resumes
  it when you tab back in. Helper 1.4 also takes a 1s owner/focus lease
  heartbeat: client crash/hang/stall pauses music and clears Discord
  presence helper-side within 5s.
- Generic fallbacks: `battle_default_solo`/`battle_default_party` cover
  zones with no battle track; `day_default`/`night_default` cover every
  zone only after `//mel defaultzone on` (off by default).
- Mog House day/night theme (`moghouse_day` / `moghouse_night`).
- Crossfades between zone and battle music, and replays the zone track
  when it finishes.
- City districts share one track (San d'Oria / Bastok / Windurst / Jeuno /
  Ronfaure / Gustaberg / Sarutabaruta), so walking between districts
  doesn't restart the music. Chateau d'Oraguille, Metalworks, Heavens
  Tower and Ru'Lude Gardens keep their own tracks.

## Install

1. Copy this `melodiel` folder into `Windower4/addons/` (so the file is
   `Windower4/addons/melodiel/melodiel.lua`).
2. Put `melodiel_helper.exe` in the `melodiel` folder (next to `melodiel.lua`,
   or in a `helper/` subfolder). The addon starts it automatically when it
   is not running — leave its window open while you play. The addon talks
   to it over UDP on 127.0.0.1:5060. Turn the auto-start off with
   `//mel helper autostart off` if you would rather start it by hand.
3. Put your `.mp3` / `.wav` files in `Windower4/addons/melodiel/sounds/`
   using the naming below.
4. In game: `//lua l melodiel` (or add it to your auto-load list).

## Naming your music files

Drop files in `sounds/` (the folder is created on first load if missing):

| Filename | What it plays |
|---|---|
| `day_<zone>.mp3` / `.wav` | Zone idle theme, daytime (Vana hour 6–17) |
| `night_<zone>.mp3` / `.wav` | Zone idle theme, nighttime (Vana hour 18–5) |
| `battle_<zone>_solo.mp3` / `.wav` | Battle theme when solo |
| `battle_<zone>_party.mp3` / `.wav` | Battle theme when in a party |
| `battle_default_solo.mp3` / `battle_default_party.mp3` | Generic battle fallback |
| `day_default.mp3` / `night_default.mp3` | Generic zone fallback (`//mel defaultzone on`) |
| `moghouse_day.mp3` / `moghouse_night.mp3` | Mog House theme |
| `<boss>_battle.mp3` / `.wav` | Boss theme, matched by target name (lowercase, spaces → `_`) |
| `music<NNN>.mp3` / `.wav` | Scene/cutscene tracks — recorded, not played in Phase 1 |

`<zone>` is the zone ID (e.g. `day_100.mp3` = West Ronfaure day theme; `day_130`/`night_130` = Ru'Aun Gardens).
If only one of day/night exists for a zone, it plays for both. If only
one battle variant exists, it plays for both solo and party.

City districts resolve to one canonical zone, so you only need one file
per city: San d'Oria -> `day_230`, Bastok -> `day_234`, Windurst ->
`day_238`, **Jeuno -> `day_246`** (Port Jeuno), Ronfaure -> `day_100`,
Gustaberg -> `day_106`, Sarutabaruta -> `day_115`.

Boss examples: `behemoth_battle.mp3`, `fafnir_battle.mp3`,
`shadow_battle.mp3` (Shadow Lord). The file name is the boss name
lowercased with spaces as underscores, plus `_battle`.

## Loop points (`loops.txt`)

If a track has a long intro you don't want to hear on every repeat, add a
line to `sounds/loops.txt` (one per track, times in seconds):

```
battle_118_solo.mp3 24.7 203.0
battle_118_party.mp3 24.7 203.0
```

Format: `<filename> <start_seconds> [<end_seconds>]`. The track plays once
from the beginning (the intro), then the region `[start, end]` repeats.
Omit `end` to loop from `start` to the end of the file. Lines starting with
`#` and blank lines are ignored. `//mel reload` re-reads `loops.txt`.

Battle tracks without a loop entry play once and stop when the fight ends;
zone tracks without one restart from the beginning when they finish.

## Track titles (`titles.txt`)

To show a real track name in the in-game browser and `//mel status`
instead of the bare filename, add a line to `sounds/titles.txt`
(one per track):

```
day_246.mp3 | I Am the Sea (Limsa Lominsa Day - FFXIV)
aminon_battle.mp3 | Who Brings Shadow (FFXIV - Hades)
```

Format: `<filename> | <display title>`. Lines starting with `#` and
blank lines are ignored. A file with no entry just shows its filename.
Titles must be plain ASCII. `//mel reload` re-reads `titles.txt`.

## MelodielHelper (cutscene scores)

Some cutscene scores start client-side with no network packet, so no
packet-based addon can see them — the cover would overlap the score.
`libs/_MelodielHelper.dll` fixes that: it hooks the game's `.bgw` file opens
and writes `engine_music.signal` whenever the engine starts a track.
The addon polls that file and pauses the cover when the engine starts a
track it did not silence (a cutscene score), resuming when the engine
goes back to zone music.

The DLL is a Lua 5.1 C module (the same pattern XIPivot uses for its
native half) — it calls no Lua functions and links against no Lua
library, so it loads in Windower's LuaCore without an import library.
It is 32-bit (FFXI is a 32-bit process) and uses MinHook (vendored in
`helper/minhook/`, MIT license) because Detours is MSVC-only.

Optional: if the DLL fails to load, the addon still works — it just
falls back to packet-only cutscene detection. `//mel status` shows
whether MelodielHelper is loaded and active.

## Commands (`//mel`, `//melodiel`, or `//zm` as a silent alias)

| Command | What it does |
|---|---|
| `//mel on` / `off` / `toggle` | Enable / disable the addon (off restores engine music) |
| `//mel volume <0-1000>` | Set volume (default 500) |
| `//mel delay <seconds>` | Battle start delay (default 3s) — how long after engaging before battle music starts |
| `//mel zone [on\|off\|toggle]` | Turn music on/off for the current zone |
| `//mel defaultzone [on\|off\|toggle]` | Generic day/night default covers every zone (default off) |
| `//mel lock [on\|off\|toggle\|status]` | Pin music ownership to this client; other clients never take over on focus (default off) |
| `//mel status` | Show zone, current tracks, helper state |
| `//mel ui` | Toggle the in-game browser panel (draggable; see below) |
| `//mel ui toggle claim` | Turn boss-on-party-claim on/off (on by default) |
| `//mel skin [name]` | Switch the browser skin (`default` \| `xiv` \| `ffxi` \| `ff1`); no argument shows the current skin. The file is re-read from disk, so an edit takes effect immediately |
| `//mel skins` | List available browser skins (re-scans `skins/`) |
| `//mel reload` | Rescan `sounds/` and rebuild the catalog |
| `//mel helper` | Helper status (connected/down, auto-start, exe path) |
| `//mel helper start` | Start `melodiel_helper.exe` now |
| `//mel helper autostart on\|off` | Turn helper auto-start on/off (on by default) |
| `//mel help` | This list |

Settings persist per character.

## In-game browser (`//mel ui`, Phase 3)

Windower 4 has no ImGui, so the browser is a draggable text panel driven
by `//mel ui` commands:

| Command | What it does |
|---|---|
| `//mel ui` | Toggle the browser panel open/closed |
| `//mel ui <tab>` | Switch tab: `now` \| `zones` \| `tracks` \| `bosses` \| `settings` |
| `//mel ui next` / `prev` | Move the selection down/up (wraps) |
| `//mel ui <n>` | Jump to item n |
| `//mel ui search <text>` | Filter zones by name or id (empty clears) |
| `//mel ui play` | Preview the selected track (plays it; normal music is suspended) |
| `//mel ui stop` | Stop the preview, resume normal music |
| `//mel ui toggle <name>` | Flip a setting: `zone` \| `battle` \| `replay` \| `fade` \| `event` \| `unfocus` \| `claim` \| `defaultzone` \| `lock` |
| `//mel ui help` | Browser commands |

- **Now** — current zone, what's playing, status (engaged/cutscene/focus/handoff), volume, helper and MelodielHelper state, loop info.
- **Zones** — zones with tracks (D day, N night, B battle), `*` marks the current zone. Search finds any zone by name or id to check its coverage.
- **Tracks** — every track in `sounds/` by kind, with its zone/boss and loop region.
- **Bosses** — boss battle tracks (`<boss>_battle.mp3`).
- **Mog House** — `moghouse_day.mp3` / `moghouse_night.mp3`. Plays instead of the
  city track while you are inside your Mog House (detected via
  `windower.ffxi.get_info().mog_house`). Falls back between day/night like
  a zone track.
- **Settings** — volume, battle delay, fade, and all toggles with their commands.

Tabs are clickable — click a tab name to switch to it. List rows are
clickable too: click a row to select it; click a **track** or **boss**
row to preview its track; click a **zone** row to open that zone's
tracks (the Tracks tab then shows only that zone — click the Tracks tab
again to show all tracks); click a **setting** row to toggle that
setting (on the two-settings lines, the left half toggles the first
setting and the right half the second). The words **play** and **stop**
in the help line at the bottom are clickable: play previews the
selected track, stop ends the preview. A click is a press-and-release
in one spot — dragging the panel (press, move, release) moves it and
never fires a click, so drag from anywhere in the panel, rows included.
Clicks inside the panel are consumed, so they never reach the game;
clicks outside the panel pass straight through to the game. The panel
position persists (drag it where you want it). While a preview plays,
normal track selection is suspended; stopping the preview (or closing
the panel) hands music back to the normal selection.

### Browser skins (`//mel skin <name>`)

The browser panel can be skinned — same skin system as the stats addon,
same field names, so a skin's look is portable between the two. Skins
live in `skins/`, one file per skin; `//mel skin <name>` switches
immediately and re-reads the file from disk (hot reload), `//mel skins`
lists them. Any field a skin omits falls back to the `default` skin's
value, and a malformed skin file falls back with a chat warning, never
a crash. See `skins/README.md` for the full field list and how to make
your own. Shipped skins (all left-aligned by default; set
`text_align = 'center'` in a skin file to center it):

- **default** — the v1.6.0 look: Consolas 12, black bg, yellow title,
  green selection, square corners, no border, no picture.
- **xiv** — FFXIV-window look: dark blue-grey panel, muted gold 2px
  border, background picture, rounded corners.
- **ffxi** — native FFXI-window look: dark navy panel, Times New Roman,
  pale blue-white 2px border, background picture, rounded corners.
- **ff1** — classic Final Fantasy I menu: deep blue panel, white 2px
  border, Courier New 8-bit-style text, background picture, rounded
  corners. For the authentic 8-bit font, install the free "Press Start
  2P" font (Google Fonts) and set `font = 'Press Start 2P'` in the skin.

Click targets follow the skin: they are computed from the same layout
the render uses, so they move with the panel and resize with the skin's
font size, padding and alignment.

## How it works (short version)

- Track selection runs from the `prerender` tick (every 0.5s). The addon
  owns all timing; the helper only plays what it is told.
- The helper (`melodiel_helper.exe`) owns the Windows MCI calls — Windower 4
  Lua cannot call `winmm.dll` directly. The addon sends it `PLAY` /
  `STOP` / `PAUSE` / `RESUME` / `VOLUME` / `STATUS` over UDP.
- The addon zeroes the engine's BGM slots in the 0x00A zone-in packet
  for zones it covers, blocks the server's 0x05F music changes while a
  cover plays, and injects 0x05F to silence/restore the engine around
  cutscenes.
- Cutscenes: 0x034 (event start) pauses the cover after a 1.5s debounce
  (brief events never pause it); 0x052 (event release) resumes it. NPC
  talk (0x032) never pauses.

## Limits (by design)

- No voice ducking, fishing, chocobo, or low-HP music.
- No Shadow Lord phase-2 auto-switching or Tenzen special-casing — the
  `shadow_battle` file plays for the Shadow Lord fight.
- Battle tracks are not replayed if they end mid-fight (zone tracks are).

## Troubleshooting

- **"melodiel_helper.exe is not responding"** — the addon starts the helper
  itself when it is not running (auto-start is on by default). If it
  still cannot start it, check that `melodiel_helper.exe` is in
  `addons/melodiel/` or `addons/melodiel/helper/` — `//mel helper`
  shows where the addon looked. If you turned auto-start off
  (`//mel helper autostart off`), start `melodiel_helper.exe` by hand; the
  addon re-checks every 10s and picks it up once it is running.
- **No music in a zone** — check the file name (`day_<zone>` with the
  right zone ID), then `//mel reload`. `//mel status` shows what the
  addon thinks is playing.
- **Game music plays over the cover** — fixed in v1.0.1: starting a cover
  now silences engine music already playing, and it resumes when the cover
  ends. If you still hear both at once, tell me the exact `//mel status`
  lines.
- **Music keeps playing when alt-tabbed** — fixed in v1.0.1: the cover
  pauses when the game window loses focus and resumes when you tab back
  in. (There is no setting to turn this off yet.)
- **A cutscene is silent** — the engine's resident track is restored
  on cutscene start from the IDs captured at zone-in. If you loaded the
  addon mid-zone (no zone-in yet), there is nothing to restore; zone
  once and it works.
- **No music in a zone with no custom track** — fixed in v1.5.1: zoning
  from a covered zone to an uncovered one used to leave the engine's
  music silenced (the zone-out handler cleared the playing state, so the
  restore was skipped). The addon now tracks the silenced state across
  zone changes and restores the new zone's own music.
- **Songs restart on zoning** — fixed in v1.5.2: the zone-out handler
  used to stop the cover tracks, so the next selection tick re-played
  the track from the beginning — both during the black loading screen
  and again on zone-in to a zone with the same track. The cover now
  keeps playing through the zone change; the next tick only switches
  tracks if the new zone actually wants a different file.
- **No music in an uncovered zone (e.g. Qufim)** — fixed in v1.5.3, two
  causes. (1) The engine-signal poll re-silenced the engine's own zone
  music every 2s whenever it saw a resident track, even with no cover
  playing — undoing the restore. It now only re-silences while a cover
  is actually playing. (2) The stop-fade was restarted on every 0.5s
  selection tick, so the 1.5s fade never completed and the track name
  stayed stuck (e.g. "Fisherman's Horizon" in Qufim). stop_alias now
  leaves an already-running stop-fade alone.
- **No music in Qufim (day/night 0 in 0x00A)** — fixed in v1.5.5. The
  status line showed the cause: Qufim's saved engine BGM is day 0,
  night 0, solo 101, party 103 — the 0x00A carries 0 for day/night,
  so Qufim gets its field music from the server via 0x05F after
  zone-in. Two things were breaking that: (1) the addon blocked
  every server 0x05F for slots 0-3 while any cover was playing, so
  the 0x05F starting Qufim's music was dropped during the fade-out;
  it now only blocks a 0x05F when the current zone actually has a
  cover for that slot (day/night cover for slots 0/1, battle cover
  for slots 2/3). (2) restore_engine_music() injected the saved 0
  (track 0 is silence in Lua, 0 is truthy, so the old `if x then`
  check passed it through); it now skips track 0, as does the
  cutscene engine_restore(). v1.5.6: the 0x05F cover check in v1.5.5
  used get_info().zone, which can still report the PREVIOUS zone
  when the server's 0x05F arrives in the same burst as the 0x00A —
  so zoning Mhaura (has a cover) -> Qufim (does not) still blocked
  Qufim's music. The addon now tracks the zone from the last 0x00A
  it saw itself (zone_from_packet) and the 0x05F handler uses that
  first.
- **Track 0 is not silent after a cutscene** — the engine-silence
  track ID (0) may not be silent on every client build; this is a
  known live-test item.
- **Game music plays under the cover after login** — fixed in v1.5.9. The
  login 0x00A can arrive before the addon is ready, so the engine's area
  music was already playing when the cover started, and the one silence
  injection on cover start was never re-issued. The addon now re-silences
  at +1/+3/+5/+7s after a cover starts and after login, blocks the
  server's music change during the first 15s after login even before the
  cover has started, and no longer misreads the login zone's own music as
  a cutscene score when the login 0x00A was missed.
