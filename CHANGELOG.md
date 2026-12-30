# Melodiel changelog

## v1.9.3 - 2026-12-30: lock music to one client (Lua only)

- `//mel lock on` pins music ownership to that character: other
  clients never take over when focused, and the locked client
  reclaims ownership even while unfocused. Focus-pause still
  applies, so locked music pauses while another window is focused
  and resumes (at the saved spot, v1.9.2) when you tab back -- it
  just never switches to an alt's track. `//mel lock off` releases
  it; `//mel lock status` / `//mel status` show the lock. Also in
  the browser Settings tab (`//mel ui toggle lock`).
- The pin is a shared heartbeat file in `%TEMP%` refreshed by the
  locked client; if that client unloads or crashes it goes stale
  in 6 seconds and normal focus-following ownership resumes, so a
  forgotten lock cannot silence music for good. First lock wins:
  a second client's saved lock does not overwrite a fresh pin
  (running `//mel lock on` there forces it).

## v1.9.2 - 2026-12-30: track position resumes across client swaps (Lua only)

- Swapping clients used to restart the track from the beginning: the
  new owner STOPs both aliases and selection re-PLAYs. The owner now
  estimates each track's position (advanced only while the helper
  reports it playing, so focus/cutscene pauses do not count), saves
  it to `%TEMP%\melodiel_resume.txt` every few seconds and on losing
  ownership / unload, and the first track after a takeover resumes
  at the saved spot (within about a second) instead of restarting.
  Reloading the addon resumes at the same spot too.
- Saved spots expire after 30 minutes and are used once per swap, so
  returning to a zone later or re-pulling a boss still starts the
  track from the top. Inside a loop region the proper loop start is
  restored at the first loop crossing; a track with no loop region
  loops its remaining tail until the next track change.

## v1.9.1 - 2026-12-30: lease-owned ERR spam fixed (Lua only, helper 1.4 unchanged)

- After a multibox takeover or reload, the new instance owns the lock
  file and starts playing, but the previous instance id's focused
  helper lease stays live for up to 5s, so the helper answered every
  1s lease heartbeat with `ERR lease owned` and the addon printed
  each one in chat. That reply is now suppressed as an expected
  transient; a warning prints (once a minute) only if it persists
  past 7s, meaning another client genuinely holds the lease.
- Unloading the owner now releases the helper lease first
  (`LEASE <id> 0 1`), so a reload/next owner is accepted immediately
  instead of waiting out the old lease.
- Other helper `ERR` lines dedupe to once a minute per message.

## v1.9.0 - 2026-12-25: helper 1.4 lease + generic fallbacks

- **Helper 1.4 (manual exe swap, never auto-updates):** owner/focus
  lease heartbeat every second. If the client crashes, hangs, or
  stalls (prerender stops), the helper pauses both aliases and clears
  Discord presence within 5s on its own. Unfocused lease pauses too;
  a focused lease resumes only lease-paused aliases. Explicit PAUSE
  is latched separately until RESUME. Old helpers warn once in chat
  and keep working without the lease (addon only sends LEASE after
  PONG proves helper >= 1.4; the PONG version parse is also fixed).
- Helper hardening: strict path validation (absolute .mp3/.wav, no
  quote/control chars, must exist), strict numeric parsing, alias
  parse no longer reads uninitialized memory, Discord pipe I/O is
  async (overlapped) so a hung Discord cannot stall audio, and
  Discord READY/ERROR replies are parsed/logged instead of discarded.
- **Generic battle fallback:** `battle_default_solo` /
  `battle_default_party` cover every zone with no specific battle
  track (specific tracks and boss themes still win; engine battle
  slots are silenced accordingly).
- **Generic zone fallback (opt-in):** `day_default` / `night_default`
  cover every zone only after `//mel defaultzone on` (default off, so
  uncovered zones keep engine music). Browser shows d/n/b for generic
  coverage; Settings tab + `//mel ui toggle defaultzone` included.
- Ru'Aun Gardens (130) titles synced into the shipped titles.txt
  template (Leftherian Archipelago). README/addon README refreshed
  (addon README was stale at v1.7.0 and claimed no Mog House music).

## v1.8.5 - 2026-12-25: audit fixes (Lua only, helper 1.3 unchanged)

- Auto-updater: the daily-check throttle never loaded its timestamp
  (state parser missed the underscore in `last_check`), so every load
  did a blocking update check. Fixed; failed checks no longer claim
  the day, unknown `//mel update` options error instead of updating,
  and a failed install rolls back instead of half-installing.
- Helper death is now detected (12s of silence): warns, auto-restarts,
  and resyncs playback + Discord on reconnect. Old helper versions
  warn once. `//mel helper start` no longer refuses on a stale state.
- Multibox takeover stops both channels and clears Discord presence
  before starting, so the previous client's loop/presence cannot
  linger underneath.
- Preview ends when the track finishes (no more looping forever),
  clears on disable/logout/ownership loss, and refuses on a
  non-owner client.
- Focus checks fail closed: unknown focus means paused, not playing.
- Discord presence clears while disabled, logged out, helper down,
  or paused unfocused; saving a custom app id no longer silently
  turns presence on.
- Missing skin background/border PNGs fall back silently (PNGs are
  not shipped; existing installs keep theirs).
- Tick errors surface in chat (rate-limited) instead of silent
  no-music.

## v1.8.4 - 2026-12-24: unfocused playback after multibox takeover fixed

- Music could keep playing while no game window was focused after
  ownership moved between clients. The new owner forgot the previous
  client's track, so its focus check never told the helper to pause
  what was already playing. Taking over while unfocused now pauses
  playback immediately, and the focus check pauses both music
  channels whether or not this client started the current track.
  Helper 1.3 unchanged.

## v1.8.3 - 2026-12-23: Discord app id out of config settings entirely

- 1.8.2's fix did not take: the rounded numeric id sat in the
  `global` section of `settings.xml`, `config.load` merges it into the
  string default and warns before any migration code runs, and
  `config.save` only writes character-section diffs, so the bad global
  entry was never rewritten and the warning repeated on every reload.
- The id is no longer a config setting at all. The public Melodiel id
  is a constant in the Lua; a custom override
  (`//mel discord id <application_id>`) is stored as plain digits in
  `data/discord_app_id.txt`, and `//mel discord id public` clears it.
  With no default to merge against, a stale `discord_app_id` entry in
  an old `settings.xml` is inert and no longer warns. An exact custom
  id left in settings by 1.8.0-1.8.2 is rescued into the override file
  on load; an already-rounded numeric one cannot be recovered and
  falls back to the public id. Status now reports the id as
  `public (built in)` or `custom`. Helper 1.3 unchanged.

## v1.8.2 - 2026-12-23: Discord app id settings warning fixed

- Fixes the load warnings "Could not safely merge values for
  'global/discord_app_id' ... got number (1.5854738677182e+18)" and
  "Mismatched setting types for key 'discord_app_id'". Windower's
  config XML parses a bare digit string back as a Lua number, rounding
  the 19-digit id and mismatching the string default. The id is now
  stored prefixed (`id:<digits>`), coerced on every save, and existing
  settings are migrated once on load: an exact digit string is kept, an
  empty or already-rounded numeric value falls back to the public
  Melodiel id (re-run `//mel discord id <application_id>` to restore a
  custom app). No behaviour change otherwise; helper 1.3 unchanged.

## v1.8.1 - 2026-12-23: public Discord app id built in

- The public Melodiel Discord application id is now the default, so
  Rich Presence is just `//mel discord on` - no developer portal,
  no per-user application. Still off by default (opt-in);
  `//mel discord on|off|toggle|status` unchanged, and
  `//mel discord id <application_id>` still overrides with your own
  app if you want your own name/icon. Settings saved by v1.8.0 with
  an empty id are filled in automatically. Helper 1.3 still required
  (swap by hand, as in 1.8.0).

## v1.8.0 - 2026-12-23: Discord Rich Presence (helper 1.3)

- Optional Discord Rich Presence: profile shows current track
  (details), zone (state), and elapsed time. Off by default until an
  application id is set: discord.com/developers -> New Application
  "Melodiel" -> copy Application ID -> `//mel discord id <number>`.
  Toggle `//mel discord on|off`, check `//mel discord status`.
- Helper 1.3 does the Discord IPC named-pipe work
  (`discord-ipc-0`..`9`, handshake + `SET_ACTIVITY`, auto-reconnect if
  Discord restarts, clear on unload/off). Lua sends one tab-separated
  `DISCORD` line over the existing UDP channel on track/zone change;
  owner-only, so multibox presence follows the focused client.
- Auto-update delivers the Lua only, as always: **swap in helper 1.3
  by hand** (close the old helper window, replace
  `melodiel_helper.exe`, reload) or presence commands just error in
  chat and music keeps working.

## v1.7.8 - 2026-12-20: GitHub auto-update

- New shared `updater.lua` beside `melodiel.lua`: checks the
  `update.txt` manifest in the GitHub repo once a day (~15s after
  load) and installs newer Lua files (`melodiel.lua`, `updater.lua`,
  browser skins), keeping the previous copies as `.bak` files, then
  reloads the addon. Downloads are syntax-checked before anything
  live is touched; a lock file keeps multibox clients from updating
  over each other.
- `//mel update` checks immediately; `//mel update auto off` / `on`
  toggles the daily check.
- Lua only: the helper exe/dll are never auto-updated, and `sounds/`
  (music, `titles.txt`, `loops.txt`) is never touched.

## v1.7.1 — 2026-12-10: browser panel sizing + click fix

Both reported v1.7.0 bugs, same root cause, both in the `//mel ui`
browser only — no music-logic changes.

**Root cause (unified).** v1.7.0 sized the panel and placed every click
target from `ui.char_w` / `ui.line_h`, measured once on a hidden temp
primitive (`'X'` x10 via `windower.text.get_extents`). In game those
temp numbers come back ~15–20% SMALLER than the same font/size renders
on the panel itself (John's screenshots: text runs ~105px / ~23% past
the panel's right edge, and the last help lines fall below the bottom
border). So the panel came out too narrow AND every hit row sat above
its rendered line — clicks never landed on anything. The skin files
and colors were verified correct (xiv/ff1 map to the right visuals);
no stale-skin or load-ordering bug. A swallowed mouse-up was ruled out
by reading the real `texts.lua`: its handler's first line is
`if blocked then return end`, which only makes sense if Windower
dispatches the event to later handlers with `blocked` set — the up IS
delivered, with `blocked=true`, and Melodiel already ignores `blocked`.
The v1.7.0 harness could not catch this: its stub made the temp
measurement exactly equal to the panel render, and it passed
`blocked=false` for every mouse event.

**Fix.** After the panel text is set, `ui_render` measures the panel's
OWN rendered extents (`ui.panel:extents()` — `texts.extents`, i.e.
`windower.text.get_extents` on the panel's own primitive: same font,
size, text and color codes as the render) and sizes the panel from
that, taking the larger of measured / analytic so the frame always fits
the text, with a guard against the `\cs()` counting quirk (some builds
count the color codes as characters: a measurement past 1.4x the
temp-measured longest line is rejected). `ui.char_w` / `ui.line_h` are
calibrated to the true rendered metrics, and the column hit ranges are
converted from character offsets to pixel offsets (each hit's visible
prefix measured on a temp primitive at the panel's font/size, scaled by
content width / temp longest-line width, clamped 0.5–2.0). Rows are
full-width, so only their y matters. If any measurement fails, the
click code falls back to the calibrated char math. `mel_measure_font`
(the temp measurement) stays as the fallback / initial value. All four
skins stay left-aligned by default.

Harness: `tests/harness_skins.lua` now (n) checks every skin/tab fits
its rendered text (inside-edge clicks swallowed, outside clicks pass
through, bottom edge too), clicks land with `blocked=true` on both
down and up (the texts library claiming the drag), and the rightmost
tab + a settings-row click land on the true rendered positions in
default and ff1. The texts stub's panel extents deliberately run ~20%
wider / ~19% taller than the temp measurement, reproducing the real
divergence, and the mouse driver reproduces the real texts blocking.
70/70 pass. Control run: the same harness against v1.7.0 fails 17
checks, including the click and fit checks — it reproduces both
reported bugs on the old code.

## v1.7.0 — 2026-12-10: browser skins + clickable UI

Two things, both in the `//mel ui` browser only — no music-logic
changes (track selection, helper/UDP, loops, party-claim boss music,
login-silence retries, engine silencing, volume/fade/delay, and every
existing command behave exactly as in v1.6.0).

**Skins.** The browser panel gets the same skin system as the stats
addon: skins are Lua files in `skins/`, one per skin, any omitted field
falling back to the `default` skin's value, a malformed skin falling
back with a chat warning, never a crash. `//mel skin <name>` switches
immediately and re-reads the file from disk (hot reload); `//mel skins`
lists available skins (re-scanning the folder); `//mel skin` with no
argument shows the current skin. The choice persists in the settings.
Shipped skins: `default` (the v1.6.0 look exactly — Consolas 12, black
bg alpha 200, no border, no picture, square corners), `xiv` (dark
blue-grey, muted gold 2px border, background picture, rounded
corners), `ffxi` (dark navy, Times New Roman, pale blue-white 2px
border, background picture, rounded corners), `ff1` (deep FF blue,
white 2px border, Courier New 8-bit-style text, background picture,
rounded corners). All four ship **left-aligned** — the browser reads
best that way; `text_align = 'center'` (or `'right'`) is an option in
any skin file. Field names match stats wherever they apply (font,
val_size, pad, bg, palette, border_color/size, background_image,
image_alpha, corner_radius, text_align, title_color, show_title, plus
the accepted-but-unused stats fields), so a skin's look is portable
between the two addons. `skins/_template.lua.example` + `skins/README.md`
document every field. The border is four thin `images`-library edge
prims tinted from a 1×1 white PNG (Windower text has no native border);
rounded corners use a tinted rounded-rect fill PNG plus quarter-circle
arc PNGs for the border, and rounded background pictures. The
background pictures are the same PNGs stats ships, so the two addons
match.

**Clickable UI.** The browser panel is clickable now, using the same
actions the keyboard commands already run. Click a tab name to switch
to it; click a list row to select it; click a track or boss row to
preview its track; click a zone row to open that zone's tracks (the
Tracks tab then shows only that zone — clicking the Tracks tab again
clears the filter); click a setting row to toggle that setting (on the
two-settings lines — Zone/Battle music, Idle replay/Pause on event —
the left half toggles the first setting, the right half the second);
click the words `play` / `stop` in the help line to preview / stop the
preview. The panel's help line now also says "Click tabs/rows to
select, tracks to play".

How clicks work (verified against the Windower Lua wiki, Events):
`windower.register_event('mouse', function(type, x, y, delta,
blocked))` — type 1 = left down, 2 = left up, 3 = left double-click.
Returning `true` blocks the event from the game. A click is decided on
the UP, not the down: the down and up must land within 5px of each
other and within 0.5s, otherwise the user was dragging the panel and
no click fires. This matters because the texts library (required first,
so its handler runs first) claims every down inside the panel for
dragging and blocks it from the game — the old handler bailed out on
`blocked` and so never saw a down inside the panel at all; this one
records the down regardless of `blocked` and acts on the up. Click
targets are computed from the same layout the render uses (the recorded
`ui.tab_hits` / `ui.row_hits` / `ui.help_hits`, the panel's live
position, and the measured `ui.char_w` / `ui.line_h`), so they move
with the panel and respect the skin's font size, padding and alignment.
A double-click is ignored as an event (the down/up pair already fired
the single-click action) and a same-element re-click within 0.4s is
debounced, so double-clicking a setting row does not toggle it twice.
Clicks inside the panel but on no element (title, divider, blank line)
are swallowed so they don't reach the game; clicks outside the panel,
and all clicks while the panel is closed, pass through untouched.

Harness: `tests/harness_skins.lua` now covers the clicks too — (i)
tab/track/boss/zone/setting/play/stop clicks, (j) outside clicks pass
through unblocked, (k) a drag moves the panel and fires no click, (l)
targets follow a dragged panel and all four skins' font/padding (plus
a center-aligned skin), (m) clicks while closed do nothing. 66/66 pass
(skins (a)–(h) plus clicks (i)–(m)). The harness also now stubs
`_addon`, `T`, `tables`/`pack`, and loads the real `loops.txt` /
`titles.txt` formats (space-separated loops, pipe-separated titles).

## v1.6.0 — 2026-12-08: boss music on party claim (Bard/caster)

John plays Bard on Aminon and never engages — he just casts — so the
Aminon boss theme (`aminon_battle.mp3`, "Who Brings Shadow") never played:
boss music only triggered off the engaged target.

New: when a mob whose name matches a `<boss>_battle` file is claimed by a
member of the player's party (including the player), its boss theme plays
on the battle alias even if the player is not engaged. This supplements
engagement-based boss music, it does not replace it: either an engaged
boss target or a party-claimed boss starts the track. Boss tracks only —
a claimed non-boss mob never triggers it, and zone battle music still
needs engagement.

How claim detection works (verified against the Windower Lua wiki):
- Mob tables from `windower.ffxi.get_mob_array()` carry `claim_id`, the
  server id of the claimer (0 = unclaimed).
- Party member ids come from `windower.ffxi.get_party()` (`p0`-`p5` own
  party, `a10`-`a15` / `a20`-`a25` alliance; each member's `.mob.id`) plus
  the player's own id from `get_player().id`. Trusts are party members,
  so a trust's claim counts too.
- The scan runs once per selection tick (0.5s) only while not engaged and
  only when the catalog has boss files; the claim is checked before the
  name is normalised, so the string work only runs for the few mobs the
  party actually has claimed.
- When the claim ends (boss dead / claim lost) the track gets the same
  2s end grace as a disengage, then falls back to the zone track.
- `check_battle_loop()` now also runs while a claimed-boss track is
  playing, so the track loops instead of playing once and going silent.
- New setting `boss_on_party_claim` (default on); `//mel ui toggle claim`
  turns it off for exactly v1.5.9 behaviour.

Also fixed (found by the harness, pre-existing): `in_party()` looked for
`party1`/`party2`/`party3` sub-tables, which `get_party()` does not
return, so it always said solo and `battle_track_for` always picked the
solo battle variant even in a party. It now counts the `p0`-`p5` /
`a10`-`a25` members. (In Sortie this was invisible: solo and party use
the same file.)

Verified in a Lua 5.1 sandbox harness (`tests/harness_claim.lua`) that
loads the real file and drives the prerender tick with a fake clock and
a fake helper: 23/23 pass, including party-member claim -> boss track,
outsider/unclaimed/non-boss claim -> zone track, engaged target ->
boss track (unchanged), claimed-boss track loops while unengaged
(PLAYLOOP with the loops.txt region), claim ends -> 2s grace -> zone
track, setting off -> v1.5.9 behaviour, and solo -> solo battle variant.
A v1.5.9 control run fails exactly the claim scenarios (9 failures).

## v1.5.9 — 2026-12-08: game music no longer plays under the cover after login

Bug: on login, the Melodiel cover track started but the game's vanilla area
music kept playing underneath it. Zone changes were fine.

Root cause (three gaps, all in the login path):
1. `engine_silence()` fired exactly once per cover start and was never
   re-issued. On login the engine's area music can already be playing
   (the login 0x00A races the addon load, so its BGM slots are never
   zeroed), and a single track-0 injection that lands while the client is
   still loading the zone — or one the engine re-asserts — leaves both
   tracks playing. The v1.5.8 code had no retry.
2. If the same track was already playing before logout, `apply_want()`
   no-ops (same file) and never silences at all on re-login.
3. The safety nets were blind on login: `poll_engine_signal()`'s 2s
   re-silence compares against `saved_bgm`, which is empty when the login
   0x00A was missed — so the vanilla track was never recognised as
   resident (and would instead be misread as a cutscene score, pausing
   the cover). And the 0x05F block only engaged once a cover was playing,
   so a server 0x05F in the login burst went straight through.

Fix (all in `melodiel.lua`, no helper/DLL change):
- Silence retries: when a cover starts, re-silence at +1/+3/+5/+7s while
  a cover is playing, then stop. (`arm_silence_retries()` /
  `check_silence_retries()`, driven by the prerender tick.)
- New `windower.register_event('login', ...)` handler (Windower does fire
  `login`): resets the packet zone, forces an immediate re-selection, and
  arms the silence retries — covers the re-login same-track no-op too.
- 0x05F block widened for the first 15s after login: blocks a server
  music change for a covered slot when the helper is up, even before the
  cover has started. Gated on `helper_ok` so a dead helper can't leave
  the zone silent; the slot-cover check is still the Qufim guard, so
  zones without a cover for that slot still get their music.
- Signal poll: until the first 0x00A has been captured since load, an
  engine track opening while a cover plays is treated as the zone's own
  music (re-silence) instead of a cutscene score (handoff). Normal
  cutscenes are unaffected — they arrive via 0x034, not this signal.

Verified in a Lua 5.1 sandbox harness (Windower API stubs) that loads the
real file and drives login / ticks / packets / the engine signal:
- v1.5.8 control: exactly 1 silence in 10s after login (the bug).
- v1.5.9: 5 silences (start + 4 retries); uncaptured-BGM engine track
  re-silences with no handoff; 0x00A zeroing intact; resident track
  re-silences after capture; non-resident track still hands off;
  covered-zone 0x05F blocked during the login window with no cover
  playing, uncovered-zone 0x05F not blocked, window expires after 15s.

Also in this release: `sounds/loops.txt` and `sounds/titles.txt` in the
zip are synced to the current masters (Sortie orchestral Magus loop
149.1-227.0 and Besieged Four Fiends zone-51 entries); the v1.5.8 zip
shipped the older copies.

## v1.5.8 — 2026-12-06: rename ZoneMusic -> Melodiel
## v1.5.6 — 0x05F cover check uses zone_from_packet (Qufim fix)
## v1.5.5 — Qufim day/night 0 in 0x00A fix
## v1.5.3 — uncovered-zone silence fixes
## v1.5.2 — songs restart on zoning fix
## v1.5.1 — no music in uncovered zone after zoning fix
## v1.0.1 — starting a cover silences engine music already playing
