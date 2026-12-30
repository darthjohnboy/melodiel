-- ==========================================================================
-- melodiel — dynamic zone / battle / boss music for Final Fantasy XI
--   on Windower 4.
--
-- Formerly named ZoneMusic; renamed to Melodiel (melody + Vana'diel) for
-- public release. The design (track selection, city canonicalization,
-- packet silencing, cutscene handoff, fades, idle replay) follows the
-- original v2.0.2 by MoonRise (Ashita v4); the implementation is
-- a fresh, focused Windower addon, not a transliteration of the 6,505-line
-- original.
--
-- Audio playback lives in the companion helper (melodiel_helper.exe),
-- which owns the Windows MCI calls. Windower 4 Lua has no FFI and cannot
-- call winmm.dll directly, so this addon drives the helper over UDP
-- (127.0.0.1:5060, one ASCII line per datagram). See PROTOCOL.md.
--
-- Phase 1 scope (what this file does):
--   * Filename-driven catalog: day_<zone>.mp3/.wav, night_<zone>.mp3/.wav,
--     battle_<zone>_solo / battle_<zone>_party, battle_default_solo/party
--     (generic battle fallback), day_default/night_default (optional
--     generic zone fallback, //mel defaultzone on), <boss>_battle,
--     moghouse_day / moghouse_night (Mog House theme, via get_info().mog_house),
--     music<NNN> (recorded, not played in Phase 1).
--   * City canonicalization (same groups as the original, Jeuno -> 246).
--   * Track selection: zone idle (day/night by Vana'diel hour), battle
--     (solo/party, 3s engage delay), boss themes by target name.
--   * Packet silencing: zero the engine BGM slots in 0x00A, block 0x05F
--     music changes while a cover plays, inject 0x05F to silence/restore
--     the engine around cutscenes.
--   * Cutscene handoff (packet-based only): 0x034 pauses the cover after a
--     1.5s debounce, 0x052 resumes it. 0x032 (NPC talk) never pauses.
--   * Crossfades (repeated VOLUME commands from the prerender tick) and
--     idle replay (STATUS poll, re-PLAY the zone track when it finishes).
--   * Commands: //mel on|off|toggle|volume|zone|status|reload|help.
--
-- Phase 1 deliberately leaves OUT: MelodielHelper / engine-music signal file
-- (Phase 2), the ImGui browser (Phase 3, command-only config here), voice
-- ducking, fishing / chocobo / Mog House music, low-HP music, Shadow Lord
-- phase-2 auto-switching and Tenzen special-casing.
-- ==========================================================================

_addon.name = 'melodiel'
_addon.author = 'Bruno'
_addon.version = '1.9.3'
_addon.commands = {'mel', 'melodiel', 'zm'}

require('tables')
local config = require('config')
require('pack')
local socket = require('socket')
local texts = require('texts')
-- Zone names for the browser (res.zones). Guarded: if the resources
-- library is unavailable the browser falls back to "Zone <id>".
local res = nil
pcall(function() res = require('resources') end)

-- ================================ settings ================================

local defaults = T{
    enabled = true,
    volume = 500,               -- 0-1000 (Melodiel default 500)
    battle_delay = 3.0,         -- seconds after engaging before battle music starts
    idle_replay_delay = 0,      -- seconds of silence before replaying a finished zone track
    enable_battle = true,
    enable_zone = true,
    boss_on_party_claim = true, -- play a boss theme when the boss is claimed
    -- by the player's party, even if the player is not engaged (Bard /
    -- caster who only casts). Boss tracks only; zone battle music still
    -- needs engagement. Turn off for exactly v1.5.9 behaviour.
    enable_idle_replay = true,
    enable_fade = true,
    fade_duration = 1.5,        -- seconds
    pause_on_event = false,     -- pause the cover for cutscenes (0x034); off by
    -- default because NPC menus also send 0x034 and the pause is wrong
    -- there; real cutscene scores are caught by MelodielHelper (.bgw) instead.
    pause_on_unfocus = true,    -- pause the cover when the game window loses focus
    announce_track = true,      -- print the song name to chat when a track starts (v1.7.7)
    discord = false,            -- Discord Rich Presence now-playing; off by default (opt-in)
    use_default_zone = false,   -- day_default/night_default cover every zone (opt-in, v1.9.0)
    lock_owner = false,         -- pin music ownership to this character (v1.9.3, //mel lock on)
    -- NOTE: no discord_app_id default here, on purpose (v1.8.3). The id
    -- is a constant + optional override file below. Keeping it in config
    -- defaults made Windower's config library warn on every load:
    -- settings.xml held it as a rounded NUMBER (1.5854738677182e+18, the
    -- XML parser turns bare digits into a number, losing precision at 19
    -- digits), config.load merges that into the string default and warns
    -- BEFORE any migration code here can run, and config.save only
    -- writes character-section diffs, so the bad global entry was never
    -- rewritten. No default = nothing to mismatch = no warning; a stale
    -- entry in an old settings.xml is inert.
    autostart_helper = true,    -- start melodiel_helper.exe automatically when it is not responding
    disabled_zones = T{},        -- canonical zone ids where the user turned the addon off
    ui_pos = { x = 100, y = 100 }, -- browser panel position (draggable, persists)
    skin = 'default',            -- browser skin (see skins/; //mel skin <name>)
}
local settings = config.load(defaults)
if type(settings.disabled_zones) ~= 'table' then
    settings.disabled_zones = T{}
end
if settings.autostart_helper == nil then
    settings.autostart_helper = true
end
-- Discord application id: public Melodiel id baked in as a constant
-- (v1.8.1), so users just run //mel discord on. A custom override
-- (//mel discord id <application_id>) is stored as plain digits in
-- data/discord_app_id.txt -- deliberately NOT in config settings, see
-- the defaults note above. //mel discord id public clears the override.
local DISCORD_PUBLIC_APP_ID = '1585473867718205492'
local discord_override_id = nil
local function discord_override_path()
    return windower.addon_path .. 'data/discord_app_id.txt'
end
do
    local f = io.open(discord_override_path(), 'r')
    if f then
        local text = f:read('*a') or ''
        f:close()
        local digits = text:match('(%d+)')
        if digits and #digits >= 17 and digits ~= DISCORD_PUBLIC_APP_ID then
            discord_override_id = digits
        end
    end
end
local function discord_app_id()
    return discord_override_id or DISCORD_PUBLIC_APP_ID
end
-- Persist (or clear, with nil) the custom override. Returns true when
-- the file write/removal succeeded; the in-memory value is updated
-- either way so the current session still honours the command.
local function set_discord_override(digits)
    discord_override_id = digits
    if digits then
        local f = io.open(discord_override_path(), 'w')
        if not f then return false end
        f:write(digits .. '\n')
        f:close()
        return true
    end
    os.remove(discord_override_path())
    return true
end

local function save_settings()
    pcall(config.save, settings)
end

-- Legacy migration (v1.8.0-1.8.2 stored the id in config settings):
-- rescue an exact custom id ('id:<digits>' or bare digit string) into
-- the override file, then drop the key so config.save never writes it
-- again. A saved NUMBER is already rounded by the XML round-trip and
-- unrecoverable, so it is ignored and the public id applies (re-run
-- //mel discord id <application_id> to restore a custom app). A stale
-- global entry may remain in settings.xml; with no default to merge
-- against it no longer warns.
do
    local legacy = settings.discord_app_id
    if type(legacy) == 'string' and not discord_override_id then
        local digits = legacy:match('^id:(%d+)$') or legacy:match('^(%d+)$')
        if digits and #digits >= 17 and digits ~= DISCORD_PUBLIC_APP_ID then
            set_discord_override(digits)
        end
    end
    settings.discord_app_id = nil
end

-- ================================ constants ===============================

local FFXI_EPOCH = 1009810800   -- Jan 1, 2002 00:00:00 JST (Unix time)
local CUTSCENE_DEBOUNCE = 1.5   -- seconds after 0x034 before pausing (matches original)
local BATTLE_END_GRACE = 2.0    -- keep battle music this long after disengage (mob chaining)
local SELECT_INTERVAL = 0.5     -- seconds between track-selection checks
local STATUS_INTERVAL = 1.0     -- seconds between STATUS polls
local HELPER_HOST = '127.0.0.1'
local HELPER_PORT = 5060

-- Engine BGM slots in the 0x00A zone-in packet (0-based byte offsets, u16).
-- Ported from the original's ENGINE_BGM_OFFSETS.
local ENGINE_BGM_OFFSETS = {
    day   = 0x56,
    night = 0x58,
    solo  = 0x5A,
    party = 0x5C,
    mount = 0x5E,
}

-- ================================ helpers =================================

local function chat(color, msg)
    windower.add_to_chat(color, '[Melodiel] ' .. msg)
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- Vana'diel hour (0-23), computed from Earth time. Ported from the original:
-- FFXI epoch 1009810800, Vana time runs 25x faster than Earth time.
local function get_vana_hour()
    local vana_elapsed = (os.time() - FFXI_EPOCH) * 25
    local vana_day_seconds = vana_elapsed % 86400
    return math.floor(vana_day_seconds / 3600)
end

local function is_night()
    local h = get_vana_hour()
    return (h >= 18) or (h < 6)
end

-- ========================== city canonicalization =========================
-- Ported from the original (city_groups + get_canonical_zone). Districts in
-- a group share one idle track, resolved through the group's canonical zone
-- id, so crossing between districts does not restart the music.
-- Chateau d'Oraguille (233), Metalworks (237), Heavens Tower (242) and
-- Ru'Lude Gardens (243) are intentionally EXCLUDED — they have their own
-- dedicated tracks.

local city_groups = {
    -- San d'Oria districts (Chateau 233 excluded).
    [230] = "sandoria", [231] = "sandoria", [232] = "sandoria",
    -- Bastok districts (Metalworks 237 excluded).
    [234] = "bastok",   [235] = "bastok",   [236] = "bastok",
    -- Windurst districts (Heavens Tower 242 excluded).
    [238] = "windurst", [239] = "windurst", [240] = "windurst", [241] = "windurst",
    -- Jeuno districts (Ru'Lude Gardens 243 excluded).
    [244] = "jeuno",    [245] = "jeuno",    [246] = "jeuno",
    -- Starting regions (both halves share one track).
    [100] = "ronfaure", [101] = "ronfaure",        -- West, East Ronfaure
    [106] = "gustaberg", [107] = "gustaberg",      -- North, South Gustaberg
    [115] = "sarutabaruta", [116] = "sarutabaruta",-- West, East Sarutabaruta
}

local city_group_canonical_override = {
    jeuno = 246,   -- Port Jeuno (day_246) — the Grand Duchy cover lives there
}

local city_group_canonical = {}
do
    for zid, gname in pairs(city_groups) do
        local cur = city_group_canonical[gname]
        if (cur == nil or zid < cur) then
            city_group_canonical[gname] = zid
        end
    end
    for gname, zid in pairs(city_group_canonical_override) do
        city_group_canonical[gname] = zid
    end
end

local function get_canonical_zone(zone_id)
    local gname = city_groups[zone_id]
    if gname ~= nil then
        return city_group_canonical[gname] or zone_id
    end
    return zone_id
end

-- ================================ catalog =================================
-- Filename-driven, scanned from sounds/ next to the addon:
--   day_<zone>.mp3/.wav            zone idle theme (day)
--   night_<zone>.mp3/.wav          zone idle theme (night)
--   battle_<zone>_solo.mp3/.wav    battle theme (solo)
--   battle_<zone>_party.mp3/.wav   battle theme (party)
--   <boss>_battle.mp3/.wav         boss theme, keyed by base name
--   music<NNN>.mp3/.wav            scene/cutscene tracks (recorded, not played in Phase 1)
-- Anything else is ignored (never an error).

local sounds_path = windower.addon_path .. 'sounds\\'

local catalog = {
    day = {},
    night = {},
    battle_solo = {},
    battle_party = {},
    battle_default_solo = nil,
    battle_default_party = nil,
    day_default = nil,
    night_default = nil,
    bosses = {},
    scene = {},
    moghouse_day = nil,   -- single files, no zone id
    moghouse_night = nil,
}

-- Mob-name key -> boss file base name, for files whose name does not follow
-- the "<mob>_battle" pattern. Shadow Lord's files are shadow_battle /
-- shadow_battle_2 (Phase 1 plays shadow_battle; no phase machine).
local boss_aliases = {
    shadow_lord = 'shadow_battle',
}

local function list_sound_files()
    local out = {}
    -- Preferred: Windower's own directory listing.
    local ok, entries = pcall(windower.get_dir, sounds_path)
    if ok and entries then
        for k, v in pairs(entries) do
            local name = nil
            if type(v) == 'string' then
                name = v
            elseif type(k) == 'string' then
                name = k
            end
            if name and name ~= '.' and name ~= '..' then
                table.insert(out, name)
            end
        end
        if #out > 0 then
            return out
        end
    end
    -- Fallback: Windows dir listing (same approach as the original's fallback).
    local h = io.popen('dir /b "' .. sounds_path .. '" 2>nul')
    if h then
        for line in h:lines() do
            line = line:gsub('\r$', '')
            if line ~= '' then
                table.insert(out, line)
            end
        end
        h:close()
    end
    return out
end

local function scan_sounds()
    catalog = {
        day = {},
        night = {},
        battle_solo = {},
        battle_party = {},
        bosses = {},
        scene = {},
        moghouse_day = nil,
        moghouse_night = nil,
    }
    local counts = { day = 0, night = 0, battle = 0, boss = 0, scene = 0, moghouse = 0, generic = 0, ignored = 0 }
    for _, name in ipairs(list_sound_files()) do
        local lower = name:lower()
        -- NOTE: Lua patterns have no alternation, so capture the extension
        -- and compare it instead of writing (mp3|wav).
        local base, ext = lower:match('^(.-)%.([^.]+)$')
        if base and (ext == 'mp3' or ext == 'wav') then
            local path = sounds_path .. name
            local zid = base:match('^day_(%d+)$')
            if base == 'battle_default_solo' or base == 'battle_default_party'
                or base == 'day_default' or base == 'night_default' then
                catalog[base] = path
                counts.generic = counts.generic + 1
            elseif zid then
                catalog.day[tonumber(zid)] = path
                counts.day = counts.day + 1
            else
                zid = base:match('^night_(%d+)$')
                if zid then
                    catalog.night[tonumber(zid)] = path
                    counts.night = counts.night + 1
                else
                    local bzid, kind = base:match('^battle_(%d+)_(%a+)$')
                    if bzid and (kind == 'solo' or kind == 'party') then
                        if kind == 'solo' then
                            catalog.battle_solo[tonumber(bzid)] = path
                        else
                            catalog.battle_party[tonumber(bzid)] = path
                        end
                        counts.battle = counts.battle + 1
                    elseif base:match('_battle$') then
                        catalog.bosses[base] = path
                        counts.boss = counts.boss + 1
                    else
                        -- Mog House theme (single files, no zone id).
                        if base == 'moghouse_day' then
                            catalog.moghouse_day = path
                            counts.moghouse = counts.moghouse + 1
                        elseif base == 'moghouse_night' then
                            catalog.moghouse_night = path
                            counts.moghouse = counts.moghouse + 1
                        else
                            local mid = base:match('^music(%d+)$')
                            if mid then
                                catalog.scene[tonumber(mid)] = path
                                counts.scene = counts.scene + 1
                            else
                                counts.ignored = counts.ignored + 1
                            end
                        end
                    end
                end
            end
        else
            counts.ignored = counts.ignored + 1
        end
    end
    return counts
end

-- ================================ loops ==================================
-- loops.txt in sounds/ maps a track to its loop region, one per line:
--   <filename> <start_seconds> [<end_seconds>]
--   battle_118_solo.mp3 24.7 203.0
-- Lines starting with # and blank lines are ignored. Times are in seconds;
-- end is optional (omit it to loop from start to the end of the file).
-- The track plays once from the beginning (intro), then the region
-- [start, end] repeats. A track with no loops.txt entry just plays once
-- (battle) or restarts from the beginning (zone idle replay).
local loops = {}

local function load_loops()
    loops = {}
    local count = 0
    local f = io.open(sounds_path .. 'loops.txt', 'r')
    if not f then
        return 0
    end
    for line in f:lines() do
        line = line:gsub('^%s+', ''):gsub('%s+$', '')
        if line ~= '' and line:sub(1, 1) ~= '#' then
            local name, s, e = line:match('^(%S+)%s+(%S+)%s*(%S*)$')
            local start_sec = name and tonumber(s) or nil
            if name and start_sec and start_sec >= 0 then
                local end_sec = (e ~= '' and e ~= nil) and tonumber(e) or nil
                if end_sec and end_sec <= start_sec then
                    end_sec = nil
                end
                loops[name:lower()] = { start = start_sec, ['end'] = end_sec }
                count = count + 1
            end
        end
    end
    f:close()
    return count
end

-- Loop region for a full file path (matched on the base filename).
local function loop_for_file(path)
    if not path then
        return nil
    end
    local base = path:match('([^\\]+)$') or path
    return loops[base:lower()]
end

-- ================================ titles =================================
-- titles.txt in sounds/ maps a track file to a human-readable display
-- name, one per line:
--   <filename> | <display title>
--   day_246.mp3 | I Am the Sea (Limsa Lominsa Day - FFXIV)
-- Lines starting with # and blank lines are ignored. The title is shown
-- in the in-game browser and //mel status instead of the bare filename;
-- a file with no titles.txt entry just shows its filename as before.
-- Titles must be plain ASCII (FFXI chat/panel text is Shift-JIS).
local titles = {}

local function load_titles()
    titles = {}
    local count = 0
    local f = io.open(sounds_path .. 'titles.txt', 'r')
    if not f then
        return 0
    end
    for line in f:lines() do
        line = line:gsub('^%s+', ''):gsub('%s+$', '')
        if line ~= '' and line:sub(1, 1) ~= '#' then
            local name, title = line:match('^(.-)%s*|%s*(.-)%s*$')
            if name and name ~= '' and title and title ~= '' then
                titles[name:lower()] = title
                count = count + 1
            end
        end
    end
    f:close()
    return count
end

-- Display title for a full file path (matched on the base filename).
-- Nil when the file has no titles.txt entry.
local function title_for_file(path)
    if not path then
        return nil
    end
    local base = path:match('([^\\]+)$') or path
    return titles[base:lower()]
end

local function zone_track_for(canon)
    if not settings.enable_zone then
        return nil
    end
    if is_night() then
        return catalog.night[canon] or catalog.day[canon]
            or (settings.use_default_zone and (catalog.night_default or catalog.day_default) or nil)
    else
        return catalog.day[canon] or catalog.night[canon]
            or (settings.use_default_zone and (catalog.day_default or catalog.night_default) or nil)
    end
end

-- Mog House theme (single files, no zone id). Falls back between day/night
-- like a zone track; nil when no Mog House files exist.
local function moghouse_track_for()
    if not settings.enable_zone then
        return nil
    end
    if is_night() then
        return catalog.moghouse_night or catalog.moghouse_day
    else
        return catalog.moghouse_day or catalog.moghouse_night
    end
end

local function in_party()
    local p = windower.ffxi.get_player()
    if not p then
        return false
    end
    local party = windower.ffxi.get_party()
    if not party then
        return false
    end
    -- windower.ffxi.get_party() keys members p0-p5 (own party) and
    -- a10-a15 / a20-a25 (alliance); each member has .name and .mob.
    -- (An earlier version of this function looked for party1/2/3
    -- sub-tables, which the API does not return, so it always said
    -- solo and battle_track_for always picked the solo variant.
    -- Fixed in v1.6.0.)
    local count = 0
    for _, m in pairs(party) do
        if type(m) == 'table' and m.name and m.name ~= '' then
            count = count + 1
        end
    end
    -- count includes self; a party means at least one other member.
    -- (Trusts count as party members here, same as the game sees them.)
    return count > 1
end

local function battle_track_for(canon)
    if not settings.enable_battle then
        return nil
    end
    if in_party() then
        return catalog.battle_party[canon] or catalog.battle_solo[canon]
            or catalog.battle_default_party or catalog.battle_default_solo
    else
        return catalog.battle_solo[canon] or catalog.battle_party[canon]
            or catalog.battle_default_solo or catalog.battle_default_party
    end
end

-- Boss file for a mob name, or nil. Key: mob name lowercased, spaces ->
-- underscores, apostrophes removed.
local function boss_file_for_name(name)
    if not name or name == '' then
        return nil
    end
    local key = name:lower():gsub('%s+', '_'):gsub("'", '')
    local f = catalog.bosses[key .. '_battle']
    if f then
        return f
    end
    local alias = boss_aliases[key]
    if alias and catalog.bosses[alias] then
        return catalog.bosses[alias]
    end
    if catalog.bosses[key] then
        return catalog.bosses[key]
    end
    return nil
end

-- Boss theme for the current target, if its name matches a *_battle file.
local function get_target_boss_file()
    local t = windower.ffxi.get_mob_by_target('t')
    if not t or not t.name then
        return nil
    end
    -- Dead boss still targeted (corpse): do not keep its theme playing
    -- after the kill (Aminon/Sortie, Dec 16 2026).
    if t.hpp ~= nil and t.hpp <= 0 then
        return nil
    end
    return boss_file_for_name(t.name)
end

-- Server ids of the player's party (self + party members, trusts
-- included), as a set. windower.ffxi.get_party() keys members p0-p5
-- (own party) and a10-a15 / a20-a25 (alliance); each member's .mob is
-- the mob-array entry and .mob.id is the member's server id (.mob is
-- absent when the member is not in zone). The player id is added
-- directly from get_player(). A group sub-table shape (party1/2/3) is
-- also handled, so the set is right under either layout.
local function party_id_set()
    local ids = {}
    local p = windower.ffxi.get_player()
    if p and p.id then
        ids[p.id] = true
    end
    local party = windower.ffxi.get_party()
    if party then
        for _, m in pairs(party) do
            if type(m) == 'table' then
                if m.mob and m.mob.id then
                    ids[m.mob.id] = true
                else
                    -- Group sub-table: members nested one level down.
                    for _, sub in pairs(m) do
                        if type(sub) == 'table' and sub.mob and sub.mob.id then
                            ids[sub.mob.id] = true
                        end
                    end
                end
            end
        end
    end
    return ids
end

-- Boss file for a boss mob claimed by the player's party, or nil
-- (v1.6.0). Scans nearby mobs (get_mob_array) and matches each mob's
-- name against the boss catalog; the mob must be claimed (claim_id ~= 0)
-- by the player or a party member. Only boss tracks (*_battle files)
-- can match, so a claimed non-boss mob never triggers this. The claim
-- is checked before the name is normalised, so the string work only
-- runs for the few mobs the party actually has claimed. Only called
-- when not engaged and only when the catalog has boss files.
local function get_party_claimed_boss_file()
    if not settings.boss_on_party_claim then
        return nil
    end
    if not settings.enable_battle then
        return nil
    end
    if not next(catalog.bosses) then
        return nil
    end
    local ids = party_id_set()
    local mobs = windower.ffxi.get_mob_array()
    if not mobs then
        return nil
    end
    for _, mob in pairs(mobs) do
        if mob and mob.name and mob.claim_id and mob.claim_id ~= 0
            and ids[mob.claim_id]
            and not (mob.hpp ~= nil and mob.hpp <= 0) then
            local f = boss_file_for_name(mob.name)
            if f then
                return f
            end
        end
    end
    return nil
end

local function has_zone_cover(canon)
    if not settings.enable_zone then return false end
    return catalog.day[canon] ~= nil or catalog.night[canon] ~= nil
        or (settings.use_default_zone
            and (catalog.day_default ~= nil or catalog.night_default ~= nil))
end

local function has_battle_cover(canon)
    if not settings.enable_battle then return false end
    return catalog.battle_solo[canon] ~= nil or catalog.battle_party[canon] ~= nil
        or catalog.battle_default_solo ~= nil
        or catalog.battle_default_party ~= nil
end

-- ============================ playback state ==============================
-- Declared here (before the UDP helpers) because drain_replies touches
-- them on PONG. playing[alias].file is the file we last told the helper to
-- play on that alias (nil = nothing). Fades are volume ramps driven from
-- the prerender tick; the helper itself does no fading.

local playing = {
    zone = { file = nil, vol = 0, loop = nil, pos = 0, pos_stamp = nil },
    battle = { file = nil, vol = 0, loop = nil, pos = 0, pos_stamp = nil },
}
local fades = {
    zone = { active = false, from = 0, to = 0, start = 0, dur = 1.5, stop_after = false },
    battle = { active = false, from = 0, to = 0, start = 0, dur = 1.5, stop_after = false },
}
local last_vol_sent = { zone = -1, battle = -1 }
local zone_started_at = nil
local pending_zone_file = nil  -- v1.7.2: day/night switch waiting on fade-out
local zone_finished_at = nil
local battle_started_at = nil
local battle_finished_at = nil

-- Resident engine BGM ids captured from the last 0x00A (before zeroing),
-- so cutscenes can get the engine's real zone music back and the engine
-- can be silenced again on event end.
local saved_bgm = { day = nil, night = nil, solo = nil, party = nil }

-- Zone id from the last 0x00A the addon itself saw. get_info().zone can
-- still report the previous zone when a server 0x05F arrives in the same
-- burst as the 0x00A, so the 0x05F handler uses this first (it is always
-- current by the time a 0x05F for the new zone can arrive).
local zone_from_packet = nil

-- True while the engine's BGM slots are silenced (track 0 injected by
-- engine_silence). Survives the 0x00B zone-out handler clearing
-- playing.*.file, so apply_want can still restore the engine music when
-- the next zone has no cover. Without this, zoning from a covered zone
-- to an uncovered one left the engine silenced and nothing playing.
local engine_silenced = false

-- True once any 0x00A has been captured since load. Until then saved_bgm
-- is empty (the login 0x00A raced the addon load) and no engine track can
-- be recognised as resident -- see poll_engine_signal (v1.5.9).
local bgm_captured = false

-- Login-window engine silencing (v1.5.9). On login the engine's area
-- music can already be playing when the cover starts: the login 0x00A
-- races the addon load, so its BGM slots are never zeroed, and a server
-- 0x05F in the login burst can start the track before the cover exists.
-- engine_silence() used to fire exactly once per cover start and was
-- never re-issued, so a shot that landed while the client was still
-- loading the zone (or one the engine re-asserted) left both tracks
-- playing. Armed on cover start and on login; the prerender tick
-- re-silences at +1/+3/+5/+7s while a cover is playing, then stops.
local silence_retry_next = nil  -- os.clock() of the next scheduled re-silence
local silence_retry_end = nil   -- os.clock() after which retries stop
local login_at = nil            -- os.clock() of the last login (nil = none yet)
local LOGIN_WINDOW = 15         -- seconds after login the 0x05F block stays widened

local in_cutscene = false
local cutscene_pending_at = nil
local cutscene_owned = false
local focus_paused = false     -- cover paused because the game window lost focus
local focus_pause_reassert_at = 0  -- os.clock() of next PAUSE re-assert while unfocused (v1.7.4)

-- Multibox ownership (v1.7.6): every client talks to the SAME helper
-- (UDP 5060, single instance), so two Melodiel instances used to fight:
-- both sent PLAY/VOLUME, and the unfocused client's focus-pause
-- re-assert paused the focused client's music every second. Now one
-- instance owns playback via a heartbeat lock file in %TEMP% (shared
-- even across separate Windower installs); non-owners send nothing to
-- the helper at all. The focused client steals ownership from an
-- unfocused owner, so music follows the window you are playing.
-- Alt-tabbing to the desktop steals nothing: the owner keeps the lock
-- and focus-pause silences it, exactly as single-box.
-- (One table local: this file sits at Lua's 200-local main-chunk limit.)
local mb = {
    id = tostring(os.time()) .. '-'
        .. tostring(math.floor(os.clock() * 1000) % 100000) .. '-'
        .. tostring(math.random(100000, 999999)),
    is_owner = false,
    owner_name = nil,
    claim_pending_at = nil,
    claim_retry_at = 0,
    last_tick = 0,
    last_heartbeat = 0,
    announced = false,
    was_owner = false,
    last_announced = nil,  -- last file printed to chat (v1.7.7 dedupe)
    discord_last = nil,    -- last presence key sent to helper (v1.8.0 dedupe)
    last_reply = 0,        -- os.clock() of last helper reply (v1.8.5 liveness)
    helper_version = nil,  -- version string from PONG (v1.8.5)
    err_last = {},         -- rate-limited tick error reports (v1.8.5)
    last_lease = 0,        -- os.clock() of last helper lease heartbeat (v1.9.0)
    lease_owned_since = nil, -- first ERR lease owned this takeover (v1.9.1)
    lease_owned_warned = -999, -- os.clock() of last lease-held warning
    err_seen = {},         -- helper ERR dedupe stamps (v1.9.1)
    discord_started = nil, -- os.time() the current presence track started
    resume_armed_until = 0, -- os.clock() deadline: first track after a takeover may resume (v1.9.2)
    resume_loop_fix = {},   -- alias -> true: resumed inside a loop region, restore proper loop start at crossing
    last_resume_save = 0,   -- os.clock() of last resume-position file write
    resume_path = ((os.getenv('TEMP') or windower.addon_path)
        :gsub('[/\\]+$', '')) .. '\\melodiel_resume.txt',
    pin_name = nil,         -- character music is locked to, if any (v1.9.3)
    last_pin = 0,           -- os.clock() of last pin heartbeat write
    pin_conflict_warned = false,
    pin_path = ((os.getenv('TEMP') or windower.addon_path)
        :gsub('[/\\]+$', '')) .. '\\melodiel_pinned_client.txt',
    stale = 6,  -- seconds without heartbeat = owner gone
    lock_path = ((os.getenv('TEMP') or windower.addon_path)
        :gsub('[/\\]+$', '')) .. '\\melodiel_owner.lock',
}
-- GitHub auto-update (v1.7.8): shared updater.lua beside this file.
-- Hung off mb so no new main-chunk local is added (200-local limit).
-- Stub fallback keeps //mel update answering if updater.lua is missing.
mb.updater = select(2, pcall(dofile, windower.addon_path .. 'updater.lua'))
if type(mb.updater) ~= 'table' or not mb.updater.init then
    mb.updater = {
        init = function() end,
        command = function()
            chat(167, 'updater.lua is missing from addons/melodiel/ - reinstall it to enable updates.')
        end,
    }
end
-- Raw window focus, ignoring pause_on_unfocus (ownership follows the
-- focused client even if the user disabled focus-pause).
function mb.raw_focused()
    local ok, f = pcall(windower.has_focus)
    if ok then
        return f
    end
    return false  -- v1.8.5 fail closed: unknown focus = not focused
end

-- True when the cover may be audible: pause_on_unfocus off, focus API
-- unavailable, or the game window actually has focus. (v1.7.4: single
-- helper so play_alias/play_loop/check_focus all agree.)
local function game_focused()
    if not settings.pause_on_unfocus then
        return true
    end
    local ok, f = pcall(windower.has_focus)
    if ok then
        return f
    end
    return false  -- v1.8.5 fail closed: must not play unfocused
end
-- v1.7.7: print the song name to the chat log when a track starts
-- (zone-in, day/night change, battle/boss start, browser preview).
-- Called from play_alias only, so loop continuations (play_loop)
-- never print; deduped on the file so idle replay, helper resync and
-- cutscene-return restarts of the same track stay silent. Owner-only:
-- a silent multibox client prints nothing. Name is the titles.txt
-- title when set, else the cleaned filename (no path/extension,
-- underscores as spaces). Plain ASCII only (FFXI chat is Shift-JIS).
function mb.announce(alias, file)
    if settings.announce_track == false or not mb.is_owner or not file then
        return
    end
    if mb.last_announced == file then
        return
    end
    mb.last_announced = file
    local name = title_for_file(file)
    if not name then
        name = (file:match('([^\\]+)$') or file)
            :gsub('%.[^.]+$', ''):gsub('_', ' ')
    end
    chat(207, (alias == 'battle' and 'Battle: ' or 'Now playing: ') .. name)
end

-- v1.8.5: tick subsystems used to pcall-and-discard, so a persistent
-- bug was silent no-music with zero diagnostics. Report each failing
-- subsystem at most once a minute.
function mb.guarded(name, fn, arg)
    local ok, err = pcall(fn, arg)
    if not ok then
        local now = os.clock()
        if now - (mb.err_last[name] or -999) >= 60 then
            mb.err_last[name] = now
            chat(167, 'Melodiel error in ' .. name .. ': ' .. tostring(err))
        end
    end
    return ok
end

local engage_since = nil
local disengage_since = nil
-- True while a party-claimed boss track is selected (v1.6.0). Set by
-- compute_want when the claim check picks the boss track; cleared when
-- the claim ends (which starts the end grace), when the player engages
-- (engagement drives the music then), and whenever the battle alias
-- stops. check_battle_loop uses it to keep looping the claimed-boss
-- track while the player is not engaged.
local claim_boss_playing = false
local last_selection = 0
local last_status_poll = 0

-- Browser UI (Phase 3) state. Declared here so the prerender tick can
-- see ui.previewing; the UI functions live in the browser section below.
local ui = {
    open = false,
    tab = 'now',        -- 'now' | 'zones' | 'tracks' | 'bosses' | 'settings'
    sel = 1,            -- selected index in the current tab's list
    search = '',        -- zone/track filter (zones + tracks tabs)
    zone_filter = nil,  -- zone id: the Tracks tab shows only this zone's tracks (set by clicking a zone row; cleared by switching tabs)
    previewing = false, -- a preview track is playing on the zone alias
    panel = nil,        -- texts object, created on first open
    last_render = 0,
    char_w = 12 * 0.6,  -- measured in ui_ensure_panel; fallback size * 0.6
    line_h = 12 + 4,    -- measured in ui_ensure_panel; fallback size + 4
    tab_hits = nil,     -- { {tab=, x0=, x1=, px0=, px1=} } tab ranges, set by ui_render (x0/x1 in chars, px0/px1 in pixels from the panel's left content edge)
    row_hits = nil,     -- { {index=, line=, kind=, zid=, setting=, x0=, x1=, px0=, px1=} } list/setting rows, set by ui_render
    help_hits = nil,    -- { {action=, line=, x0=, x1=, px0=, px1=} } clickable play/stop in the help line, set by ui_render
    help_line = nil,    -- 1-based panel line of the help line, set by ui_render
    tab_line = 4,       -- 0-based panel line of the tab row, set by ui_render
    line_count = 0,     -- lines in the last render, set by ui_render
    panel_w_px = 0,     -- panel pixel size, set by ui_render (picture + border)
    panel_h_px = 0,
    mouse_down = nil,   -- { x=, y=, t= } the last left-button down inside the panel (click-vs-drag)
    last_click = nil,   -- { key=, t= } the last click action, for the same-element debounce
}
-- Forward declaration: the prerender tick refreshes the panel, but the
-- UI functions are defined in the browser section below.
local ui_render
-- Forward declarations: the prerender tick keeps the skin picture +
-- border glued to the panel while it is dragged, and the unload handler
-- destroys them; both functions are defined in the skins section below.
local mel_sync_visuals_to_panel
local mel_destroy_visuals

-- ============================ UDP audio helper ============================
-- The helper (melodiel_helper.exe) listens on 127.0.0.1:5060. One ASCII line per
-- datagram. See PROTOCOL.md. Fire-and-forget for commands; replies are read
-- opportunistically (non-blocking) and ERR lines are surfaced in chat.

local udp = nil
local helper_ok = false
local helper_warned = false
local ping_sent_at = nil
local last_ping = 0
local last_status = nil

local function udp_init()
    local ok, s = pcall(function()
        local u = socket.udp()
        u:setpeername(HELPER_HOST, HELPER_PORT)
        u:settimeout(0)
        return u
    end)
    if ok and s then
        udp = s
        return true
    end
    udp = nil
    return false
end

local function udp_send(msg)
    if not udp or not mb.is_owner then
        -- v1.7.6: non-owner multibox instance stays completely silent.
        return
    end
    pcall(function() udp:send(msg) end)
end

-- v1.9.0 helper owner/focus lease: heartbeat every second while owner.
-- Helper 1.4 pauses both aliases and clears Discord if this stops for
-- 5s (client crash/hang/minimize stalling prerender) or reports
-- unfocused. Only sent once PONG proves helper >= 1.4, so an old
-- helper never sees an unknown command. game_focused() honours
-- pause_on_unfocus=off (user explicitly wants unfocused playback).
function mb.helper_supports_lease()
    local v = mb.helper_version
    if not v then return false end
    local maj, min = v:match('^(%d+)%.(%d+)')
    return maj ~= nil and (tonumber(maj) * 100 + tonumber(min)) >= 104
end

-- v1.9.1: ERR lease owned is expected for up to 5s after a takeover /
-- reload: the previous instance id's focused lease is still live in
-- the helper until it expires, while this instance already owns the
-- lock file and is playing. Printing it every 1s heartbeat spammed
-- chat (3 lines in the report). Suppress it; warn once a minute only
-- if it persists past the 5s expiry, which means another client is
-- genuinely holding the helper lease. Other helper ERRs dedupe 60s.
-- Returns the chat line to print, or nil.
function mb.note_helper_err(data, now)
    if data == 'ERR lease owned' then
        if not mb.lease_owned_since then
            mb.lease_owned_since = now
        end
        if now - mb.lease_owned_since >= 7
            and now - mb.lease_owned_warned >= 60 then
            mb.lease_owned_warned = now
            return 'helper lease still held by another client - music may stay paused until it releases (multibox).'
        end
        return nil
    end
    if now - (mb.err_seen[data] or -999) < 60 then
        return nil
    end
    mb.err_seen[data] = now
    return 'helper: ' .. data
end

function mb.send_lease(now, force)
    if not mb.is_owner or not helper_ok then return end
    if not mb.helper_supports_lease() then return end
    if not force and (now - mb.last_lease) < 1 then return end
    mb.last_lease = now
    udp_send('LEASE ' .. mb.id .. ' ' .. (game_focused() and '1' or '0') .. ' 5000')
end

-- v1.8.0: Discord Rich Presence. The helper (1.3+) owns the Discord IPC
-- named pipe; Lua just sends one tab-separated line over the existing UDP
-- channel whenever the audible track / zone changes (deduped here, and
-- re-checked once a second from the STATUS poll so zone changes and
-- fade-out stops land too). Owner-only via udp_send, like all helper
-- traffic, so multibox presence follows the focused client.
--   DISCORD\t<app_id>\t<details>\t<state>\t<start_epoch>
--   DISCORD_CLEAR
function mb.discord_update(force)
    if not mb.is_owner then
        return
    end
    local app_id = discord_app_id()
    -- v1.8.5 gates: no presence while disabled, logged out, helper
    -- down (the send would be lost but deduped as sent), or paused
    -- unfocused ("Now playing" while silent).
    local logged_in = false
    local okp, player = pcall(windower.ffxi.get_player)
    if okp and player and player.name then logged_in = true end
    if not settings.discord or not settings.enabled or not logged_in
        or not helper_ok or not game_focused()
        or not app_id:match('^%d+$') then
        if mb.discord_last ~= nil then
            mb.discord_last = nil
            udp_send('DISCORD_CLEAR')
        end
        return
    end
    local alias = playing.battle.file and 'battle' or 'zone'
    local file = playing[alias].file
    local details
    if file then
        local name = title_for_file(file)
        if not name then
            name = (file:match('([^\\]+)$') or file)
                :gsub('%.[^.]+$', ''):gsub('_', ' ')
        end
        details = (alias == 'battle' and 'Battle: ' or 'Now playing: ') .. name
    else
        details = "Exploring Vana'diel"
    end
    local info = windower.ffxi.get_info()
    local zid = info and info.zone or nil
    local state = "Final Fantasy XI"
    if zid then
        local ok, z = pcall(function() return res.zones and res.zones[zid] end)
        state = (ok and type(z) == 'table' and z.en) or ('Zone ' .. zid)
        if info.mog_house then
            state = 'Mog House'
        end
    end
    local key = app_id .. '|' .. details .. '|' .. state
    if not force and mb.discord_last == key then
        return
    end
    if mb.discord_last ~= key then
        mb.discord_started = os.time()
    end
    mb.discord_last = key
    local function clean(t)
        return (tostring(t):gsub('[\t\r\n]', ' ')):sub(1, 128)
    end
    udp_send('DISCORD\t' .. app_id .. '\t' .. clean(details) .. '\t'
        .. clean(state) .. '\t' .. tostring(mb.discord_started or os.time()))
end

local function udp_ping(now)
    udp_send('PING')
    ping_sent_at = now
    last_ping = now
end

-- STATUS zone:<mode>:<file> battle:<mode>:<file>
-- The file path may contain spaces and colons (C:\...), so split on the
-- ' battle:' separator first, then take mode as the first colon-field.
local function parse_status(line)
    local body = line:match('^STATUS%s+(.*)$')
    if not body then
        return nil
    end
    local zpart, bpart = body:match('^(.-)%s+battle:(.*)$')
    if not zpart or not bpart then
        return nil
    end
    local zmode, zfile = zpart:match('^zone:([^:]+):(.*)$')
    local bmode, bfile = bpart:match('^([^:]+):(.*)$')
    if not zmode or not bmode then
        return nil
    end
    return {
        zone_mode = zmode,
        zone_file = (zfile ~= '-' and zfile ~= '' and zfile or nil),
        battle_mode = bmode,
        battle_file = (bfile ~= '-' and bfile ~= '' and bfile or nil),
    }
end

local function drain_replies()
    if not udp then
        return
    end
    for _ = 1, 8 do
        local ok, data = pcall(function() return udp:receive() end)
        if not ok or not data then
            break
        end
        data = data:gsub('[\r\n]+$', '')
        mb.last_reply = os.clock()  -- v1.8.5 liveness stamp, any reply
        if data:sub(1, 4) == 'PONG' then
            mb.helper_version = data:match('^PONG%s+melodiel%s+(%S+)')
                or data:match('^PONG%s+(%d+%.%d+)')
            if mb.helper_version and not mb.helper_old_warned then
                local maj, min = mb.helper_version:match('^(%d+)%.(%d+)')
                if maj and (tonumber(maj) * 100 + tonumber(min)) < 104 then
                    mb.helper_old_warned = true
                    chat(167, 'melodiel_helper.exe is v' .. mb.helper_version
                        .. ' - helper 1.4 adds the crash/focus lease. Close the helper window and replace the exe in addons/melodiel/ (manual swap, never auto-updates). Music still works on the old helper.')
                end
            end
            if not helper_ok then
                helper_ok = true
                mb.discord_last = nil  -- resync presence after (re)connect
                if helper_warned then
                    chat(207, 'melodiel_helper.exe connected.')
                    helper_warned = false
                end
                -- The helper (re)started after the addon: our idea of what
                -- is playing is stale, so clear it and let the next
                -- selection tick re-PLAY the right track.
                playing.zone.file = nil
                playing.battle.file = nil
                zone_started_at = nil
                mb.last_lease = 0  -- lease heartbeat on next tick
            end
        elseif data == 'OK lease' then
            mb.lease_owned_since = nil
        elseif data:sub(1, 3) == 'ERR' then
            local line = mb.note_helper_err(data, os.clock())
            if line then
                chat(167, line)
            end
        elseif data:sub(1, 6) == 'STATUS' then
            local st = parse_status(data)
            if st then
                last_status = st
            end
        end
        -- OK lines are ignored.
    end
end

-- Helper auto-start: locate melodiel_helper.exe and launch it with
-- windower.execute (no console flash, stays on the game window). A
-- second instance is harmless: the helper exits if UDP 5060 is already
-- bound, so this only ever starts it when it is really down. The PING
-- timeout in the tick is what proves it is down; this never launches
-- blindly on load.
local helper_path = nil            -- resolved path to melodiel_helper.exe (nil = not found yet)
local helper_path_warned = false   -- already told the user the exe was not found
local helper_launch_failed = false -- already told the user a launch failed
local last_launch_attempt = 0      -- os.clock() of the last launch attempt
local LAUNCH_COOLDOWN = 30         -- seconds between launch attempts

local function find_helper()
    if helper_path then
        return helper_path
    end
    local candidates = {
        windower.addon_path .. 'melodiel_helper.exe',
        windower.addon_path .. 'helper\\melodiel_helper.exe',
        windower.windower_path .. 'melodiel_helper.exe',
    }
    for _, p in ipairs(candidates) do
        local ok, exists = pcall(windower.file_exists, p)
        if ok and exists then
            helper_path = p
            helper_path_warned = false
            return p
        end
    end
    return nil
end

-- Try to start the helper. Cooldown-gated: at most one attempt every
-- LAUNCH_COOLDOWN seconds. quiet=true suppresses the "Starting..."
-- line (used for background retries; the PONG "connected" line still
-- confirms a successful start). Returns true if a launch was attempted.
local function try_start_helper(now, quiet)
    if (now - last_launch_attempt) < LAUNCH_COOLDOWN then
        return false
    end
    last_launch_attempt = now
    local path = find_helper()
    if not path then
        if not helper_path_warned then
            helper_path_warned = true
            chat(167, 'Could not auto-start melodiel_helper.exe: not found in addons/melodiel/ or addons/melodiel/helper/. Put melodiel_helper.exe in the addon folder and //mel helper start, or start it by hand.')
        end
        return false
    end
    local ok, err = pcall(windower.execute, path, {})
    if ok then
        helper_launch_failed = false
        if not quiet then
            chat(207, 'Starting melodiel_helper.exe...')
        end
        -- Re-PING soon so the helper is picked up as soon as it binds.
        last_ping = now - 9
        return true
    end
    if not helper_launch_failed then
        helper_launch_failed = true
        chat(167, 'Failed to start melodiel_helper.exe: ' .. tostring(err))
    end
    return false
end


-- ==================== resume position (v1.9.2) ==========================
-- Client swap used to restart the track from 0: the new owner STOPs
-- both aliases and selection re-PLAYs. Now the owner estimates each
-- alias's position (advanced from the prerender tick only while STATUS
-- reports that alias playing, so focus/cutscene/lease pauses do not
-- advance it), saves file -> position to %TEMP%\melodiel_resume.txt
-- every few seconds and on losing ownership / unload, and the first
-- track started within 15s of taking over resumes at the saved spot
-- via PLAYLOOP seek (no helper change). Entries expire after 30
-- minutes and are consumed on use, so a later zone return or boss
-- re-pull still starts from the top. Position is an estimate (STATUS
-- lag, helper start latency): within about a second.
function mb.load_resume()
    local map = {}
    local f = io.open(mb.resume_path, 'r')
    if not f then
        return map
    end
    for line in f:lines() do
        local file, pos, epoch = line:match('^(.-)\t([%d%.]+)\t(%d+)$')
        if file and pos and epoch then
            map[file:lower()] = { file = file, pos = tonumber(pos),
                epoch = tonumber(epoch) }
        end
    end
    f:close()
    return map
end

function mb.save_resume()
    local map = mb.load_resume()
    local now_epoch = os.time()
    for _, alias in ipairs({'zone', 'battle'}) do
        local pl = playing[alias]
        if pl.file and pl.pos and pl.pos > 3 then
            map[pl.file:lower()] = { file = pl.file, pos = pl.pos,
                epoch = now_epoch }
        end
    end
    local f = io.open(mb.resume_path, 'w')
    if not f then
        return
    end
    for _, e in pairs(map) do
        if now_epoch - e.epoch <= 1800 then
            f:write(e.file .. '\t' .. string.format('%.1f', e.pos)
                .. '\t' .. tostring(e.epoch) .. '\n')
        end
    end
    f:close()
    mb.last_resume_save = os.clock()
end

-- Saved resume position for file, or nil. Consumes the entry (and the
-- takeover arming) so it can only ever resume once per swap.
function mb.take_resume(file)
    if not file or os.clock() > mb.resume_armed_until then
        return nil
    end
    local map = mb.load_resume()
    local e = map[file:lower()]
    if not e or os.time() - e.epoch > 1800 or e.pos <= 3 then
        return nil
    end
    map[file:lower()] = nil
    local f = io.open(mb.resume_path, 'w')
    if f then
        local now_epoch = os.time()
        for _, other in pairs(map) do
            if now_epoch - other.epoch <= 1800 then
                f:write(other.file .. '\t'
                    .. string.format('%.1f', other.pos)
                    .. '\t' .. tostring(other.epoch) .. '\n')
            end
        end
        f:close()
    end
    mb.resume_armed_until = 0
    return e.pos
end

function mb.pos_start(alias, file, base_pos)
    playing[alias].pos = base_pos or 0
    playing[alias].pos_stamp = os.clock()
    if not base_pos then
        mb.resume_loop_fix[alias] = nil
    end
end

local function send_volume(alias, vol)
    vol = math.floor(clamp(vol, 0, 1000) + 0.5)
    if vol == last_vol_sent[alias] then
        return
    end
    last_vol_sent[alias] = vol
    playing[alias].vol = vol
    udp_send('VOLUME ' .. alias .. ' ' .. vol)
end

local function start_fade(alias, from_vol, to_vol, dur, stop_after)
    fades[alias] = {
        active = true,
        from = from_vol,
        to = to_vol,
        start = os.clock(),
        dur = dur,
        stop_after = stop_after,
    }
end

local function cancel_fades()
    fades.zone.active = false
    fades.battle.active = false
end

local play_alias  -- forward decl (tick_fades starts pending zone track)
local function tick_fades(now)
    for _, alias in ipairs({'zone', 'battle'}) do
        local f = fades[alias]
        if f.active then
            local t = (now - f.start) / f.dur
            if t >= 1 then
                f.active = false
                send_volume(alias, f.to)
                if f.stop_after then
                    udp_send('STOP ' .. alias)
                    playing[alias].file = nil
                    playing[alias].vol = 0
                    playing[alias].pos = 0
                    playing[alias].pos_stamp = nil
                    mb.resume_loop_fix[alias] = nil
                    last_vol_sent[alias] = -1
                    if alias == 'zone' then
                        zone_started_at = nil
                        zone_finished_at = nil
                        if pending_zone_file then
                            local pf = pending_zone_file
                            pending_zone_file = nil
                            play_alias('zone', pf, settings.volume, true)
                        end
                    end
                end
            else
                send_volume(alias, f.from + (f.to - f.from) * t)
            end
        end
    end
end

play_alias = function(alias, file, vol, fade_in)
    fades[alias].active = false
    -- v1.9.2: first track after a multibox takeover resumes where the
    -- previous owner left it (PLAYLOOP seek to the saved position,
    -- loop end preserved). Inside a loop region the helper would then
    -- loop [resume, end]; mb.pos_tick restores the proper loop start
    -- at the first crossing. No loop region: the tail loops instead
    -- of idle-replaying from the top until the track next changes.
    local resume_pos = mb.take_resume(file)
    local loop = loop_for_file(file)
    if resume_pos and loop and loop['end'] and resume_pos >= loop['end'] then
        resume_pos = nil  -- stale estimate past the loop end: start over
    end
    local start_vol = vol
    if fade_in and settings.enable_fade and settings.fade_duration > 0 and vol > 0 then
        start_vol = 0
    end
    if resume_pos then
        local end_ms = (loop and loop['end'])
            and math.floor(loop['end'] * 1000 + 0.5) or 0
        udp_send('PLAYLOOP ' .. alias .. ' ' .. file .. ' '
            .. math.floor(resume_pos * 1000 + 0.5) .. ' ' .. end_ms
            .. ' ' .. start_vol)
        if loop and loop['end'] then
            mb.resume_loop_fix[alias] = true
        end
    else
        udp_send('PLAY ' .. alias .. ' ' .. file .. ' ' .. start_vol)
    end
    playing[alias].file = file
    playing[alias].vol = start_vol
    playing[alias].loop = loop
    last_vol_sent[alias] = start_vol
    mb.pos_start(alias, file, resume_pos)
    if start_vol == 0 and vol > 0 then
        start_fade(alias, 0, vol, settings.fade_duration, false)
    end
    if alias == 'zone' then
        zone_started_at = os.clock()
        zone_finished_at = nil
    elseif alias == 'battle' then
        battle_started_at = os.clock()
        battle_finished_at = nil
    end
    -- v1.7.4: a track that starts while the window is unfocused (battle/
    -- zone transition under combat automation, day/night fade, helper
    -- resync) must not be audible. Pause it at once; check_focus
    -- resumes it on refocus.
    if not game_focused() then
        udp_send('PAUSE ' .. alias)
        focus_paused = true
    end
    mb.announce(alias, file)
    mb.discord_update()
end

-- Play a track's loop region on repeat (helper PLAYLOOP). Used after the
-- track's intro has played once, so the main section loops instead of
-- restarting from the beginning. start/end are in seconds (loops.txt);
-- the helper takes milliseconds, 0 end = to the end of the file.
local function play_loop(alias, file, loop, vol)
    fades[alias].active = false
    local start_ms = math.floor(loop.start * 1000 + 0.5)
    local end_ms = loop['end'] and math.floor(loop['end'] * 1000 + 0.5) or 0
    udp_send('PLAYLOOP ' .. alias .. ' ' .. file .. ' ' .. start_ms .. ' ' .. end_ms .. ' ' .. vol)
    playing[alias].file = file
    playing[alias].vol = vol
    playing[alias].loop = loop
    last_vol_sent[alias] = vol
    mb.pos_start(alias, file, loop.start)
    if alias == 'zone' then
        zone_started_at = os.clock()
        zone_finished_at = nil
    elseif alias == 'battle' then
        battle_started_at = os.clock()
        battle_finished_at = nil
    end
    -- v1.7.4: see play_alias -- never start a loop audibly while unfocused.
    if not game_focused() then
        udp_send('PAUSE ' .. alias)
        focus_paused = true
    end
end


-- v1.9.2: advance position estimates while STATUS says the alias is
-- actually playing; wrap at the loop end (helper restarts the region
-- there); restore the proper loop start after a resume seek; save
-- positions every 5s so a swap/crash/reload always has a fresh spot.
function mb.pos_tick(now)
    if not mb.is_owner then
        return
    end
    for _, alias in ipairs({'zone', 'battle'}) do
        local pl = playing[alias]
        if pl.file and pl.pos_stamp then
            local dt = now - pl.pos_stamp
            pl.pos_stamp = now
            local mode = last_status and last_status[alias .. '_mode']
            local sfile = last_status and last_status[alias .. '_file']
            if mode == 'playing' and sfile == pl.file and dt > 0 then
                pl.pos = pl.pos + math.min(dt, 5)
                local loop = pl.loop
                if loop and loop['end'] and pl.pos >= loop['end'] then
                    if mb.resume_loop_fix[alias] then
                        mb.resume_loop_fix[alias] = nil
                        play_loop(alias, pl.file, loop, settings.volume)
                    else
                        pl.pos = loop.start
                            + (pl.pos - loop['end'])
                    end
                end
            end
        end
    end
    if now - mb.last_resume_save >= 5
        and (playing.zone.file or playing.battle.file) then
        mb.save_resume()
    end
end

local function stop_alias(alias, fade_out)
    if not playing[alias].file then
        return
    end
    if fade_out and settings.enable_fade and settings.fade_duration > 0 and playing[alias].vol > 0 then
        -- Do not restart a stop-fade that is already running. apply_want
        -- calls stop_alias on every selection tick (0.5s) while a cover is
        -- still marked playing, and restarting the 1.5s fade each time
        -- would prevent it from ever completing, leaving playing.*.file
        -- set forever (stale track name in //mel status / the UI) while the
        -- engine music is re-silenced underneath. A fade-in in progress is
        -- still overridden by the stop-fade.
        local f = fades[alias]
        if not (f.active and f.stop_after and f.to == 0) then
            start_fade(alias, playing[alias].vol, 0, settings.fade_duration, true)
        end
    else
        fades[alias].active = false
        udp_send('STOP ' .. alias)
        playing[alias].file = nil
        playing[alias].vol = 0
        playing[alias].loop = nil
        playing[alias].pos = 0
        playing[alias].pos_stamp = nil
        mb.resume_loop_fix[alias] = nil
        last_vol_sent[alias] = -1
        if alias == 'zone' then
            zone_started_at = nil
            zone_finished_at = nil
        elseif alias == 'battle' then
            battle_started_at = nil
            battle_finished_at = nil
        end
    end
end

-- v1.7.5: an alias that is fading out (stop_after) but is wanted again
-- before the fade completes must be revived in place, not left to STOP
-- and then re-PLAY from vol 0 on the next selection tick. That
-- STOP/restart cycle was the zone<->battle flip-flop in the helper log
-- (each re-PLAY also stop/closed an already-closed alias: MCI 263).
local function revive_alias(alias)
    local f = fades[alias]
    if not (f.active and f.stop_after) then
        return false
    end
    if settings.enable_fade and settings.fade_duration > 0
        and playing[alias].vol < settings.volume then
        start_fade(alias, playing[alias].vol, settings.volume,
            settings.fade_duration, false)
    else
        f.active = false
        send_volume(alias, settings.volume)
    end
    return true
end

-- ========================= engine music (0x05F) ===========================
-- GP_SERV_COMMAND_MUSIC, 8-byte packet (same layout as the original):
--   byte opcode = 0x5F, byte size = 0x01, byte pad, byte pad,
--   u16 slot (0=Day 1=Night 2=BattleSolo 3=BattleParty 4=Chocobo
--   5=Death 6=MogHouse 7=Fishing), u16 track.
-- Injected as an incoming packet so the client treats it exactly like a
-- server-sent music change.

local function inject_engine_music(slot, track)
    local ok, payload = pcall(function()
        return ('bbbbHH'):pack(0x5F, 0x01, 0, 0, slot, track)
    end)
    if not ok or not payload then
        return false
    end
    return pcall(windower.packets.inject_incoming, 0x05F, payload)
end

-- Restore the engine's real resident day/night music (captured at zone-in)
-- so a cutscene that draws its music from the resident zone slot has the
-- correct track available. Track 0 is silence, so a saved 0 is skipped
-- (see restore_engine_music).
local function engine_restore()
    if saved_bgm.day and saved_bgm.day ~= 0 then
        inject_engine_music(0, saved_bgm.day)
    end
    if saved_bgm.night and saved_bgm.night ~= 0 then
        inject_engine_music(1, saved_bgm.night)
    end
end

-- Silence the engine's music slots (track 0): day, night, battle solo and
-- battle party. Used on event end so a lingering cutscene track does not
-- overlap the resuming cover, and when a cover starts so engine music that
-- is already playing (e.g. field music in a zone that has a battle cover
-- but no day/night cover) does not overlap the cover. Track 0 is the
-- original's default silence id; adjust after a live test if it is not
-- silent on this client build.
local function engine_silence()
    inject_engine_music(0, 0)
    inject_engine_music(1, 0)
    inject_engine_music(2, 0)
    inject_engine_music(3, 0)
    engine_silenced = true
end

-- Put the engine's resident music back (used when the addon or the current
-- zone is turned off mid-zone, so native BGM resumes). Track 0 is silence,
-- so a saved 0 (zones like Qufim Island carry day/night 0 in 0x00A and get
-- their field music from the server via 0x05F) is skipped, not injected --
-- injecting 0 would re-silence the slot the server is about to start.
local function restore_engine_music()
    if saved_bgm.day and saved_bgm.day ~= 0 then
        inject_engine_music(0, saved_bgm.day)
    end
    if saved_bgm.night and saved_bgm.night ~= 0 then
        inject_engine_music(1, saved_bgm.night)
    end
    if saved_bgm.solo and saved_bgm.solo ~= 0 then
        inject_engine_music(2, saved_bgm.solo)
    end
    if saved_bgm.party and saved_bgm.party ~= 0 then
        inject_engine_music(3, saved_bgm.party)
    end
    engine_silenced = false
end

-- Arm the post-start silence retries (v1.5.9): re-silence at +1s, then
-- every 2s until +8s. Called when a cover starts and on login. The tick
-- (check_silence_retries) only fires while a cover is actually playing,
-- so arming early is harmless; a re-silence that finds no cover playing
-- is skipped, not queued.
local function arm_silence_retries()
    local now = os.clock()
    silence_retry_next = now + 1
    silence_retry_end = now + 8
end

-- Prerender-tick worker for the retries above. A single engine_silence()
-- can land before the engine music has started (client still loading the
-- zone after login) or be re-asserted by the engine re-opening its track;
-- re-issuing it a few times over the first seconds after a cover starts
-- covers both. Stops on its own after the window ends.
local function check_silence_retries(now)
    if not silence_retry_next then
        return
    end
    if now >= silence_retry_end then
        silence_retry_next = nil
        return
    end
    if now >= silence_retry_next then
        if playing.zone.file or playing.battle.file then
            engine_silence()
        end
        silence_retry_next = now + 2
    end
end

-- ============================ cutscene handoff ============================
-- Packet-based only (Phase 1). 0x034 (event start) arms a 1.5s debounce so
-- brief events (gathering, item pickups, quick NPC dialog) never pause the
-- music; a 0x052 that arrives first cancels the pending pause. 0x032 (NPC
-- talk) never pauses. While in a cutscene the selection tick holds its
-- state and the cover is paused, not stopped.

local function enter_cutscene()
    in_cutscene = true
    cutscene_owned = false
    cancel_fades()
    if playing.zone.file then
        udp_send('PAUSE zone')
        cutscene_owned = true
    end
    if playing.battle.file then
        udp_send('PAUSE battle')
        cutscene_owned = true
    end
    if cutscene_owned then
        engine_restore()
    end
end

local function exit_cutscene()
    in_cutscene = false
    cutscene_pending_at = nil
    if cutscene_owned then
        engine_silence()
        -- If the game window is unfocused, leave the cover paused and let
        -- the focus check resume it when the player tabs back in.
        local focused = true
        if settings.pause_on_unfocus then
            local ok, f = pcall(windower.has_focus)
            focused = ok and f or false  -- fail closed (v1.8.5)
        end
        if focused then
            if playing.zone.file then
                udp_send('RESUME zone')
            end
            if playing.battle.file then
                udp_send('RESUME battle')
            end
        else
            focus_paused = true
        end
    end
    cutscene_owned = false
end

-- ======================= engine signal (MelodielHelper) ========================
-- MelodielHelper (libs/_MelodielHelper.dll) hooks the game's .bgw file opens and
-- writes <addon>\engine_music.signal ("<counter> <music_id> <tick>").
-- Some cutscene scores start client-side with zero network traffic, so no
-- packet can see them — the signal file is the only way to know the engine
-- just started a track. Polled every 0.15s from the prerender tick.
--   * music_id 0 = the engine's silence slot: ignore.
--   * music_id matching a resident zone track (saved_bgm) = the engine
--     re-opening its own (silenced) track: ignore, re-silence the slots.
--   * any other music_id while a cover is playing = a cutscene score the
--     addon did not silence: pause the cover (engine handoff) so the score
--     plays alone. The cover resumes when the engine goes back to a
--     resident track, or on a 0x05F / 0x052 / zone change, or after 60s.
local engine_signal = {
    present = false,
    last_poll = 0,
    last_counter = nil,
    last_change = 0,
    last_music = nil,
    last_resilence = 0,
    resilence_interval = 2,
}
local ENGINE_SIGNAL_POLL = 0.15
local ENGINE_HANDOFF_TIMEOUT = 60
local engine_handoff = false
local engine_handoff_at = nil
local melodiel_helper_loaded = false

local function is_resident_engine_track(music_id)
    if not music_id then
        return false
    end
    return music_id == saved_bgm.day or music_id == saved_bgm.night
        or music_id == saved_bgm.solo or music_id == saved_bgm.party
end

local function enter_engine_handoff(music_id)
    engine_handoff = true
    engine_handoff_at = os.clock()
    cancel_fades()
    if playing.zone.file then
        udp_send('PAUSE zone')
    end
    if playing.battle.file then
        udp_send('PAUSE battle')
    end
    -- Hand audio back to the engine so its cutscene score plays alone.
    engine_restore()
end

local function exit_engine_handoff()
    if not engine_handoff then
        return
    end
    engine_handoff = false
    engine_handoff_at = nil
    engine_silence()
    local focused = true
    if settings.pause_on_unfocus then
        local ok, f = pcall(windower.has_focus)
        focused = ok and f or false  -- fail closed (v1.8.5)
    end
    if focused then
        -- Restart the cover from the beginning, like the engine does when
        -- it comes back from chocobo/cutscene music. RESUME would pick up
        -- mid-track where the pause left off.
        if playing.zone.file then
            play_alias('zone', playing.zone.file, settings.volume, true)
        end
        if playing.battle.file then
            play_alias('battle', playing.battle.file, settings.volume, true)
        end
    else
        focus_paused = true
    end
end

local function poll_engine_signal(now)
    if not melodiel_helper_loaded then
        return
    end
    if (now - engine_signal.last_poll) < ENGINE_SIGNAL_POLL then
        return
    end
    engine_signal.last_poll = now

    -- Safety timeout: if the engine music state is unclear, resume the
    -- cover rather than staying paused forever.
    if engine_handoff and engine_handoff_at
        and (now - engine_handoff_at) > ENGINE_HANDOFF_TIMEOUT then
        exit_engine_handoff()
        return
    end

    local f = io.open(windower.addon_path .. 'engine_music.signal', 'r')
    if not f then
        return
    end
    local line = f:read('*l')
    f:close()
    if not line then
        return
    end
    local counter, music_id = line:match('^(%d+)%s+(%-?%d+)')
    if not counter then
        return
    end
    counter = tonumber(counter)
    music_id = tonumber(music_id) or -1

    engine_signal.present = true

    if engine_signal.last_counter == nil then
        -- First read after load: baseline only. The file may hold a stale
        -- entry from before the reload; reacting to it would false-pause.
        engine_signal.last_counter = counter
        return
    end

    if counter ~= engine_signal.last_counter then
        engine_signal.last_counter = counter
        engine_signal.last_change = now
        engine_signal.last_music = music_id
        -- Track 0 is the engine's silence slot; ignore.
        if music_id == 0 then
            return
        end
        -- v1.5.9: if no 0x00A has been captured since load (the login
        -- packet raced the addon), saved_bgm is empty and no engine track
        -- can be recognised as resident -- the login zone's own music
        -- would be misread below as a cutscene score and the cover
        -- wrongly paused. Until the first zone-in, treat any engine track
        -- as the zone's own music and re-silence it instead of handing
        -- off. Not applied mid-handoff: the existing handoff handling
        -- below still owns that case. Normal cutscenes are unaffected --
        -- they arrive via 0x034, not this signal.
        if not bgm_captured and not engine_handoff then
            if playing.zone.file or playing.battle.file then
                if (now - engine_signal.last_resilence) >= engine_signal.resilence_interval then
                    engine_signal.last_resilence = now
                    engine_silence()
                end
            end
            return
        end
        -- The engine re-opens a playing track constantly; a resident track
        -- is the engine streaming its own (silenced) zone music, not a
        -- cutscene. If we are mid-handoff it means the cutscene ended and
        -- the engine is back on zone music: resume the cover.
        if is_resident_engine_track(music_id) then
            if engine_handoff then
                exit_engine_handoff()
            elseif playing.zone.file or playing.battle.file then
                -- Only re-silence the engine while a cover is actually
                -- playing. In an uncovered zone (no cover) the engine's
                -- zone music IS the music; re-silencing it here undid
                -- restore_engine_music() every 2s and left the zone
                -- silent (e.g. Qufim after zoning out of a covered zone).
                if (now - engine_signal.last_resilence) >= engine_signal.resilence_interval then
                    engine_signal.last_resilence = now
                    engine_silence()
                end
            end
            return
        end
        -- An uncovered engine track while a cover is playing: a cutscene
        -- score. Pause the cover so it plays alone.
        if engine_handoff then
            return
        end
        if playing.zone.file or playing.battle.file then
            enter_engine_handoff(music_id)
        end
    end
end

-- ======================= multibox ownership ============================
-- Lock file lines: instance id / heartbeat epoch / focused 0|1 / name.
function mb.read_lock()
    local f = io.open(mb.lock_path, 'r')
    if not f then
        return nil
    end
    local id = f:read('*l')
    local beat = tonumber(f:read('*l') or '')
    local foc = f:read('*l')
    local name = f:read('*l')
    f:close()
    if not id or id == '' or not beat then
        return nil
    end
    return { id = id, beat = beat, focused = (foc == '1'), name = name }
end

function mb.write_lock()
    local name = '?'
    local ok, player = pcall(windower.ffxi.get_player)
    if ok and player and player.name then
        name = player.name
    end
    local f = io.open(mb.lock_path, 'w')
    if not f then
        return false
    end
    f:write(mb.id .. '\n' .. tostring(os.time()) .. '\n'
        .. (mb.raw_focused() and '1' or '0') .. '\n' .. name .. '\n')
    f:close()
    mb.last_heartbeat = os.clock()
    return true
end

-- Client lock (v1.9.3): //mel lock on pins ownership to this
-- character. The pin is a shared heartbeat file (name / epoch) in
-- %TEMP%, refreshed by the locked client; while it is fresh other
-- clients never claim or steal ownership on focus, and the locked
-- client reclaims ownership even unfocused. Focus-pause still
-- applies, so locked music pauses while another window is focused
-- and resumes on return -- it just never switches to the alt's
-- track. If the locked client unloads/crashes the pin goes stale
-- in 6s and normal focus-following ownership resumes.
function mb.my_name()
    local ok, player = pcall(windower.ffxi.get_player)
    if ok and player and player.name and player.name ~= '' then
        return player.name
    end
    return nil
end

function mb.read_pin()
    local f = io.open(mb.pin_path, 'r')
    if not f then return nil end
    local name = f:read('*l')
    local beat = tonumber(f:read('*l') or '')
    f:close()
    if not name or name == '' or not beat then return nil end
    if (os.time() - beat) > mb.stale then return nil end
    return name
end

function mb.write_pin(name)
    local f = io.open(mb.pin_path, 'w')
    if not f then return false end
    f:write(name .. '\n' .. tostring(os.time()) .. '\n')
    f:close()
    mb.last_pin = os.clock()
    return true
end

-- True when a fresh pin names a different character (or we do not
-- know our own name yet, e.g. character select: do not claim).
function mb.pinned_to_other(pin)
    if not pin then return false end
    local mine = mb.my_name()
    return not mine or pin:lower() ~= mine:lower()
end

function mb.become_owner(took_over)
    mb.is_owner = true
    -- v1.9.2: arm resume for the first track selection starts.
    mb.resume_armed_until = os.clock() + 15
    mb.claim_pending_at = nil
    mb.announced = false
    mb.last_announced = nil
    -- Whatever the previous owner left in the helper is not ours:
    -- forget playback state so selection re-PLAYs our track, and
    -- re-PING so helper liveness is proven for this instance.
    playing.zone.file = nil
    playing.battle.file = nil
    cancel_fades()
    -- v1.8.5: unconditional STOP both + DISCORD_CLEAR. The previous
    -- owner may have left a battle loop (or its Discord presence)
    -- running; forgetting our state alone left it audible underneath
    -- this client's music indefinitely.
    udp_send('STOP zone')
    udp_send('STOP battle')
    udp_send('DISCORD_CLEAR')
    mb.discord_last = nil
    last_status = nil
    ui.previewing = false
    zone_started_at = nil
    battle_started_at = nil
    last_vol_sent.zone = -1
    last_vol_sent.battle = -1
    -- v1.8.4: taking over while unfocused (stale lock from a crashed/
    -- throttled owner) must silence whatever the previous owner left
    -- playing in the helper. Our playing.* is nil, so check_focus
    -- alone would never PAUSE it and music played out of focus.
    if not game_focused() then
        udp_send('PAUSE zone')
        udp_send('PAUSE battle')
        focus_paused = true
        focus_pause_reassert_at = os.clock() + 1
    else
        focus_paused = false
    end
    helper_ok = false
    mb.last_lease = 0
    mb.lease_owned_since = nil
    ping_sent_at = nil
    last_ping = os.clock() - 10  -- force immediate PING next tick
    last_selection = 0
    if took_over or mb.was_owner then
        chat(207, 'This client now owns Melodiel music (multibox).')
    end
    mb.was_owner = true
end

function mb.lose_ownership()
    mb.save_resume()  -- v1.9.2: hand our spot to whoever swaps back
    mb.is_owner = false
    mb.claim_pending_at = nil
    mb.last_announced = nil
    mb.discord_last = nil
    ui.previewing = false
    playing.zone.file = nil
    playing.battle.file = nil
    cancel_fades()
    focus_paused = false
    chat(207, 'Another client took over Melodiel music - this client is silent (multibox).')
end

-- Runs from the prerender tick, throttled to twice a second.
function mb.check(now)
    if (now - mb.last_tick) < 0.5 then
        return
    end
    mb.last_tick = now
    local lock = mb.read_lock()
    local age = lock and (os.time() - lock.beat) or nil
    mb.owner_name = lock and lock.name or nil
    -- v1.9.3 client lock: refresh our pin heartbeat (never overwrite
    -- another character's fresh pin -- first lock wins until it is
    -- turned off or goes stale; //mel lock on forces a new pin).
    local pin = mb.read_pin()
    if settings.lock_owner then
        local mine = mb.my_name()
        if mine and not mb.pinned_to_other(pin)
            and (now - mb.last_pin) >= 1 then
            if mb.write_pin(mine) then pin = mine end
        elseif mine and mb.pinned_to_other(pin)
            and not mb.pin_conflict_warned then
            mb.pin_conflict_warned = true
            chat(167, 'Melodiel lock is held by ' .. pin
                .. ' - this client will not take music until that lock is off (//mel lock on here to force it).')
        end
    end
    mb.pin_name = pin
    local pinned_other = mb.pinned_to_other(pin)

    if mb.is_owner then
        if pinned_other then
            mb.lose_ownership()
            return
        end
        if lock and lock.id ~= mb.id and age <= mb.stale then
            mb.lose_ownership()
            return
        end
        if (now - mb.last_heartbeat) >= 1 then
            mb.write_lock()
        end
        return
    end

    -- Verify a claim we wrote last tick: if someone overwrote it, back
    -- off briefly instead of two instances flip-flopping the lock.
    if mb.claim_pending_at then
        if pinned_other then
            mb.claim_pending_at = nil
        elseif lock and lock.id == mb.id then
            mb.become_owner(mb.announced)
        else
            mb.claim_pending_at = nil
            mb.claim_retry_at = now + 2
        end
        return
    end
    if now < mb.claim_retry_at then
        return
    end

    local absent_or_stale = (not lock) or age > mb.stale
    -- Locked client reclaims even unfocused / from a focused owner;
    -- a client locked out by another character's pin never claims.
    local steal = lock and not absent_or_stale
        and (settings.lock_owner
            or (mb.raw_focused() and not lock.focused))
    if not pinned_other and (absent_or_stale or steal) then
        if mb.write_lock() then
            mb.claim_pending_at = now
        else
            -- Lock file unwritable (no %TEMP%?): fall back to owning
            -- outright, i.e. pre-v1.7.6 behaviour, rather than silence.
            mb.become_owner(false)
        end
    elseif not mb.announced then
        mb.announced = true
        if pinned_other then
            chat(207, 'Melodiel music is locked to ' .. pin
                .. ' - this client stays silent (//mel lock off on that client to release).')
        else
            chat(207, 'Another client owns Melodiel music - this client is silent until it is focused (multibox).')
        end
    end
end

-- Focus pause: when the game window loses focus (alt-tab), pause the cover
-- so it does not keep playing while the player is doing something else;
-- resume when the window regains focus. Independent of the cutscene pause:
-- while a cutscene owns the pause, the focus check leaves it alone.
local function check_focus()
    if not settings.pause_on_unfocus then
        -- Toggled off while focus-paused: hand the cover back (unless a
        -- cutscene/handoff owns the pause).
        if focus_paused and not in_cutscene and not engine_handoff then
            if playing.zone.file then
                udp_send('RESUME zone')
            end
            if playing.battle.file then
                udp_send('RESUME battle')
            end
            focus_paused = false
        end
        return
    end
    if not game_focused() then
        -- v1.7.4: pause on the focus-loss transition AND re-assert once a
        -- second while unfocused. The old one-shot pause was defeated by
        -- any track change while alt-tabbed (apply_want/play_alias had no
        -- focus guard, and focus_paused already being true blocked a
        -- second pause) -- e.g. battle/zone transitions under combat
        -- automation kept the music playing out of focus. Pausing during
        -- a cutscene/handoff too is harmless (already paused); only the
        -- resume side must wait for them to end.
        local now = os.clock()
        if not focus_paused or now >= focus_pause_reassert_at then
            -- v1.8.4: PAUSE both aliases unconditionally. Gating on
            -- playing.*.file missed helper playback this instance did
            -- not start (previous multibox owner / helper resync),
            -- which then kept playing while unfocused.
            udp_send('PAUSE zone')
            udp_send('PAUSE battle')
            focus_paused = true
            focus_pause_reassert_at = now + 1
        end
    elseif focus_paused and not in_cutscene and not cutscene_pending_at
        and not engine_handoff then
        if playing.zone.file then
            udp_send('RESUME zone')
        end
        if playing.battle.file then
            udp_send('RESUME battle')
        end
        focus_paused = false
    end
end

-- =========================== track selection ==============================

local function is_engaged()
    local p = windower.ffxi.get_player()
    if not p or p.status ~= 1 then
        return false
    end
    local t = windower.ffxi.get_mob_by_target('t')
    if t == nil then
        return true -- status 1 but target cleared mid-fight: still in battle
    end
    if t.spawn_type == 16 then
        return true
    end
    return false
end

-- Desired playback state. Returns one of:
--   { alias = 'zone',   file = <path> }  play this zone track
--   { alias = 'battle', file = <path> }  play this battle/boss track
--   { alias = nil }                      stop everything
--   { alias = 'hold' }                   do not change anything (cutscene)
local function compute_want(now)
    local info = windower.ffxi.get_info()
    if not info or not info.logged_in then
        return { alias = nil }
    end
    if not settings.enabled then
        return { alias = nil }
    end
    local zone = info.zone
    if not zone then
        return { alias = nil }
    end
    local canon = get_canonical_zone(zone)
    if settings.disabled_zones[tostring(canon)] then
        return { alias = nil }
    end
    if in_cutscene or cutscene_pending_at or engine_handoff then
        return { alias = 'hold' }
    end

    -- In a Mog House, play the Mog House theme instead of the zone track.
    -- Detected via get_info().mog_house (reliable); the residential zone
    -- itself would otherwise just play that city's track.
    local zone_file
    if info.mog_house then
        zone_file = moghouse_track_for()
    else
        zone_file = zone_track_for(canon)
    end

    if is_engaged() then
        -- Engagement drives the music here, not a party claim.
        claim_boss_playing = false
        if engage_since == nil then
            engage_since = now
        end
        disengage_since = nil
        -- Desired battle track for this fight: a boss theme if the target
        -- matches one, else the zone's battle theme (party preferred when
        -- in a party, else solo, falling back to the other variant).
        local bf = nil
        if settings.enable_battle then
            bf = get_target_boss_file() or battle_track_for(canon)
        end
        -- Already playing the right battle track (re-engaged during the
        -- end grace): keep it, no delay, no restart.
        if bf and playing.battle.file == bf then
            return { alias = 'battle', file = bf }
        end
        -- The battle track is the same file as the zone track (a zone
        -- whose field and battle themes are one track, e.g. Sortie):
        -- keep the zone alias playing instead of restarting the same
        -- file on the battle alias. Boss themes are different files,
        -- so they still switch over to the battle alias.
        if bf and zone_file and bf == zone_file then
            return { alias = 'zone', file = bf }
        end
        if bf then
            if (now - engage_since) >= settings.battle_delay then
                return { alias = 'battle', file = bf }
            end
            -- Still inside the engage delay: stay on the zone theme.
            if zone_file then
                return { alias = 'zone', file = zone_file }
            end
            return { alias = nil }
        end
        -- Engaged but no battle track for this zone: keep the zone theme.
        if zone_file then
            return { alias = 'zone', file = zone_file }
        end
        return { alias = nil }
    else
        -- Not engaged.
        if engage_since ~= nil then
            engage_since = nil
            if playing.battle.file then
                disengage_since = now
            end
        end
        -- End grace: keep the battle theme briefly after disengage so
        -- chaining mobs does not flicker back to the zone theme.
        if disengage_since and playing.battle.file
            and (now - disengage_since) < BATTLE_END_GRACE then
            return { alias = 'battle', file = playing.battle.file }
        end
        disengage_since = nil
        -- Party-claimed boss (v1.6.0): a boss mob claimed by the player's
        -- party plays its boss theme even when the player is not engaged
        -- (Bard/caster who only casts and never engages). Boss tracks
        -- only -- a claimed non-boss mob never triggers this, and zone
        -- battle music still needs engagement.
        local cbf = get_party_claimed_boss_file()
        if cbf then
            claim_boss_playing = true
            -- Already playing it: keep it, no restart.
            if playing.battle.file == cbf then
                return { alias = 'battle', file = cbf }
            end
            -- The boss theme is the same file as the zone track (a zone
            -- whose field and battle themes are one track, e.g. Sortie):
            -- keep the zone alias playing instead of restarting the same
            -- file on the battle alias.
            if zone_file and cbf == zone_file then
                claim_boss_playing = false
                return { alias = 'zone', file = cbf }
            end
            return { alias = 'battle', file = cbf }
        end
        -- A party-claimed boss track was playing but its claim is gone
        -- (boss dead / claim lost): start the same end grace as a
        -- disengage so the music does not cut out instantly. The flag
        -- is cleared here so the grace runs exactly once.
        if claim_boss_playing and playing.battle.file then
            claim_boss_playing = false
            disengage_since = now
            return { alias = 'battle', file = playing.battle.file }
        end
        claim_boss_playing = false
        if zone_file then
            return { alias = 'zone', file = zone_file }
        end
        return { alias = nil }
    end
end

-- Reconcile what is playing with what is wanted. Only switches when the
-- desired track actually changes, so the same file is never restarted.
local function apply_want(want)
    if want.alias == 'hold' then
        return
    end
    if want.alias == 'battle' and want.file then
        pending_zone_file = nil
        if playing.battle.file == want.file then
            -- Already on the right track (possibly mid fade-out from a
            -- brief disengage): revive it instead of STOP + restart.
            revive_alias('battle')
            if playing.zone.file then
                stop_alias('zone', true)
            end
        elseif playing.battle.file ~= want.file then
            if playing.zone.file then
                stop_alias('zone', true)
            end
            -- Silence engine music already playing (field music in a zone
            -- with a battle cover but no day/night cover keeps playing
            -- otherwise, so both tracks are heard at once).
            engine_silence()
            arm_silence_retries()
            play_alias('battle', want.file, settings.volume, true)
        end
    elseif want.alias == 'zone' and want.file then
        if playing.zone.file == want.file then
            pending_zone_file = nil
            revive_alias('zone')
            if playing.battle.file then
                stop_alias('battle', true)
            end
        elseif playing.zone.file ~= want.file and pending_zone_file ~= want.file then
            if playing.battle.file then
                stop_alias('battle', true)
            end
            -- v1.7.2: day/night (zone -> zone) used to cut abruptly because
            -- both tracks share the zone alias. Fade the old track out
            -- first; tick_fades starts the new one (fading in) when the
            -- fade-out completes.
            if playing.zone.file and not playing.battle.file
                and settings.enable_fade and settings.fade_duration > 0
                and playing.zone.vol > 0 then
                pending_zone_file = want.file
                engine_silence()
                arm_silence_retries()
                stop_alias('zone', true)
                return
            end
            -- Same: silence engine music already playing so the cover is
            -- the only track heard (covers the case where the addon was
            -- loaded mid-zone, after the engine music had started).
            engine_silence()
            arm_silence_retries()
            play_alias('zone', want.file, settings.volume, true)
        end
    else
        -- No cover wanted. Restore the engine music when a cover was
        -- actually playing and just stopped (a transition), OR when the
        -- engine is still silenced from an earlier cover. The second case
        -- is the zone-change path: 0x00B stops the cover and clears
        -- playing.*.file on zone-out, so had_cover is false by the time
        -- the new (uncovered) zone is evaluated, but the engine slots
        -- are still silenced and must be restored or the zone is silent.
        local had_cover = false
        if playing.zone.file then
            stop_alias('zone', true)
            had_cover = true
        end
        if playing.battle.file then
            stop_alias('battle', true)
            claim_boss_playing = false
            had_cover = true
        end
        if had_cover or engine_silenced then
            restore_engine_music()
        end
    end
end

-- Idle replay: when the zone track finishes naturally (STATUS reports the
-- zone alias stopped with its file still on it) and the addon still wants
-- zone music, re-PLAY the same file after idle_replay_delay seconds. If
-- the track has a loop region (loops.txt), loop that region instead of
-- restarting from the beginning.
local function check_idle_replay(now)
    if ui.previewing then
        return  -- v1.8.5: a finished preview ends, it does not loop
    end
    if not settings.enable_idle_replay then
        return
    end
    if not last_status then
        return
    end
    if in_cutscene or cutscene_pending_at or engine_handoff then
        return
    end
    if not settings.enabled then
        return
    end
    -- Never re-issue a play while the game window is out of focus: the
    -- helper's manual loop polling also refuses to restart a paused
    -- alias, and this guard keeps the Lua side from overriding that.
    if focus_paused then
        return
    end
    if is_engaged() then
        return
    end
    local zone_file = playing.zone.file
    if not zone_file then
        return
    end
    if last_status.zone_mode == 'stopped' and last_status.zone_file == zone_file then
        -- Only trust "stopped" if the track has been playing a while, so a
        -- STATUS read landing right after PLAY does not false-trigger.
        if zone_started_at and (now - zone_started_at) > 5 then
            if not zone_finished_at then
                zone_finished_at = now
            end
            if (now - zone_finished_at) >= settings.idle_replay_delay then
                zone_finished_at = nil
                local loop = playing.zone.loop
                if loop then
                    play_loop('zone', zone_file, loop, settings.volume)
                else
                    play_alias('zone', zone_file, settings.volume, false)
                end
            end
        end
    else
        zone_finished_at = nil
    end
end

-- Battle loop: battle tracks play once and stop (no idle replay). When a
-- battle track with a loop region finishes mid-fight and the addon still
-- wants battle music, loop that region instead of going silent.
local function check_battle_loop(now)
    if not last_status then
        return
    end
    if in_cutscene or cutscene_pending_at or engine_handoff then
        return
    end
    if not settings.enabled then
        return
    end
    -- Never re-issue a play while the game window is out of focus (see
    -- check_idle_replay: the helper will not restart a paused loop).
    if focus_paused then
        return
    end
    -- Battle loop runs while engaged, or while a party-claimed boss track
    -- is playing (v1.6.0: the player may never engage, e.g. Bard/caster,
    -- so engagement alone would leave the claimed-boss track playing
    -- once and never looping).
    if not is_engaged() and not claim_boss_playing then
        return
    end
    local battle_file = playing.battle.file
    if not battle_file then
        return
    end
    local loop = playing.battle.loop
    if not loop then
        return
    end
    if last_status.battle_mode == 'stopped' and last_status.battle_file == battle_file then
        -- Only trust "stopped" if the track has been playing a while, so a
        -- STATUS read landing right after PLAY does not false-trigger.
        if battle_started_at and (now - battle_started_at) > 5 then
            if not battle_finished_at then
                battle_finished_at = now
            end
            if (now - battle_finished_at) >= settings.idle_replay_delay then
                battle_finished_at = nil
                play_loop('battle', battle_file, loop, settings.volume)
            end
        end
    else
        battle_finished_at = nil
    end
end

-- ============================ packet handling =============================

local function zero_range(data, off0, len)
    -- off0 is a 0-based byte offset; Lua strings are 1-based.
    return data:sub(1, off0) .. string.rep('\0', len) .. data:sub(off0 + len + 1)
end

windower.register_event('incoming chunk', function(id, data, modified, injected, blocked)
    if id == 0x00A then
        -- Zone-in: capture the engine's resident BGM ids before zeroing
        -- them, clear cutscene state, and suppress the engine's zone music
        -- for zones where the addon has a cover.
        local ok, zid = pcall(function() return data:unpack('H', 0x30 + 1) end)
        if ok and zid and #data >= 0x60 then
            zone_from_packet = zid
            pcall(function()
                saved_bgm.day   = data:unpack('H', ENGINE_BGM_OFFSETS.day   + 1)
                saved_bgm.night = data:unpack('H', ENGINE_BGM_OFFSETS.night + 1)
                saved_bgm.solo  = data:unpack('H', ENGINE_BGM_OFFSETS.solo  + 1)
                saved_bgm.party = data:unpack('H', ENGINE_BGM_OFFSETS.party + 1)
            end)
            bgm_captured = true
            in_cutscene = false
            cutscene_pending_at = nil
            cutscene_owned = false
            local canon = get_canonical_zone(zid)
            if settings.enabled and not settings.disabled_zones[tostring(canon)] then
                local new_data = data
                local changed = false
                if has_zone_cover(canon) then
                    new_data = zero_range(new_data, ENGINE_BGM_OFFSETS.day, 2)
                    new_data = zero_range(new_data, ENGINE_BGM_OFFSETS.night, 2)
                    new_data = zero_range(new_data, ENGINE_BGM_OFFSETS.mount, 2)
                    changed = true
                end
                if has_battle_cover(canon) then
                    new_data = zero_range(new_data, ENGINE_BGM_OFFSETS.solo, 2)
                    new_data = zero_range(new_data, ENGINE_BGM_OFFSETS.party, 2)
                    changed = true
                end
                if changed then
                    return new_data
                end
            end
        end
        return nil
    end

    if id == 0x00B then
        -- Zone-out: clear cutscene state. Do NOT stop the cover tracks
        -- here: stopping clears playing.*.file, so the next selection
        -- tick re-PLAYs the track from the beginning -- both during the
        -- black loading screen (the old zone is still the current zone
        -- until zone-in completes) and again on zone-in to a zone that
        -- wants the same file. Leaving the tracks running lets
        -- apply_want decide on the next tick: same file keeps playing
        -- seamlessly, a different file stops the old and starts the new,
        -- and no cover stops it and restores the engine music.
        cutscene_pending_at = nil
        in_cutscene = false
        cutscene_owned = false
        engine_handoff = false
        engine_handoff_at = nil
        engage_since = nil
        disengage_since = nil
        claim_boss_playing = false
        return nil
    end

    if id == 0x034 then
        -- Event start: arm the pause debounce. A 0x052 that arrives first
        -- (brief event) cancels it. 0x032 (NPC talk) never pauses.
        if settings.pause_on_event and not in_cutscene and not cutscene_pending_at then
            cutscene_pending_at = os.clock()
        end
        return nil
    end

    if id == 0x052 then
        -- Event release.
        if cutscene_pending_at then
            cutscene_pending_at = nil -- brief event, never paused
        elseif in_cutscene then
            exit_cutscene()
        end
        if engine_handoff then
            exit_engine_handoff()
        end
        return nil
    end

    if id == 0x05F then
        -- Music change from the server. Block it while a cover is playing
        -- (the server resending the zone/battle track would overlap the
        -- cover), except during a cutscene — cutscene music must get
        -- through — and never block our own injected 0x05F packets.
        if injected then
            return nil
        end
        if not settings.enabled then
            return nil
        end
        if in_cutscene or cutscene_pending_at then
            return nil
        end
        -- An engine music change ends an engine handoff: the engine went
        -- back to its own music, so resume the cover.
        if engine_handoff then
            exit_engine_handoff()
            return nil
        end
        -- Only block the server's music change when the addon actually
        -- covers this zone's music for that slot. Zones whose 0x00A
        -- carries day/night 0 (e.g. Qufim Island: day 0, night 0, solo
        -- 101, party 103) get their field music from the server via
        -- 0x05F after zone-in; blocking it while the previous zone's
        -- cover was still fading out left the zone silent, because the
        -- addon's own restore can only re-inject the 0 in saved_bgm.
        -- Day/night slots (0/1) are blocked only when the zone has a
        -- day/night cover (or a Mog House cover); battle slots (2/3)
        -- only when it has a battle cover. If the zone cannot be
        -- determined, fall back to blocking while a cover is playing.
        -- v1.5.9: for the first LOGIN_WINDOW seconds after login, also
        -- block while the helper is up even if no cover is playing yet:
        -- a server 0x05F in the login burst can start the vanilla track
        -- before the cover exists to block it. Gated on helper_ok so a
        -- dead helper cannot leave the zone silent, and the slot-cover
        -- check below is still the Qufim guard -- zones without a cover
        -- for that slot still get their music.
        local login_window = login_at and (os.clock() - login_at) <= LOGIN_WINDOW
        if playing.zone.file or playing.battle.file or (login_window and helper_ok) then
            if #data >= 8 then
                local ok, slot = pcall(function() return data:unpack('H', 5) end)
                if ok and slot and slot <= 3 then
                    local block = true
                    -- Prefer the zone from the last 0x00A the addon saw:
                    -- get_info().zone can still be the previous zone when
                    -- a server 0x05F arrives in the same burst as the
                    -- 0x00A, which would wrongly block the new zone's
                    -- music (the Qufim case: old zone Mhaura has a cover,
                    -- new zone Qufim does not).
                    local zid = zone_from_packet
                    local mog_house = false
                    if not zid then
                        local info = windower.ffxi.get_info()
                        if info and info.zone then
                            zid = info.zone
                            mog_house = info.mog_house
                        end
                    else
                        local info = windower.ffxi.get_info()
                        if info then
                            mog_house = info.mog_house
                        end
                    end
                    if zid then
                        local canon = get_canonical_zone(zid)
                        if slot <= 1 then
                            block = has_zone_cover(canon)
                                or (mog_house and settings.enable_zone
                                    and (catalog.moghouse_day ~= nil
                                        or catalog.moghouse_night ~= nil))
                        else
                            block = has_battle_cover(canon)
                        end
                    end
                    if block then
                        return true
                    end
                end
            end
        end
        return nil
    end

    return nil
end)

-- ================================ tick ====================================

windower.register_event('prerender', function()
    local now = os.clock()

    mb.guarded('ownership', mb.check, now)
    drain_replies()
    mb.send_lease(now)

    -- v1.8.5 helper liveness: STATUS replies stamp mb.last_reply every
    -- second. Silence for 12s while supposedly connected = helper died
    -- or hung; drop helper_ok so the warn/auto-start path below runs
    -- and recovery resyncs playback + Discord. Periodic PING keeps the
    -- stamp honest even if STATUS polling stalls.
    if mb.is_owner and helper_ok then
        if (now - last_ping) >= 5 then
            udp_ping(now)
        end
        if mb.last_reply > 0 and (now - mb.last_reply) > 12 then
            helper_ok = false
            helper_warned = false
            last_status = nil
            mb.discord_last = nil
            ping_sent_at = now - 3  -- warn/auto-start on this tick
            chat(167, 'melodiel_helper.exe stopped responding - will try to restart it.')
        end
    end

    -- v1.8.5 preview auto-stop: preview track finished (STATUS stopped
    -- on the same file, playing >5s) -> end preview, resume selection.
    if ui.previewing and mb.is_owner and last_status
        and last_status.zone_mode == 'stopped'
        and playing.zone.file and last_status.zone_file == playing.zone.file
        and zone_started_at and (now - zone_started_at) > 5 then
        ui.previewing = false
        playing.zone.file = nil
        last_selection = 0
        chat(207, 'Preview finished - resuming normal music.')
    end

    -- Helper liveness: warn once if no PONG arrives ~2s after a PING, and
    -- re-PING every 10s while it is down so a later-started helper is found.
    -- With auto-start on, the first timeout starts the helper instead of
    -- just warning; retries are cooldown-gated inside try_start_helper.
    if mb.is_owner and not helper_ok then
        if ping_sent_at and (now - ping_sent_at) > 2 and not helper_warned then
            helper_warned = true
            if settings.autostart_helper then
                try_start_helper(now, false)
            else
                chat(167, 'melodiel_helper.exe is not responding on 127.0.0.1:5060. Start melodiel_helper.exe - no music will play until it is running.')
            end
        end
        if settings.autostart_helper and helper_warned then
            try_start_helper(now, true)
        end
        if (now - last_ping) >= 10 then
            udp_ping(now)
        end
    end

    if mb.is_owner then
        tick_fades(now)
        mb.guarded('resume pos', mb.pos_tick, now)
    end

    -- Cutscene debounce: 0x034 arrived and the event is still going.
    if cutscene_pending_at and (now - cutscene_pending_at) >= CUTSCENE_DEBOUNCE then
        cutscene_pending_at = nil
        enter_cutscene()
    end

    -- Focus pause: pause the cover when the game window loses focus.
    if mb.is_owner then
        mb.guarded('focus', check_focus)
    end

    -- Track selection, at most every 0.5s. Skipped while a browser
    -- preview is playing, so the selection does not override it.
    if (now - last_selection) >= SELECT_INTERVAL then
        last_selection = now
        if not ui.previewing then
            local ok, want = pcall(compute_want, now)
            if not ok then mb.guarded('selection-error', function() error(want) end) end
            -- v1.7.5: while unfocused (pause_on_unfocus on) hold the
            -- current paused track; do not apply zone<->battle
            -- transitions under combat automation. compute_want still
            -- runs so engage/disengage timers stay current, and the
            -- first tick after refocus applies the correct track once.
            if ok and want and mb.is_owner and game_focused() then
                mb.guarded('apply', apply_want, want)
            end
        end
    end

    -- Browser panel refresh, at most twice a second while open.
    if ui.open and (now - ui.last_render) >= 0.5 then
        mb.guarded('panel', ui_render)
    end

    -- Keep the skin picture + border glued to the browser panel while
    -- it is dragged (mel_sync_visuals_to_panel no-ops when the panel
    -- has not moved and the size is unchanged).
    if ui.open and ui.panel then
        mb.guarded('skin visuals', mel_sync_visuals_to_panel)
    end

    -- STATUS poll, at most once per second (drives idle replay).
    if mb.is_owner and (now - last_status_poll) >= STATUS_INTERVAL then
        last_status_poll = now
        udp_send('STATUS')
        mb.discord_update()
    end

    if mb.is_owner then
        mb.guarded('idle replay', check_idle_replay, now)
        mb.guarded('battle loop', check_battle_loop, now)
    end
    mb.guarded('engine signal', poll_engine_signal, now)
    mb.guarded('silence retries', check_silence_retries, now)
end)

-- Login (v1.5.9): the login 0x00A can arrive before the addon is ready,
-- so the engine's area music may already be playing when the cover
-- starts -- and if the same track was already playing before logout,
-- apply_want no-ops (same file) and never silences at all. Reset the
-- packet zone (stale after logout would misdirect the 0x05F block),
-- force an immediate re-selection, and arm the silence retries so the
-- login window is covered even when no cover (re)starts.
windower.register_event('login', function()
    zone_from_packet = nil
    login_at = os.clock()
    last_selection = 0
    arm_silence_retries()
end)

-- v1.8.5: logout clears Discord presence + preview (presence used to
-- stay up on character select).
windower.register_event('logout', function()
    ui.previewing = false
    if mb.is_owner then
        udp_send('DISCORD_CLEAR')
        mb.discord_last = nil
    end
end)

windower.register_event('zone change', function(new_zone, old_zone)
    -- Force a re-selection on the next tick (the 0x00A handler has already
    -- cleared cutscene state and suppressed the engine slots).
    last_selection = 0
    mb.discord_update()
end)

windower.register_event('unload', function()
    if ui.panel then
        pcall(function() ui.panel:hide() end)
    end
    mel_destroy_visuals()
    -- v1.7.6 multibox: only the owner stops playback, and it no longer
    -- QUITs the helper -- another client may be about to take over and
    -- needs it. Releasing the lock lets that client claim within a
    -- second. Single-box, the helper simply idles (no audio) and the
    -- next load reuses it. A non-owner unload touches nothing.
    if mb.is_owner then
        mb.save_resume()  -- v1.9.2: reload resumes at the same spot
        -- v1.9.1: release the helper lease (unfocused, 1ms ttl) so the
        -- next instance id -- a reload of this client or another
        -- client taking over -- is not rejected ERR lease owned until
        -- this id's focused lease expires (up to 5s of spam/paused
        -- music). Same-owner lease is always accepted by the helper.
        if mb.helper_supports_lease() then
            udp_send('LEASE ' .. mb.id .. ' 0 1')
        end
        udp_send('DISCORD_CLEAR')
        mb.discord_last = nil
        udp_send('STOP zone')
        udp_send('STOP battle')
        local lock = mb.read_lock()
        if lock and lock.id == mb.id then
            os.remove(mb.lock_path)
        end
        mb.is_owner = false
    end
    save_settings()
end)

-- Browser UI constants (declared here, before the skin section, so the
-- skin alignment helpers can use UI_WIDTH).
local UI_PAGE_ROWS = 10
local UI_WIDTH = 56
local UI_FONT_SIZE = 12
local UI_TAB_LINE = 4  -- 0-based line index of the tab row in the panel

-- ================================ skins ===================================
-- The browser panel's look: font, size, background, palette, border,
-- background picture, corner radius, text alignment. Skins live in
-- skins/ (one file per skin, each returning a table); switch with
-- //mel skin <name>, list with //mel skins. MEL_DEFAULT_SKIN is the
-- built-in fallback: it reproduces the v1.6.0 look exactly, and any field
-- a skin file omits falls back to it, so a skin can override a single
-- color. The MEL_* locals hold the ACTIVE skin's values (updated by
-- mel_apply_skin()); the render code reads them, so switching skins
-- re-renders immediately, no reload.
--
-- Field names match the stats addon wherever they apply, so a skin's
-- look is portable between the two addons. Fields Melodiel's single-font
-- browser panel cannot use (it is one `texts` object, not per-line
-- primitives) are still accepted and merged, but have no effect here:
-- hdr_size, layout, cols, cell_w, section_header_*, label_color,
-- value_color, value_font, line_spacing, section_spacing,
-- hidden_sections, section_order, stroke_color, stroke_width, and
-- title / title_font / title_size (the title line is generated:
-- 'Melodiel <version> — <zone> ...'). title_color DOES apply (it sets
-- the title line color). text_align centers/right-aligns the title,
-- the tab row, and the list/detail lines; the default on every shipped
-- skin is 'left', the v1.6.0 look.
--
-- `images` is optional: older Windower builds may not ship the library.
-- A missing library can never break the addon — background pictures and
-- borders just don't draw (a skin that asks for one gets a chat warning).
local _has_images, images = pcall(require, 'images')
if not _has_images then images = nil end

local MEL_DEFAULT_SKIN = {
    name = 'default',
    font = 'Consolas',
    hdr_size = 12,   -- accepted, unused: the panel has one font size
    val_size = 12,   -- the panel's font size
    pad = 6,
    cols = 4,        -- accepted, unused (no grid in the browser)
    cell_w = 12,     -- accepted, unused
    layout = 'grid', -- accepted, unused (the browser is one layout)
    bg = { r = 0, g = 0, b = 0, alpha = 200 },
    palette = {
        white  = {255, 255, 255}, dim    = {160, 160, 160},
        blue   = {120, 180, 255}, amber  = {255, 210, 120},
        red    = {255, 100, 100}, green  = {120, 255, 120},
        cyan   = {100, 200, 255}, purple = {205, 160, 255},
        orange = {255, 180, 120}, rose   = {255, 160, 190},
        header = {255, 220, 0},
    },
    -- Window border: a real frame around the panel, drawn as image
    -- prims (a texts backing rect would cover a background picture —
    -- all text renders above all images in Windower).
    -- border_size 0 = no border (the default look).
    border_color = nil,   -- {r, g, b} frame color; nil = no border
    border_size = 0,      -- frame thickness in pixels (0 = none)
    -- Background picture: path relative to the addon folder, e.g.
    -- 'skins/backgrounds/ffxi.png'. Stretched to fill the panel. A
    -- missing file falls back to the solid bg color with a warning.
    background_image = nil,
    image_alpha = nil,    -- 0-255 (or a 0-1 fraction); nil = bg.alpha
    -- Window title: the title line is generated (version + zone), so
    -- title / title_font / title_size are accepted but unused;
    -- title_color sets the title line color (nil = palette.header).
    title = nil,
    title_color = nil,
    title_font = nil,
    title_size = nil,
    show_title = true,    -- false hides the title line entirely
    -- Section headers: accepted, unused (the browser has no sections).
    section_header_color = nil,
    section_header_font = nil,
    section_header_size = nil,
    section_header_style = 'dashes',
    show_section_headers = true,
    label_color = nil,    -- accepted, unused
    value_color = nil,    -- accepted, unused
    value_font = nil,     -- accepted, unused
    line_spacing = 0,     -- accepted, unused (one texts object)
    section_spacing = 0,  -- accepted, unused
    hidden_sections = nil, -- accepted, unused
    section_order = nil,  -- accepted, unused
    -- Text outline: accepted, unused (the texts object exposes no
    -- stroke setting).
    stroke_color = nil,
    stroke_width = 0,
    -- Rounded corners: 0 = square corners (the default look); any
    -- positive value = rounded corners using the shipped ~10px corner
    -- treatment (rounded background picture / rounded fill + rounded
    -- border arcs). The exact radius is fixed by the shipped assets.
    corner_radius = 0,
    -- Text alignment: 'left' (the default, the v1.6.0 look), 'center',
    -- or 'right'. Centers/right-aligns the title, the tab row, and the
    -- list/detail lines. Anything else falls back to 'left'.
    text_align = 'left',
}

-- Active skin values (updated by mel_apply_skin()), in one table so the
-- main chunk stays under Lua 5.1's 200-local limit.
local MEL = {
    font = MEL_DEFAULT_SKIN.font,
    font_size = MEL_DEFAULT_SKIN.val_size,
    pad = MEL_DEFAULT_SKIN.pad,
    bg = { r = 0, g = 0, b = 0 },
    bg_alpha = MEL_DEFAULT_SKIN.bg.alpha,
    border_size = 0,
    border_color = nil,
    bg_image = nil,
    image_alpha = nil,
    corner_radius = 0,
    text_align = 'left',
    show_title = true,
    -- Color codes used by the render (rebuilt by mel_apply_skin() from
    -- the active palette). c_sel is the selection-highlight color.
    c_title = '\\cs(255,220,0)',
    c_sel = '\\cs(120,255,120)',
    c_cur = '\\cs(100,200,255)',
    c_mut = '\\cs(160,160,160)',
}

-- Merge a skin file's table over the default: any field the file omits
-- falls back to the default skin's value (bg / palette merge per-key, so
-- a skin can override a single color). Numbers are sanitized so a bad
-- value can't break the layout math.
local function mel_merge_skin(tbl)
    local s = {}
    for k, v in pairs(MEL_DEFAULT_SKIN) do s[k] = v end
    if type(tbl) == 'table' then
        for k, v in pairs(tbl) do s[k] = v end
        if type(tbl.bg) == 'table' then
            local bg = {}
            for k, v in pairs(MEL_DEFAULT_SKIN.bg) do bg[k] = v end
            for k, v in pairs(tbl.bg) do bg[k] = v end
            s.bg = bg
        end
        if type(tbl.palette) == 'table' then
            local pal = {}
            for k, v in pairs(MEL_DEFAULT_SKIN.palette) do pal[k] = v end
            for k, v in pairs(tbl.palette) do pal[k] = v end
            s.palette = pal
        end
    end
    local function num(v, fb, lo, hi)
        v = tonumber(v)
        if not v then return fb end
        if lo and v < lo then v = lo end
        if hi and v > hi then v = hi end
        return v
    end
    s.font = type(s.font) == 'string' and s.font ~= '' and s.font
             or MEL_DEFAULT_SKIN.font
    s.hdr_size = num(s.hdr_size, MEL_DEFAULT_SKIN.hdr_size, 8, 32)
    s.val_size = num(s.val_size, MEL_DEFAULT_SKIN.val_size, 8, 32)
    s.pad = num(s.pad, MEL_DEFAULT_SKIN.pad, 0, 40)
    s.cols = math.floor(num(s.cols, MEL_DEFAULT_SKIN.cols, 1, 8))
    s.cell_w = math.floor(num(s.cell_w, MEL_DEFAULT_SKIN.cell_w, 4, 40))
    s.layout = (s.layout == 'sections') and 'sections' or 'grid'
    s.border_size = math.floor(num(s.border_size, 0, 0, 8))
    local function rgb(v, fb)
        if type(v) ~= 'table' then return nil end
        local r = v[1] ~= nil and v[1] or v.r
        local g = v[2] ~= nil and v[2] or v.g
        local b = v[3] ~= nil and v[3] or v.b
        return { num(r, fb, 0, 255), num(g, fb, 0, 255),
                 num(b, fb, 0, 255) }
    end
    s.border_color = rgb(s.border_color, 255)
    s.background_image = (type(s.background_image) == 'string'
        and s.background_image ~= '') and s.background_image or nil
    if s.image_alpha ~= nil then
        local a = tonumber(s.image_alpha)
        if a then
            if a > 0 and a <= 1 then a = a * 255 end
            s.image_alpha = math.floor(math.max(0, math.min(255, a)))
        else
            s.image_alpha = nil
        end
    end
    s.title = (type(s.title) == 'string' and s.title ~= '')
              and s.title or nil
    s.title_color = rgb(s.title_color, 255)
    s.title_font = (type(s.title_font) == 'string'
        and s.title_font ~= '') and s.title_font or nil
    s.title_size = s.title_size ~= nil
        and num(s.title_size, MEL_DEFAULT_SKIN.hdr_size, 8, 32) or nil
    s.show_title = s.show_title ~= false
    s.section_header_color = rgb(s.section_header_color, 255)
    s.section_header_font = (type(s.section_header_font) == 'string'
        and s.section_header_font ~= '') and s.section_header_font or nil
    s.section_header_size = s.section_header_size ~= nil
        and num(s.section_header_size, MEL_DEFAULT_SKIN.hdr_size, 8, 32)
        or nil
    local styles = { dashes = true, brackets = true, plain = true,
                     line = true }
    s.section_header_style = styles[s.section_header_style]
        and s.section_header_style or 'dashes'
    s.show_section_headers = s.show_section_headers ~= false
    s.label_color = rgb(s.label_color, 255)
    s.value_color = rgb(s.value_color, 255)
    s.value_font = (type(s.value_font) == 'string'
        and s.value_font ~= '') and s.value_font or nil
    s.line_spacing = num(s.line_spacing, 0, 0, 40)
    s.section_spacing = math.floor(num(s.section_spacing, 0, 0, 5))
    local function namelist(v)
        if type(v) ~= 'table' then return nil end
        local out = {}
        for _, n in ipairs(v) do
            if type(n) == 'string' and n ~= '' then
                out[#out + 1] = n
            end
        end
        if #out == 0 then return nil end
        return out
    end
    s.hidden_sections = namelist(s.hidden_sections)
    s.section_order = namelist(s.section_order)
    s.stroke_width = num(s.stroke_width, 0, 0, 10)
    s.stroke_color = rgb(s.stroke_color, 0)
    s.corner_radius = math.floor(num(s.corner_radius, 0, 0, 40))
    local aligns = { left = true, center = true, right = true }
    s.text_align = aligns[s.text_align] and s.text_align or 'left'
    s.bg.r = num(s.bg.r, 0, 0, 255)
    s.bg.g = num(s.bg.g, 0, 0, 255)
    s.bg.b = num(s.bg.b, 0, 0, 255)
    s.bg.alpha = num(s.bg.alpha, MEL_DEFAULT_SKIN.bg.alpha, 0, 255)
    return s
end

local mel_skins = {}       -- name (lowercase) -> merged skin table
local mel_skin_names = {}  -- sorted skin names (for //mel skins)
local mel_skin = MEL_DEFAULT_SKIN  -- active skin

-- Load every skins/*.lua (files starting with '_' are skipped — that's
-- where the template lives). A malformed file is skipped with a chat
-- warning, never a crash; the built-in default is always available.
local function mel_load_skins()
    mel_skins, mel_skin_names = {}, {}
    local dir = windower.addon_path .. 'skins/'
    local files = nil
    if windower.dir then
        local ok, list = pcall(windower.dir, dir)
        if ok and type(list) == 'table' then files = list end
    end
    if not files then
        files = { 'default.lua', 'xiv.lua', 'ffxi.lua', 'ff1.lua' }
    end
    for _, fname in ipairs(files) do
        if type(fname) == 'string' then
            local base = fname:match('([^/\\]+)$') or fname
            if base:sub(-4) == '.lua' and base:sub(1, 1) ~= '_' then
                local name = base:sub(1, -5):lower()
                local chunk, err = loadfile(dir .. base)
                if not chunk then
                    chat(207, 'skin "' .. name .. '" failed to load: '
                        .. tostring(err))
                else
                    local ok, tbl = pcall(chunk)
                    if not ok then
                        chat(207, 'skin "' .. name .. '" error: '
                            .. tostring(tbl))
                    elseif type(tbl) ~= 'table' then
                        chat(207, 'skin "' .. name
                            .. '" did not return a table — skipped')
                    else
                        local s = mel_merge_skin(tbl)
                        s.name = type(s.name) == 'string' and s.name ~= ''
                                 and s.name or name
                        mel_skins[name] = s
                        mel_skin_names[#mel_skin_names + 1] = name
                    end
                end
            end
        end
    end
    table.sort(mel_skin_names)
    if not mel_skins['default'] then
        mel_skins['default'] = mel_merge_skin(MEL_DEFAULT_SKIN)
        mel_skin_names[#mel_skin_names + 1] = 'default'
        table.sort(mel_skin_names)
    end
end

-- Re-read ONE skin file from disk (hot reload): //mel skin <name>
-- picks up an edit without //lua reload melodiel. On failure the
-- previously loaded version stays in mel_skins (the caller falls back
-- to it with a warning); a brand-new file is added to the skin list.
-- Returns true on success, or false + an error message.
local function mel_reload_skin_file(name)
    local key = tostring(name):lower()
    local dir = windower.addon_path .. 'skins/'
    local chunk, err = loadfile(dir .. key .. '.lua')
    if not chunk then return false, err end
    local ok, tbl = pcall(chunk)
    if not ok then return false, tbl end
    if type(tbl) ~= 'table' then
        return false, 'did not return a table'
    end
    local s = mel_merge_skin(tbl)
    s.name = type(s.name) == 'string' and s.name ~= ''
             and s.name or key
    mel_skins[key] = s
    local found = false
    for _, n in ipairs(mel_skin_names) do
        if n == key then found = true break end
    end
    if not found then
        mel_skin_names[#mel_skin_names + 1] = key
        table.sort(mel_skin_names)
    end
    return true
end

-- ── Background picture + border frame (image prims) ─────────────────────
-- Layering in Windower: ALL images render below ALL text objects, and
-- images draw in creation order among themselves. Two consequences:
--   * The background picture is an image prim — it sits below the text,
--     but the main texts background would cover it, so when a picture is
--     shown the main bg goes transparent (alpha 0) and stays on as the
--     (invisible) drag handle + sizing reference.
--   * The border is image prims using a shipped 1x1 white texture tinted
--     to the border color. A texts backing rect was NOT used: a texts
--     object renders above the picture and its solid bg would hide the
--     picture entirely.
-- Rounded corners (corner_radius > 0): the background uses a tinted white
-- rounded-rect fill (rounded_fill.png) instead of the square bg, the
-- background picture is itself a rounded PNG, and the border is four
-- edge prims shortened by the corner radius plus four quarter-circle
-- arc prims (corner_*.png, 10px radius, 2px stroke — the shipped corner
-- treatment). Square corners (corner_radius 0) use the plain edge prims.
-- Skin visuals state (picture + border objects), in one table so the
-- main chunk stays under Lua 5.1's 200-local limit. Asset paths are
-- literals at the use sites; the corner radius is 10px (see
-- mel_sync_visuals_to_panel).
local MELV = {
    bg_image = nil,       -- background picture object
    bg_image_path = nil,  -- its absolute path (rebuild on change)
    bg_image_warned = nil,
    bg_fill = nil,        -- rounded background fill (no-picture skins)
    border = nil,         -- { edges = {top,bottom,left,right}, corners = {tl,tr,bl,br} }
    border_warned = nil,
    last_x = nil, last_y = nil,  -- last panel pos (drag sync)
    last_w = nil, last_h = nil,  -- last panel size
    last_vis = nil,              -- last visibility
}

local function mel_file_exists(path)
    local ok, f = pcall(io.open, path, 'rb')
    if ok and f then f:close() return true end
    return false
end

-- Create one images object (pcall-wrapped: a bad path must never crash
-- the addon). fit = false so the texture stretches to the size we set
-- instead of forcing the prim to the texture's size.
local function mel_make_image(abs_path, color, alpha)
    if not images then return nil end
    local ok, img = pcall(images.new, {
        pos = { x = settings.ui_pos.x, y = settings.ui_pos.y },
        size = { width = 1, height = 1 },
        color = { alpha = alpha or 255,
                  red = color and color[1] or 255,
                  green = color and color[2] or 255,
                  blue = color and color[3] or 255 },
        texture = { path = abs_path, fit = false },
        draggable = false,
        visible = false,
    })
    if not ok or not img then return nil end
    return img
end

local function mel_visuals_active()
    return MELV.bg_image ~= nil or MELV.bg_fill ~= nil or MELV.border ~= nil
end

-- (Re)build the picture + frame objects for the current skin. Called
-- from mel_apply_skin (and only there — positioning/sizing happens in
-- mel_sync_visuals_to_panel). The panel bg alpha is set here too when
-- the panel already exists (at load it has not been created yet, and
-- ui_ensure_panel applies the same rule on creation).
local function mel_sync_skin_visuals()
    -- ── Background picture ──
    if MEL.bg_image and images then
        local abs = windower.addon_path .. MEL.bg_image
        if MELV.bg_image_path ~= abs then
            if MELV.bg_image then pcall(images.destroy, MELV.bg_image) end
            MELV.bg_image, MELV.bg_image_path = nil, nil
            if mel_file_exists(abs) then
                MELV.bg_image = mel_make_image(abs, {255, 255, 255},
                                              MEL.image_alpha or 255)
                if MELV.bg_image then MELV.bg_image_path = abs end
            end
            -- v1.8.5: skin PNGs are not shipped (Lua-only updates);
            -- missing picture = silent solid-color fallback, no warning.
            if not MELV.bg_image then MELV.bg_image_warned = abs end
        end
        if MELV.bg_image then
            pcall(function()
                MELV.bg_image:alpha(MEL.image_alpha or 255)
            end)
        end
    else
        if MEL.bg_image and not images then
            MELV.bg_image_warned = 'no-images-lib'  -- silent fallback (v1.8.5)
        end
        if MELV.bg_image then pcall(images.destroy, MELV.bg_image) end
        MELV.bg_image, MELV.bg_image_path = nil, nil
    end
    -- ── Rounded background fill (rounded skin, no picture) ──
    if MEL.corner_radius > 0 and not MELV.bg_image then
        if not MELV.bg_fill then
            local fill = windower.addon_path .. 'skins/backgrounds/rounded_fill.png'
            if mel_file_exists(fill) then
                MELV.bg_fill = mel_make_image(fill,
                    { MEL.bg.r, MEL.bg.g, MEL.bg.b }, MEL.bg_alpha)
            end
            if not MELV.bg_fill then MELV.bg_image_warned = 'no-fill' end  -- silent (v1.8.5)
        end
        if MELV.bg_fill then
            pcall(function()
                MELV.bg_fill:color(MEL.bg.r, MEL.bg.g, MEL.bg.b)
            end)
            pcall(function() MELV.bg_fill:alpha(MEL.bg_alpha) end)
        end
    else
        if MELV.bg_fill then pcall(images.destroy, MELV.bg_fill) end
        MELV.bg_fill = nil
    end
    -- ── Border frame ──
    local want_border = MEL.border_size and MEL.border_size > 0
                        and MEL.border_color ~= nil
    if want_border then
        if not images then
            if MELV.border_warned ~= 'no-images-lib' then
                chat(207, 'border frame needs the Windower images library,'
                    .. ' which is missing — the panel has no border')
                MELV.border_warned = 'no-images-lib'
            end
        elseif not MELV.border then
            local white = windower.addon_path .. 'skins/backgrounds/white1x1.png'
            local rounded = MEL.corner_radius > 0
            local ok_all = mel_file_exists(white)
            local edges, corners = {}, nil
            if ok_all then
                for _, side in ipairs({'top', 'bottom', 'left', 'right'}) do
                    local e = mel_make_image(white, MEL.border_color, 255)
                    if e then edges[side] = e else ok_all = false end
                end
            end
            if ok_all and rounded then
                corners = {}
                for _, c in ipairs({'tl', 'tr', 'bl', 'br'}) do
                    local arc = windower.addon_path
                                .. string.format('skins/backgrounds/corner_%s.png', c)
                    if mel_file_exists(arc) then
                        local a = mel_make_image(arc, MEL.border_color, 255)
                        if a then corners[c] = a else ok_all = false end
                    else
                        ok_all = false
                    end
                end
                if not ok_all then corners = nil end
            end
            if ok_all then
                MELV.border = { edges = edges, corners = corners }
            else
                for _, e in pairs(edges) do pcall(images.destroy, e) end
                if corners then
                    for _, a in pairs(corners) do
                        pcall(images.destroy, a)
                    end
                end
                MELV.border = nil
            end
            if not MELV.border then MELV.border_warned = white end  -- silent (v1.8.5)
        end
        if MELV.border then
            local function tint(img)
                pcall(function()
                    img:color(MEL.border_color[1], MEL.border_color[2],
                              MEL.border_color[3])
                end)
                pcall(function() img:alpha(255) end)
            end
            for _, e in pairs(MELV.border.edges) do tint(e) end
            if MELV.border.corners then
                for _, a in pairs(MELV.border.corners) do tint(a) end
            end
        end
    else
        if MELV.border then
            for _, e in pairs(MELV.border.edges) do
                pcall(images.destroy, e)
            end
            if MELV.border.corners then
                for _, a in pairs(MELV.border.corners) do
                    pcall(images.destroy, a)
                end
            end
            MELV.border = nil
        end
    end
    -- When a picture or a rounded fill is shown, the solid bg goes
    -- transparent (the picture/fill IS the background); otherwise the
    -- solid bg is the panel.
    if ui.panel then
        pcall(function()
            ui.panel:bg_alpha((MELV.bg_image or MELV.bg_fill) and 0
                              or MEL.bg_alpha)
        end)
    end
end

-- Position + size the picture and the frame from the panel's top-left
-- corner (bx, by) and its pixel size (ui.panel_w_px / ui.panel_h_px).
-- Called from ui_render (after the text is set) and from the prerender
-- tick (on drag). vis overrides the panel visibility. No-ops when the
-- panel has not moved and the visibility is unchanged.
mel_sync_visuals_to_panel = function(bx, by, vis)
    if not ui.panel then return end
    if bx == nil or by == nil then
        local ok, x, y = pcall(function() return ui.panel:pos() end)
        if not ok or not x or not y then return end
        bx, by = x, y
    end
    if vis == nil then vis = ui.open end
    local w, h = ui.panel_w_px or 0, ui.panel_h_px or 0
    if bx == MELV.last_x and by == MELV.last_y
       and vis == MELV.last_vis
       and w == MELV.last_w and h == MELV.last_h then
        return
    end
    MELV.last_vis = vis
    MELV.last_w, MELV.last_h = w, h
    if w <= 0 or h <= 0 then return end
    if MELV.bg_image then
        pcall(function() MELV.bg_image:pos(bx, by) end)
        pcall(function() MELV.bg_image:size(w, h) end)
        pcall(function() MELV.bg_image:visible(vis) end)
    end
    if MELV.bg_fill then
        pcall(function() MELV.bg_fill:pos(bx, by) end)
        pcall(function() MELV.bg_fill:size(w, h) end)
        pcall(function() MELV.bg_fill:visible(vis) end)
    end
    if MELV.border then
        local bs = MEL.border_size
        local e = MELV.border.edges
        if MELV.border.corners then
            local r = 10
            local c = MELV.border.corners
            pcall(function() e.top:pos(bx - bs + r, by - bs) end)
            pcall(function() e.top:size(w + 2 * bs - 2 * r, bs) end)
            pcall(function() e.bottom:pos(bx - bs + r, by + h) end)
            pcall(function() e.bottom:size(w + 2 * bs - 2 * r, bs) end)
            pcall(function() e.left:pos(bx - bs, by - bs + r) end)
            pcall(function() e.left:size(bs, h + 2 * bs - 2 * r) end)
            pcall(function() e.right:pos(bx + w, by - bs + r) end)
            pcall(function() e.right:size(bs, h + 2 * bs - 2 * r) end)
            pcall(function() c.tl:pos(bx - bs, by - bs) end)
            pcall(function() c.tl:size(r, r) end)
            pcall(function() c.tr:pos(bx + w + bs - r, by - bs) end)
            pcall(function() c.tr:size(r, r) end)
            pcall(function() c.bl:pos(bx - bs, by + h + bs - r) end)
            pcall(function() c.bl:size(r, r) end)
            pcall(function() c.br:pos(bx + w + bs - r, by + h + bs - r) end)
            pcall(function() c.br:size(r, r) end)
        else
            pcall(function() e.top:pos(bx - bs, by - bs) end)
            pcall(function() e.top:size(w + 2 * bs, bs) end)
            pcall(function() e.bottom:pos(bx - bs, by + h) end)
            pcall(function() e.bottom:size(w + 2 * bs, bs) end)
            pcall(function() e.left:pos(bx - bs, by) end)
            pcall(function() e.left:size(bs, h) end)
            pcall(function() e.right:pos(bx + w, by) end)
            pcall(function() e.right:size(bs, h) end)
        end
        for _, img in pairs(e) do
            pcall(function() img:visible(vis) end)
        end
        if MELV.border.corners then
            for _, img in pairs(MELV.border.corners) do
                pcall(function() img:visible(vis) end)
            end
        end
    end
    MELV.last_x, MELV.last_y = bx, by
end

mel_destroy_visuals = function()
    if MELV.bg_image then pcall(images.destroy, MELV.bg_image) end
    MELV.bg_image, MELV.bg_image_path = nil, nil
    if MELV.bg_fill then pcall(images.destroy, MELV.bg_fill) end
    MELV.bg_fill = nil
    if MELV.border then
        for _, e in pairs(MELV.border.edges) do
            pcall(images.destroy, e)
        end
        if MELV.border.corners then
            for _, a in pairs(MELV.border.corners) do
                pcall(images.destroy, a)
            end
        end
        MELV.border = nil
    end
end

-- Re-measure the character width / line height for the active skin's
-- font + size (called at load and on every skin switch). The mouse
-- hit-testing and the panel pixel size are computed from these.
local function mel_measure_font()
    local h, w = MEL.font_size + 4, MEL.font_size * 0.6
    pcall(function()
        local tmp = 'mel_measure_tmp'
        windower.text.create(tmp)
        windower.text.set_font(tmp, MEL.font)
        windower.text.set_text(tmp, 'X')
        windower.text.set_visibility(tmp, false)
        windower.text.set_font_size(tmp, MEL.font_size)
        local _, hh = windower.text.get_extents(tmp)
        windower.text.set_text(tmp, 'XXXXXXXXXX')
        local w10 = windower.text.get_extents(tmp)
        windower.text.delete(tmp)
        if hh and hh > 0 then h = hh end
        if w10 and w10 > 0 then w = w10 / 10 end
    end)
    ui.line_h = h
    ui.char_w = w
end

-- Strip Windower color codes for visible-length measurement.
local function mel_visible_len(s)
    local t = tostring(s or '')
    t = t:gsub('\\cs%(%d+,%d+,%d+%)', '')
    t = t:gsub('\\cr', '')
    return #t
end

-- Left-pad a line needs for the skin's text_align ('left' = no pad).
-- Used for the title line and by the end-of-render pass (which aligns
-- every line and offsets the tab hit ranges by the tab row's pad).
local function mel_align_pad(s)
    if MEL.text_align == 'left' or not s or s == '' then return 0 end
    local vis = mel_visible_len(s)
    if vis >= UI_WIDTH then return 0 end
    if MEL.text_align == 'center' then
        return math.floor((UI_WIDTH - vis) / 2)
    end
    return UI_WIDTH - vis -- 'right'
end

local function mel_align_line(s)
    local pad = mel_align_pad(s)
    if pad <= 0 then return s end
    return string.rep(' ', pad) .. s
end

-- Apply a skin immediately: display constants + palette, font metrics,
-- the background object, then re-render. The choice persists via
-- settings (saved at once, not just on unload).
local function mel_apply_skin(name, quiet)
    local key = name and tostring(name):lower() or 'default'
    local s = mel_skins[key]
    if not s then
        if not quiet then
            chat(207, 'unknown skin "' .. tostring(name) .. '" — available: '
                .. table.concat(mel_skin_names, ', '))
        end
        return false
    end
    mel_skin = s
    MEL.font = s.font
    MEL.font_size = s.val_size
    MEL.pad = s.pad
    MEL.bg = { r = s.bg.r, g = s.bg.g, b = s.bg.b }
    MEL.bg_alpha = s.bg.alpha
    MEL.border_size = s.border_size or 0
    MEL.border_color = s.border_color
    MEL.bg_image = s.background_image
    MEL.image_alpha = s.image_alpha or s.bg.alpha
    MEL.corner_radius = s.corner_radius or 0
    MEL.text_align = s.text_align or 'left'
    MEL.show_title = s.show_title ~= false
    local pal = s.palette
    local function cs(c)
        return string.format('\\cs(%d,%d,%d)', c[1], c[2], c[3])
    end
    local title_c = s.title_color or pal.header
    MEL.c_title = cs(title_c)
    MEL.c_sel = cs(pal.green)
    MEL.c_cur = cs(pal.cyan)
    MEL.c_mut = cs(pal.dim)
    mel_measure_font()
    -- Update the background object (pcall: older texts builds may lack
    -- a setter — the re-render below still picks up the new metrics).
    if ui.panel then
        pcall(function() ui.panel:bg_color(s.bg.r, s.bg.g, s.bg.b) end)
        pcall(function() ui.panel:bg_alpha(s.bg.alpha) end)
        pcall(function() ui.panel:padding(s.pad) end)
        pcall(function() ui.panel:font(s.font) end)
        pcall(function() ui.panel:size(s.val_size) end)
    end
    -- Background picture + border frame for this skin (overrides the
    -- bg alpha above when a picture/fill is shown — see
    -- mel_sync_skin_visuals).
    mel_sync_skin_visuals()
    settings.skin = key
    save_settings()
    if ui.open then ui_render() end
    if not quiet then chat(207, 'skin: ' .. (s.name or key)) end
    return true
end

-- ============================ browser UI (Phase 3) ==========================
-- In-game browser in Windower text primitives. Windower 4 has no ImGui,
-- so this is a draggable panel driven by //mel ui commands (chat-driven
-- navigation, like the rest of the addon). Tabs: Now / Zones / Tracks /
-- Bosses / Settings. Preview plays the selected track on the zone alias;
-- normal track selection is suspended while a preview plays (see the
-- prerender guard) and resumes when the preview stops.

-- Color codes are built per skin by mel_apply_skin() from the active
-- palette (MEL.c_title / MEL.c_sel / MEL.c_cur / MEL.c_mut); C_RST is
-- the plain reset. The v1.6.0 defaults are yellow title, green
-- selection, cyan current-zone, gray hints.
local C_RST   = '\\cr'

local function ui_basename(path)
    if not path then return '-' end
    return path:match('([^\\]+)$') or path
end

-- Display name for a track file: its titles.txt title if set, else the
-- bare filename (or '-' when there is no file).
local function ui_display_name(path)
    if not path then return '-' end
    return title_for_file(path) or ui_basename(path)
end

local function ui_trunc(s, n)
    s = tostring(s or '')
    if #s > n then
        return s:sub(1, n - 2) .. '..'
    end
    return s
end

local function ui_zone_name(zid)
    local ok, z = pcall(function() return res.zones and res.zones[zid] end)
    if ok and type(z) == 'table' and z.en then
        return z.en
    end
    return 'Zone ' .. zid
end

-- Coverage letters for a zone: D day, N night, B battle.
local function ui_zone_cover(zid)
    local c = ''
    if catalog.day[zid] then c = c .. 'D'
    elseif settings.use_default_zone and catalog.day_default then c = c .. 'd' end
    if catalog.night[zid] then c = c .. 'N'
    elseif settings.use_default_zone and catalog.night_default then c = c .. 'n' end
    if catalog.battle_solo[zid] or catalog.battle_party[zid] then c = c .. 'B'
    elseif catalog.battle_default_solo or catalog.battle_default_party then c = c .. 'b' end
    return c
end

local function ui_loop_text(path)
    if not path then return 'none' end
    local loop = loop_for_file(path)
    if not loop then return 'none' end
    local s = string.format('%.1f', loop.start)
    if loop['end'] then
        s = s .. '-' .. string.format('%.1f', loop['end'])
    else
        s = s .. '-end'
    end
    return s .. 's'
end

-- Zone entries for the Zones tab. No search: zones with any track, plus
-- the current zone (even if uncovered). With a search: every zone whose
-- name or id matches, so a specific zone's coverage can be checked.
local function ui_zone_entries()
    local list = {}
    local seen = {}
    local cur = nil
    local info = windower.ffxi.get_info()
    if info and info.zone then
        cur = get_canonical_zone(info.zone)
    end
    local function add(zid)
        if zid and not seen[zid] then
            seen[zid] = true
            table.insert(list, zid)
        end
    end
    if ui.search ~= '' then
        local needle = ui.search:lower()
        local ok, zones = pcall(function() return res.zones end)
        if ok and type(zones) == 'table' then
            for zid, z in pairs(zones) do
                if type(zid) == 'number' then
                    local name = (type(z) == 'table' and z.en or ''):lower()
                    if name:find(needle, 1, true) or tostring(zid) == needle then
                        add(zid)
                    end
                end
            end
        end
    else
        for zid in pairs(catalog.day) do add(zid) end
        for zid in pairs(catalog.night) do add(zid) end
        for zid in pairs(catalog.battle_solo) do add(zid) end
        for zid in pairs(catalog.battle_party) do add(zid) end
        if cur then add(cur) end
    end
    table.sort(list)
    return list, cur
end

-- Track entries for the Tracks tab, sorted by kind then label. When
-- ui.zone_filter is set (clicking a zone row), only that zone's tracks
-- are listed; the boss entries (zone = nil) are excluded.
local function ui_track_entries()
    local list = {}
    local function push(kind, label, path, zone)
        if ui.zone_filter and zone ~= ui.zone_filter then return end
        table.insert(list, { kind = kind, label = label, file = ui_basename(path), path = path, zone = zone })
    end
    for zid, path in pairs(catalog.day) do push('day', 'day_' .. zid, path, zid) end
    for zid, path in pairs(catalog.night) do push('night', 'night_' .. zid, path, zid) end
    for zid, path in pairs(catalog.battle_solo) do push('battle', 'battle_' .. zid .. '_solo', path, zid) end
    for zid, path in pairs(catalog.battle_party) do push('battle', 'battle_' .. zid .. '_party', path, zid) end
    if catalog.day_default then push('day', 'day_default', catalog.day_default, nil) end
    if catalog.night_default then push('night', 'night_default', catalog.night_default, nil) end
    if catalog.battle_default_solo then push('battle', 'battle_default_solo', catalog.battle_default_solo, nil) end
    if catalog.battle_default_party then push('battle', 'battle_default_party', catalog.battle_default_party, nil) end
    for base_name, path in pairs(catalog.bosses) do push('boss', base_name, path, nil) end
    table.sort(list, function(a, b)
        if a.kind ~= b.kind then return a.kind < b.kind end
        return a.label < b.label
    end)
    return list
end

local function ui_boss_entries()
    local list = {}
    for base_name, path in pairs(catalog.bosses) do
        table.insert(list, { name = base_name, file = ui_basename(path), path = path })
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

-- The entry list for the current tab (for navigation and preview).
local function ui_current_list()
    if ui.tab == 'zones' then
        return ui_zone_entries()
    elseif ui.tab == 'tracks' then
        return ui_track_entries()
    elseif ui.tab == 'bosses' then
        return ui_boss_entries()
    end
    return {}
end

local function ui_clamp_sel()
    local list = ui_current_list()
    local n = #list
    if n == 0 then
        ui.sel = 1
    else
        ui.sel = clamp(ui.sel, 1, n)
    end
end

local function ui_ensure_panel()
    if ui.panel then return end
    if type(settings.ui_pos) ~= 'table' then
        settings.ui_pos = { x = 100, y = 100 }
    end
    -- Measure the real character width / line height for the active
    -- skin's font + size (fallbacks set on the ui table), so mouse
    -- hit-testing lands on the right tab.
    mel_measure_font()
    ui.panel = texts.new('', {
        pos = settings.ui_pos,
        text = { font = MEL.font, size = MEL.font_size, alpha = 255, red = 255, green = 255, blue = 255 },
        bg = { alpha = MEL.bg_alpha, red = MEL.bg.r, green = MEL.bg.g, blue = MEL.bg.b, visible = true },
        flags = { draggable = true, bold = false },
        padding = MEL.pad,
    })
    -- A background picture / rounded fill hides the solid bg (the
    -- picture IS the background); mel_sync_skin_visuals applies that
    -- rule now that the panel exists.
    mel_sync_skin_visuals()
end

-- Panel sizing + click calibration from the panel's OWN rendered
-- extents (v1.7.1).
--
-- v1.7.0 sized the panel and placed every click target from
-- ui.char_w / ui.line_h, measured once on a hidden temp primitive
-- ('X' x10 via windower.text.get_extents). In game those temp numbers
-- come back ~15-20% SMALLER than the same font/size renders on the
-- panel itself (John's screenshots: text runs ~105px / ~23% past the
-- panel's right edge, and the last help lines fall below the bottom
-- border), so the panel came out too narrow AND every hit row sat
-- above its rendered line — clicks never landed on anything. The
-- temp measurement is kept only as the fallback / sanity guard.
-- The fix measures the panel itself after its text is set
-- (ui.panel:extents() — texts.extents, i.e. windower.text.get_extents
-- on the panel's own primitive: same font, size, text and color codes
-- as the render, so no font/size mismatch is possible), takes the
-- larger of measured / analytic so the frame always fits the text,
-- and calibrates char_w / line_h to the true rendered metrics.
-- Column (x) hit ranges are then converted from character offsets to
-- pixel offsets: each hit's visible prefix is measured on a temp
-- primitive at the panel's font/size and scaled by
-- content_w / temp_longest_line_w (clamped 0.5-2.0) to correct any
-- uniform temp bias. Rows are full-width, so only their y matters.
-- If any measurement fails, the px fields stay nil and the click code
-- falls back to the (now calibrated) char_w / line_h math.
local mel_cal_tmp_created = false
local function mel_size_and_calibrate(lines)
    -- Analytic estimates from the temp-measured metrics.
    local max_plain, max_raw = 0, 0
    for _, l in ipairs(lines) do
        local vis = mel_visible_len(l)
        if vis > max_plain then max_plain = vis end
        if #l > max_raw then max_raw = #l end
    end
    local est_w = max_plain * ui.char_w
    local est_h = #lines * ui.line_h
    -- The panel's own rendered extents (ground truth).
    local meas_w, meas_h = 0, 0
    pcall(function()
        if ui.panel and ui.panel.extents then
            local w, h = ui.panel:extents()
            if w and w > 0 then meas_w = w end
            if h and h > 0 then meas_h = h end
        end
    end)
    -- Temp-measure the longest visible line (no color codes) at the
    -- panel's font/size: the calibration reference for the x scale,
    -- and the guard against the \cs() counting quirk (some builds
    -- count the color codes as characters, inflating the panel's
    -- measured width far past any real line).
    local temp_long_w = 0
    local longest_plain = ''
    for _, l in ipairs(lines) do
        local plain = tostring(l):gsub('\\cs%(%d+,%d+,%d+%)', '')
            :gsub('\\cr', '')
        if #plain > #longest_plain then longest_plain = plain end
    end
    pcall(function()
        local tmp = 'mel_cal_tmp'
        if not mel_cal_tmp_created then
            windower.text.create(tmp)
            mel_cal_tmp_created = true
        end
        windower.text.set_font(tmp, MEL.font)
        windower.text.set_font_size(tmp, MEL.font_size)
        windower.text.set_visibility(tmp, false)
        windower.text.set_text(tmp, longest_plain)
        local w = windower.text.get_extents(tmp)
        if w and w > 0 then temp_long_w = w end
    end)
    -- Content width: the measured width when it is sane, else the
    -- analytic estimate. "Sane" means within 1.4x of the temp-measured
    -- longest line: the true render runs ~1.2x the temp number, while
    -- a \cs()-inflated measurement runs ~1.5x or more. Never narrower
    -- than the analytic estimate, so the frame always fits the text.
    local content_w = est_w
    if meas_w > 0 then
        local cap_w = temp_long_w > 0 and (temp_long_w * 1.4 + 4)
                      or (max_raw * ui.char_w * 1.3 + 4)
        content_w = math.max(est_w, math.min(meas_w, cap_w))
    elseif temp_long_w > 0 then
        content_w = math.max(est_w, temp_long_w)
    end
    -- Content height: same idea, but color codes cannot inflate a
    -- height, so the cap is against the analytic estimate.
    local content_h = est_h
    if meas_h > 0 then
        content_h = math.max(est_h, math.min(meas_h, est_h * 1.3 + 4))
    end
    -- Calibrate the metrics the hit code (and ui_inside_panel) use.
    if max_plain > 0 then ui.char_w = content_w / max_plain end
    if #lines > 0 then ui.line_h = content_h / #lines end
    ui.panel_w_px = math.ceil(content_w + 2 * MEL.pad)
    ui.panel_h_px = math.ceil(content_h + 2 * MEL.pad)
    -- Pixel hit ranges: measure each hit's visible prefix on the temp
    -- primitive and scale it to the panel's true width.
    local scale = 1
    if temp_long_w > 0 and content_w > 0 then
        scale = content_w / temp_long_w
        if scale < 0.5 then scale = 0.5 end
        if scale > 2.0 then scale = 2.0 end
    end
    local function prefix_px(line_text, nchars)
        if not line_text or nchars <= 0 then return 0 end
        local plain = tostring(line_text)
            :gsub('\\cs%(%d+,%d+,%d+%)', ''):gsub('\\cr', '')
        local w = nil
        pcall(function()
            local tmp = 'mel_cal_tmp'
            windower.text.set_text(tmp, plain:sub(1, nchars))
            w = windower.text.get_extents(tmp)
        end)
        if w and w > 0 then return w * scale end
        return nchars * ui.char_w
    end
    local function convert_hits(hits, line_idx)
        if not hits then return end
        for _, hit in ipairs(hits) do
            local lt = line_idx and lines[line_idx] or nil
            if hit.line then lt = lines[hit.line] end
            if lt then
                if hit.x0 ~= nil then
                    hit.px0 = prefix_px(lt, hit.x0)
                end
                if hit.x1 ~= nil then
                    -- x1 == UI_WIDTH is the "to the panel edge" sentinel
                    -- on the two-setting lines: keep it at the edge.
                    if hit.x1 == UI_WIDTH then
                        hit.px1 = content_w
                    else
                        hit.px1 = prefix_px(lt, hit.x1)
                    end
                end
            end
        end
    end
    convert_hits(ui.tab_hits, (ui.tab_line or 0) + 1)
    convert_hits(ui.row_hits, nil)
    convert_hits(ui.help_hits, ui.help_line)
    return content_w, content_h
end

ui_render = function()
    if not ui.open or not ui.panel then return end
    ui.last_render = os.clock()
    ui_clamp_sel()
    local lines = {}
    local info = windower.ffxi.get_info()
    local zone = info and info.zone or nil
    local canon = zone and get_canonical_zone(zone) or nil
    local zname = zone and ui_zone_name(zone) or 'Not logged in'
    local tod = is_night() and 'night' or 'day'

    if MEL.show_title then
        table.insert(lines, MEL.c_title .. 'Melodiel ' .. _addon.version .. C_RST .. ' — ' .. ui_trunc(zname, 30) .. (zone and (' (' .. zone .. ') · ' .. tod) or ''))
    end
    local now_file = playing.battle.file or playing.zone.file
    local now_kind = playing.battle.file and 'battle' or (playing.zone.file and 'zone' or '')
    table.insert(lines, 'Now: ' .. ui_trunc(ui_display_name(now_file), 40) .. (now_kind ~= '' and (' (' .. now_kind .. ')') or '') .. (ui.previewing and '  [PREVIEW]' or ''))
    table.insert(lines, 'Vol ' .. settings.volume .. ' · delay ' .. settings.battle_delay .. 's · helper ' .. (helper_ok and 'OK' or 'DOWN') .. ' · MelodielHelper ' .. (melodiel_helper_loaded and (engine_signal.present and 'active' or 'loaded') or 'off'))
    table.insert(lines, string.rep('-', UI_WIDTH))
    -- Tab row. Record each tab's character range for mouse hit-testing.
    -- ui.tab_line is the tab row's 0-based panel line (the mouse handler
    -- uses it; it shifts by one when the title line is hidden).
    ui.tab_hits = {}
    ui.row_hits = {}
    local tabline = ''
    local cx = 0
    for _, t in ipairs({ 'now', 'zones', 'tracks', 'bosses', 'settings' }) do
        local label = t:gsub('^%l', string.upper)
        local seg
        if t == ui.tab then
            seg = '[' .. label .. '] '
        else
            seg = label .. ' '
        end
        table.insert(ui.tab_hits, { tab = t, x0 = cx, x1 = cx + #seg })
        tabline = tabline .. seg
        cx = cx + #seg
    end
    ui.tab_line = #lines  -- 0-based: the tab row is the next line added
    table.insert(lines, tabline)
    table.insert(lines, string.rep('-', UI_WIDTH))

    if ui.tab == 'now' then
        table.insert(lines, 'Zone: ' .. zname .. (zone and (' (' .. zone .. ', canonical ' .. canon .. ')') or '') .. (canon and settings.disabled_zones[tostring(canon)] and ' — disabled' or ''))
        table.insert(lines, 'Time: ' .. tod .. ' (Vana hour ' .. get_vana_hour() .. ')')
        table.insert(lines, 'Zone track: ' .. ui_display_name(playing.zone.file))
        table.insert(lines, 'Battle track: ' .. ui_display_name(playing.battle.file))
        local st = (settings.enabled and 'on' or 'OFF')
        if is_engaged() then st = st .. ' · engaged' else st = st .. ' · idle' end
        if claim_boss_playing then st = st .. ' · party claim' end
        if in_cutscene then st = st .. ' · cutscene' end
        if engine_handoff then st = st .. ' · handoff' end
        if focus_paused then st = st .. ' · unfocused' end
        table.insert(lines, 'Status: ' .. st)
        table.insert(lines, 'Volume: ' .. settings.volume .. ' · Battle delay: ' .. settings.battle_delay .. 's · Fade: ' .. (settings.enable_fade and (settings.fade_duration .. 's') or 'off'))
        table.insert(lines, 'Loop (current): ' .. ui_loop_text(now_file))
        table.insert(lines, '')
        table.insert(lines, MEL.c_mut .. 'Open a tab to browse zones, tracks, bosses or settings.' .. C_RST)
    elseif ui.tab == 'zones' then
        local list, cur = ui_zone_entries()
        local n = #list
        local page = math.floor((ui.sel - 1) / UI_PAGE_ROWS) + 1
        local pages = math.max(1, math.ceil(n / UI_PAGE_ROWS))
        table.insert(lines, n .. ' zone' .. (n == 1 and '' or 's') .. (ui.search ~= '' and (' matching "' .. ui.search .. '"') or ' with tracks') .. ' · page ' .. page .. '/' .. pages)
        local start_i = (page - 1) * UI_PAGE_ROWS + 1
        for i = start_i, math.min(n, start_i + UI_PAGE_ROWS - 1) do
            local zid = list[i]
            local cover = ui_zone_cover(zid)
            local mark = (i == ui.sel) and '> ' or '  '
            local curmark = (zid == cur) and ' *' or ''
            local line = mark .. zid .. ' ' .. ui_trunc(ui_zone_name(zid), 32) .. ' — ' .. (cover ~= '' and cover or 'no tracks') .. curmark
            if i == ui.sel then line = MEL.c_sel .. line .. C_RST end
            table.insert(lines, line)
            table.insert(ui.row_hits, { index = i, line = #lines, kind = 'zones', zid = zid })
        end
        if n == 0 then
            table.insert(lines, MEL.c_mut .. 'No zones match. Try //mel ui search <text> or clear it.' .. C_RST)
        end
        table.insert(lines, MEL.c_mut .. '* = current zone · D/N/B specific, d/n/b generic default' .. C_RST)
    elseif ui.tab == 'tracks' then
        local list = ui_track_entries()
        local n = #list
        local page = math.floor((ui.sel - 1) / UI_PAGE_ROWS) + 1
        local pages = math.max(1, math.ceil(n / UI_PAGE_ROWS))
        table.insert(lines, n .. ' track' .. (n == 1 and '' or 's') .. (ui.zone_filter and (' · zone ' .. ui_zone_name(ui.zone_filter)) or '') .. ' · page ' .. page .. '/' .. pages)
        local start_i = (page - 1) * UI_PAGE_ROWS + 1
        for i = start_i, math.min(n, start_i + UI_PAGE_ROWS - 1) do
            local e = list[i]
            local mark = (i == ui.sel) and '> ' or '  '
            local line = mark .. ui_trunc(ui_display_name(e.path), 34) .. ' · ' .. e.kind .. (e.zone and (' · ' .. ui_trunc(ui_zone_name(e.zone), 18)) or '') .. ' · loop ' .. ui_loop_text(e.path)
            if i == ui.sel then line = MEL.c_sel .. line .. C_RST end
            table.insert(lines, line)
            table.insert(ui.row_hits, { index = i, line = #lines, kind = 'tracks' })
        end
        if n == 0 then
            table.insert(lines, MEL.c_mut .. 'No tracks in sounds/. Drop .mp3/.wav files in, then //mel reload.' .. C_RST)
        end
    elseif ui.tab == 'bosses' then
        local list = ui_boss_entries()
        local n = #list
        local page = math.floor((ui.sel - 1) / UI_PAGE_ROWS) + 1
        local pages = math.max(1, math.ceil(n / UI_PAGE_ROWS))
        table.insert(lines, n .. ' boss track' .. (n == 1 and '' or 's') .. ' · page ' .. page .. '/' .. pages)
        local start_i = (page - 1) * UI_PAGE_ROWS + 1
        for i = start_i, math.min(n, start_i + UI_PAGE_ROWS - 1) do
            local e = list[i]
            local mark = (i == ui.sel) and '> ' or '  '
            local line = mark .. ui_trunc(ui_display_name(e.path), 34) .. ' · ' .. ui_trunc(e.name, 20)
            if i == ui.sel then line = MEL.c_sel .. line .. C_RST end
            table.insert(lines, line)
            table.insert(ui.row_hits, { index = i, line = #lines, kind = 'bosses' })
        end
        if n == 0 then
            table.insert(lines, MEL.c_mut .. 'No boss tracks. Name a file <boss>_battle.mp3 to add one.' .. C_RST)
        end
    elseif ui.tab == 'settings' then
        table.insert(lines, 'Volume: ' .. settings.volume .. '  (//mel volume <0-1000>)')
        table.insert(lines, 'Battle delay: ' .. settings.battle_delay .. 's  (//mel delay <s>)')
        table.insert(lines, 'Fade: ' .. (settings.enable_fade and ('on, ' .. settings.fade_duration .. 's') or 'off'))
        table.insert(ui.row_hits, { index = 1, line = #lines, kind = 'settings', setting = 'fade' })
        -- Zone music and Battle music share one line: the hit is split
        -- at the start of the second label so each half toggles its own
        -- setting. Same for Idle replay / Pause on event below.
        local zm = 'Zone music: ' .. (settings.enable_zone and 'on' or 'off')
        local bm = 'Battle music: ' .. (settings.enable_battle and 'on' or 'off')
        table.insert(lines, zm .. '  ·  ' .. bm)
        local zm_split = #zm + 5
        table.insert(ui.row_hits, { index = 2, line = #lines, kind = 'settings', setting = 'zone', x0 = 0, x1 = zm_split })
        table.insert(ui.row_hits, { index = 3, line = #lines, kind = 'settings', setting = 'battle', x0 = zm_split, x1 = UI_WIDTH })
        table.insert(lines, 'Boss on party claim: ' .. (settings.boss_on_party_claim and 'on' or 'off') .. '  (boss theme when the party claims the boss, even unengaged)')
        table.insert(ui.row_hits, { index = 4, line = #lines, kind = 'settings', setting = 'claim' })
        local ir = 'Idle replay: ' .. (settings.enable_idle_replay and 'on' or 'off')
        local pe = 'Pause on event: ' .. (settings.pause_on_event and 'on' or 'off')
        table.insert(lines, ir .. '  ·  ' .. pe)
        local ir_split = #ir + 5
        table.insert(ui.row_hits, { index = 5, line = #lines, kind = 'settings', setting = 'replay', x0 = 0, x1 = ir_split })
        table.insert(ui.row_hits, { index = 6, line = #lines, kind = 'settings', setting = 'event', x0 = ir_split, x1 = UI_WIDTH })
        table.insert(lines, 'Pause on unfocus: ' .. (settings.pause_on_unfocus and 'on' or 'off'))
        table.insert(ui.row_hits, { index = 7, line = #lines, kind = 'settings', setting = 'unfocus' })
        table.insert(lines, 'Generic day/night default: ' .. (settings.use_default_zone and 'on' or 'off') .. '  (day_default/night_default)')
        table.insert(ui.row_hits, { index = 8, line = #lines, kind = 'settings', setting = 'defaultzone' })
        table.insert(lines, 'Lock music to this client: ' .. (settings.lock_owner and 'on' or 'off')
            .. (mb.pin_name and ('  (locked to ' .. mb.pin_name .. ')') or ''))
        table.insert(ui.row_hits, { index = 9, line = #lines, kind = 'settings', setting = 'lock' })
        local ndis = 0
        for _ in pairs(settings.disabled_zones) do ndis = ndis + 1 end
        table.insert(lines, 'Disabled zones: ' .. (ndis == 0 and 'none' or ndis))
        table.insert(lines, '')
        table.insert(lines, MEL.c_mut .. '//mel ui toggle <zone|battle|replay|fade|event|unfocus|claim|defaultzone|lock>' .. C_RST)
    end

    table.insert(lines, string.rep('-', UI_WIDTH))
    -- The words 'play' and 'stop' in the help line are clickable
    -- (preview / stop the preview). Their character ranges are recorded
    -- here and shifted by the alignment pad below, like the tab hits.
    local help_text = '//mel ui <tab> · next/prev · play/stop · search <text>'
    table.insert(lines, MEL.c_mut .. help_text .. C_RST)
    ui.help_line = #lines
    ui.help_hits = {}
    local p0 = help_text:find('play', 1, true)
    if p0 then
        table.insert(ui.help_hits, { action = 'play', line = #lines, x0 = p0 - 1, x1 = p0 + 3 })
    end
    local s0 = help_text:find('stop', 1, true)
    if s0 then
        table.insert(ui.help_hits, { action = 'stop', line = #lines, x0 = s0 - 1, x1 = s0 + 3 })
    end
    table.insert(lines, MEL.c_mut .. 'Click tabs/rows to select, tracks to play' .. C_RST)
    -- Text alignment (skin): center/right-align every line to the panel
    -- width. The tab row's hit ranges shift by its leading pad, so the
    -- mouse handler keeps landing on the right tab. Divider lines are
    -- already full-width and blank lines stay blank.
    if MEL.text_align ~= 'left' then
        local tab_pad = mel_align_pad(lines[ui.tab_line + 1])
        if tab_pad > 0 then
            for _, hit in ipairs(ui.tab_hits) do
                hit.x0 = hit.x0 + tab_pad
                hit.x1 = hit.x1 + tab_pad
            end
        end
        -- Same shift for the help line's play/stop ranges (the help
        -- line is full-width so its pad is 0 in practice, but a shorter
        -- help line would shift under center/right alignment).
        if ui.help_line then
            local help_pad = mel_align_pad(lines[ui.help_line])
            if help_pad > 0 then
                for _, hit in ipairs(ui.help_hits) do
                    hit.x0 = hit.x0 + help_pad
                    hit.x1 = hit.x1 + help_pad
                end
            end
        end
        for i, l in ipairs(lines) do
            lines[i] = mel_align_line(l)
        end
    end
    -- Panel pixel size (the picture + border frame are sized from
    -- this). The text is set FIRST so the panel's own rendered
    -- extents can be measured (v1.7.1: the temp-measured char_w /
    -- line_h underestimate the real render by ~20%, which made the
    -- panel too narrow and every click target miss).
    -- mel_size_and_calibrate sets ui.panel_w_px / ui.panel_h_px,
    -- calibrates ui.char_w / ui.line_h, and converts the char hit
    -- ranges to pixel ranges.
    ui.line_count = #lines
    ui.panel:text(table.concat(lines, '\n'))
    mel_size_and_calibrate(lines)
    local ok, bx, by = pcall(function() return ui.panel:pos() end)
    if ok and bx and by then
        mel_sync_visuals_to_panel(bx, by, true)
    end
end

local function ui_stop_preview()
    if not ui.previewing then return end
    ui.previewing = false
    if playing.zone.file then
        stop_alias('zone', true)
    end
    last_selection = 0
    ui_render()
end

local function ui_show()
    ui_ensure_panel()
    ui.open = true
    ui.panel:show()
    ui_render()
end

local function ui_hide()
    ui.open = false
    ui_stop_preview()
    if ui.panel then
        ui.panel:hide()
    end
    mel_sync_visuals_to_panel(nil, nil, false)
end

-- Open a zone's tracks: switch to the Tracks tab showing only that
-- zone's tracks (ui.zone_filter). Clicking the Tracks tab, or
-- //mel ui tracks, clears the filter and shows all tracks again.
local function ui_open_zone(zid)
    if not zid then return end
    ui.tab = 'tracks'
    ui.sel = 1
    ui.search = ''
    ui.zone_filter = zid
    ui_stop_preview()
    ui_render()
end

local function ui_set_tab(tab)
    tab = (tab or ''):lower()
    if tab == 'now' or tab == 'zones' or tab == 'tracks' or tab == 'bosses' or tab == 'settings' then
        if tab == ui.tab then
            -- Re-selecting the current tab clears a zone filter (from
            -- a zone-row click) so the Tracks tab shows all tracks
            -- again.
            if ui.zone_filter then
                ui.zone_filter = nil
                ui.sel = 1
                ui_render()
            end
            return
        end
        ui.tab = tab
        ui.sel = 1
        ui.search = ''
        ui.zone_filter = nil
        ui_stop_preview()
        ui_render()
    else
        chat(167, 'Unknown tab "' .. tab .. '". Tabs: now, zones, tracks, bosses, settings.')
    end
end

local function ui_move(d)
    local list = ui_current_list()
    local n = #list
    if n == 0 then return end
    ui.sel = ui.sel + d
    if ui.sel < 1 then ui.sel = n end
    if ui.sel > n then ui.sel = 1 end
    ui_render()
end

local function ui_search(text)
    ui.search = (text or ''):lower()
    ui.sel = 1
    ui_render()
    if ui.search == '' then
        chat(207, 'Search cleared.')
    else
        chat(207, 'Searching for "' .. ui.search .. '".')
    end
end

local function ui_preview_file()
    if ui.tab == 'zones' then
        local list = ui_zone_entries()
        local zid = list[ui.sel]
        if not zid then return nil end
        return catalog.day[zid] or catalog.night[zid] or catalog.battle_solo[zid] or catalog.battle_party[zid]
    elseif ui.tab == 'tracks' then
        local list = ui_track_entries()
        local e = list[ui.sel]
        return e and e.path or nil
    elseif ui.tab == 'bosses' then
        local list = ui_boss_entries()
        local e = list[ui.sel]
        return e and e.path or nil
    elseif ui.tab == 'now' then
        return playing.zone.file or playing.battle.file
    end
    return nil
end

local function ui_preview()
    if not mb.is_owner then
        chat(167, 'Preview needs the client that owns Melodiel music (multibox) - focus this window first.')
        return
    end
    local file = ui_preview_file()
    if not file then
        chat(167, 'Nothing to preview here.')
        return
    end
    if playing.battle.file then
        stop_alias('battle', true)
    end
    play_alias('zone', file, settings.volume, true)
    ui.previewing = true
    ui_render()
end

local function ui_toggle_setting(name)
    name = (name or ''):lower()
    local key = nil
    if name == 'zone' then key = 'enable_zone'
    elseif name == 'battle' then key = 'enable_battle'
    elseif name == 'replay' then key = 'enable_idle_replay'
    elseif name == 'fade' then key = 'enable_fade'
    elseif name == 'event' then key = 'pause_on_event'
    elseif name == 'unfocus' then key = 'pause_on_unfocus'
    elseif name == 'claim' then key = 'boss_on_party_claim'
    elseif name == 'defaultzone' then key = 'use_default_zone'
    elseif name == 'lock' then key = 'lock_owner'
    end
    if not key then
        chat(167, 'Unknown setting "' .. name .. '". Try: zone, battle, replay, fade, event, unfocus, claim, defaultzone, lock.')
        return
    end
    if key == 'lock_owner' then
        mb.set_lock(not settings.lock_owner)
    else
        settings[key] = not settings[key]
        save_settings()
    end
    last_selection = 0
    chat(207, key .. ' is now ' .. (settings[key] and 'on' or 'off') .. '.')
    ui_render()
end

local function ui_print_help()
    chat(207, 'Melodiel browser (//mel ui):')
    chat(207, '  //mel ui - toggle the browser panel')
    chat(207, '  //mel ui <tab> - now | zones | tracks | bosses | settings')
    chat(207, '  //mel ui next | prev - move the selection')
    chat(207, '  //mel ui <n> - jump to item n')
    chat(207, '  //mel ui search <text> - filter zones by name or id (empty clears)')
    chat(207, '  //mel ui play - preview the selected track')
    chat(207, '  //mel ui stop - stop the preview, resume normal music')
    chat(207, '  //mel ui toggle <zone|battle|replay|fade|event|unfocus|claim|defaultzone|lock>')
    chat(207, '  Click: a tab to switch · a row to select it · a track/boss row to preview it')
    chat(207, '  Click: a zone row to open that zone\'s tracks · a setting row to toggle it')
    chat(207, '  Click: play/stop in the help line to preview/stop · drag the panel to move it')
end

-- Clickable UI: left-click a tab to switch, a list row to select it
-- (a track/boss row also previews its track, a zone row opens that
-- zone's tracks, a setting row toggles that setting), or the words
-- 'play'/'stop' in the help line to preview/stop.
--
-- Windower mouse events (Windower Lua wiki, Events): 'mouse' fires
-- with (type, x, y, delta, blocked); type 1 = left down, 2 = left up,
-- 3 = left double-click, 10 = wheel. Returning true blocks the event
-- from the game. The texts library (required first, so its handler runs
-- first) claims every down inside the panel for dragging and blocks it
-- from the game, and blocks the up too when it was dragging — so a
-- click inside the panel never reaches the game. That also means this
-- handler must NOT bail out on `blocked`: it has to record the down
-- even when texts already blocked it. (Verified against the real
-- texts.lua: its handler's first line is `if blocked then return end`,
-- which only makes sense if Windower dispatches the event to later
-- handlers with blocked set — the up IS delivered, with blocked=true,
-- so a swallowed up was NOT the v1.7.0 click failure. The failure was
-- geometry: the temp-measured char_w / line_h underestimated the real
-- render by ~20%, so ui_inside_panel's rectangle was too small and
-- every hit row sat above its rendered line; v1.7.1 sizes the panel
-- and calibrates the hits from the panel's own rendered extents.)
-- A click is therefore decided on the UP: the down and up must be near
-- each other and close in time, otherwise the user was dragging the
-- panel and no click fires.
-- A double-click (type 3) is ignored — the down/up pair already fired
-- the single-click action — and a same-element re-click within 0.4s is
-- ignored, so double-clicking a setting row does not toggle it twice.
local UI_CLICK_MAX_DIST = 5    -- px: the up must land within 5px of the down
local UI_CLICK_MAX_TIME = 0.5  -- s: the up must come within 0.5s of the down
local UI_CLICK_DEBOUNCE = 0.4  -- s: ignore a re-click on the same element

-- Is (x, y) inside the panel's current rectangle? Computed from the
-- panel's live position and pixel size, so it follows drags and skins.
local function ui_inside_panel(x, y)
    if not ui.panel then return false end
    local ok, px, py = pcall(function() return ui.panel:pos() end)
    if not ok or px == nil then
        px, py = settings.ui_pos.x, settings.ui_pos.y
    end
    local w = ui.panel_w_px or 0
    local h = ui.panel_h_px or 0
    return x >= px and x < px + w and y >= py and y < py + h
end

-- Hit-test (x, y) against the current render's tab/row/help hits and
-- return the action to run plus a debounce key, or nil. All hit ranges
-- come from the render (ui.tab_hits / ui.row_hits / ui.help_hits), so
-- they move with the panel and respect the skin's font size, padding
-- and alignment.
local function ui_click_action(x, y)
    if not ui.panel or not ui.tab_hits then return nil end
    local ok, px, py = pcall(function() return ui.panel:pos() end)
    if not ok or px == nil then
        px, py = settings.ui_pos.x, settings.ui_pos.y
    end
    local pad = MEL.pad
    local function in_row(line_1based)
        local y0 = py + pad + (line_1based - 1) * ui.line_h
        return y >= y0 and y < y0 + ui.line_h
    end
    -- Hit x range in pixels: the render stores px0/px1 (measured
    -- prefixes, calibrated to the panel's true width); fall back to
    -- char offsets x the (calibrated) char width when they are nil.
    local function in_chars(hit)
        if hit.x0 == nil then return true end
        local cx0, cx1
        if hit.px0 ~= nil and hit.px1 ~= nil then
            cx0 = px + pad + hit.px0
            cx1 = px + pad + hit.px1
        else
            cx0 = px + pad + hit.x0 * ui.char_w
            cx1 = px + pad + hit.x1 * ui.char_w
        end
        return x >= cx0 and x < cx1
    end
    -- Tabs (line ui.tab_line, 0-based; shifts when the title is hidden).
    local row_top = py + pad + (ui.tab_line or UI_TAB_LINE) * ui.line_h
    if y >= row_top and y < row_top + ui.line_h then
        for _, hit in ipairs(ui.tab_hits) do
            if in_chars(hit) then
                local tab = hit.tab
                return function() ui_set_tab(tab) end, 'tab:' .. tab
            end
        end
        return nil
    end
    -- List rows (recorded 1-based panel lines).
    if ui.row_hits then
        for _, hit in ipairs(ui.row_hits) do
            if in_row(hit.line) and in_chars(hit) then
                if hit.kind == 'zones' then
                    local zid = hit.zid
                    return function() ui_open_zone(zid) end, 'zone:' .. tostring(zid)
                elseif hit.kind == 'tracks' or hit.kind == 'bosses' then
                    local idx = hit.index
                    return function()
                        ui.sel = idx
                        ui_preview()
                    end, hit.kind .. ':' .. tostring(idx)
                elseif hit.kind == 'settings' and hit.setting then
                    local name = hit.setting
                    return function() ui_toggle_setting(name) end, 'setting:' .. name
                end
            end
        end
    end
    -- Help line: the words 'play' / 'stop'.
    if ui.help_hits then
        for _, hit in ipairs(ui.help_hits) do
            if in_row(hit.line) and in_chars(hit) then
                if hit.action == 'play' then
                    return function() ui_preview() end, 'help:play'
                elseif hit.action == 'stop' then
                    return function()
                        ui_stop_preview()
                        chat(207, 'Preview stopped - normal music resumes.')
                    end, 'help:stop'
                end
            end
        end
    end
    return nil
end

windower.register_event('mouse', function(mtype, x, y, delta, blocked)
    if not ui.open or not ui.panel then return false end
    if mtype == 1 then
        -- Left down: record it for click-vs-drag. The texts library
        -- already claimed this down for dragging (and blocked it from
        -- the game), so we only record — we never act on a down, and we
        -- never block it ourselves. (Do NOT bail on `blocked` here:
        -- texts blocks every down inside the panel, so bailing would
        -- make every click invisible.)
        if ui_inside_panel(x, y) then
            ui.mouse_down = { x = x, y = y, t = os.clock() }
        else
            ui.mouse_down = nil
        end
        return false
    end
    if mtype ~= 2 then return false end  -- only a left up completes a click
    local down = ui.mouse_down
    ui.mouse_down = nil
    if not down then return false end  -- the down was outside the panel
    -- Click vs drag: the up must land near the down, and quickly.
    if math.abs(x - down.x) > UI_CLICK_MAX_DIST
       or math.abs(y - down.y) > UI_CLICK_MAX_DIST then
        return false  -- the panel was dragged; do not fire a click
    end
    if os.clock() - down.t > UI_CLICK_MAX_TIME then
        return false  -- a long hold, not a click
    end
    -- It was a click: run the hit action, if any.
    local action, key = ui_click_action(x, y)
    if action then
        -- Same-element debounce: a double-click fires two down/up
        -- pairs, so the second one is ignored.
        local now = os.clock()
        if ui.last_click and ui.last_click.key == key
           and now - ui.last_click.t < UI_CLICK_DEBOUNCE then
            return true
        end
        ui.last_click = { key = key, t = now }
        action()
        return true  -- consume: the game must not also see this click
    end
    -- A click inside the panel but on no element (title, divider, blank
    -- line): swallow it so it doesn't reach the game, but do nothing.
    if ui_inside_panel(x, y) then return true end
    return false
end)

-- =============================== commands =================================

-- //mel lock on|off (v1.9.3). On: pin ownership to this character
-- (force-writes the pin, reclaiming from whoever owns music now).
-- Off: release our pin so focus-following ownership resumes.
function mb.set_lock(on)
    settings.lock_owner = on and true or false
    save_settings()
    mb.pin_conflict_warned = false
    mb.announced = false
    if on then
        local mine = mb.my_name()
        if mine then
            mb.write_pin(mine)
            mb.pin_name = mine
        end
        mb.last_tick = 0  -- reclaim on the next ownership tick
        chat(207, 'Melodiel music locked to this client'
            .. (mine and (' (' .. mine .. ')') or '')
            .. ' - other clients will not take over on focus. //mel lock off to release.')
    else
        local pin = mb.read_pin()
        local mine = mb.my_name()
        if pin and mine and pin:lower() == mine:lower() then
            os.remove(mb.pin_path)
            mb.pin_name = nil
        end
        mb.last_tick = 0
        chat(207, 'Melodiel client lock off - music follows the focused client again.')
    end
end

local function print_status()
    local info = windower.ffxi.get_info()
    local zone = info and info.zone or nil
    local canon = zone and get_canonical_zone(zone) or nil
    chat(207, 'Melodiel ' .. _addon.version .. ' - ' .. (settings.enabled and 'on' or 'OFF')
        .. ', helper: ' .. (helper_ok and ('connected' .. (mb.helper_version and (' v' .. mb.helper_version) or '')) or 'NOT RUNNING')
        .. ' (auto-start ' .. (settings.autostart_helper and 'on' or 'off') .. ')'
        .. ', MelodielHelper: ' .. (melodiel_helper_loaded and (engine_signal.present and 'active' or 'loaded') or 'not loaded')
        .. ', music owner: ' .. (mb.is_owner and 'this client'
            or ('another client' .. (mb.owner_name and (' (' .. mb.owner_name .. ')') or '')))
        .. ', client lock: ' .. (mb.pin_name and ('locked to ' .. mb.pin_name) or 'off')
        .. (settings.lock_owner and ' (this client)' or ''))
    if zone then
        chat(207, 'Zone ' .. zone .. ' (canonical ' .. canon .. '), '
            .. (is_night() and 'night' or 'day')
            .. (settings.disabled_zones[tostring(canon)] and ' — zone disabled' or ''))
    else
        chat(207, 'Not logged in.')
    end
    chat(207, 'Generic fallback: battle_default ' .. ((catalog.battle_default_solo or catalog.battle_default_party) and 'present' or 'none')
        .. ', day/night default ' .. ((catalog.day_default or catalog.night_default) and 'present' or 'none')
        .. ' (' .. (settings.use_default_zone and 'on' or 'off - //mel defaultzone on') .. ')')
    chat(207, 'Discord presence: ' .. (settings.discord and 'on' or 'off')
        .. ', app id: ' .. (discord_override_id and 'custom' or 'public (built in)'))
    chat(207, 'Zone track: ' .. ui_display_name(playing.zone.file))
    chat(207, 'Battle track: ' .. ui_display_name(playing.battle.file))
    chat(207, 'Engine BGM (saved at zone-in): day ' .. tostring(saved_bgm.day)
        .. ', night ' .. tostring(saved_bgm.night)
        .. ', solo ' .. tostring(saved_bgm.solo)
        .. ', party ' .. tostring(saved_bgm.party)
        .. (engine_silenced and ' — engine silenced' or ''))
    chat(207, 'Volume ' .. settings.volume
        .. ', battle delay ' .. settings.battle_delay .. 's'
        .. ', fade ' .. (settings.enable_fade and (settings.fade_duration .. 's') or 'off')
        .. ', boss on party claim ' .. (settings.boss_on_party_claim and 'on' or 'off'))
end

local function print_help()
    chat(207, 'Melodiel commands (//mel or //melodiel):')
    chat(207, '  on | off | toggle - enable/disable the addon')
    chat(207, '  volume <0-1000> - set volume (current ' .. settings.volume .. ')')
    chat(207, '  delay <seconds> - battle start delay (current ' .. settings.battle_delay .. 's)')
    chat(207, '  zone [on|off|toggle] - toggle music for the current zone')
    chat(207, '  defaultzone [on|off|toggle] - day_default/night_default cover every zone (current ' .. (settings.use_default_zone and 'on' or 'off') .. ')')
    chat(207, '  lock [on|off|toggle|status] - pin music ownership to this client; other clients never take over on focus (current ' .. (settings.lock_owner and 'on' or 'off') .. ')')
    chat(207, '  status - show zone, tracks, helper state')
    chat(207, '  announce [on|off|toggle] - print song name to chat on track start (current ' .. (settings.announce_track ~= false and 'on' or 'off') .. ')')
    chat(207, '  discord [on|off|toggle|status|id <application_id>] - Discord Rich Presence now-playing (current ' .. (settings.discord and 'on' or 'off') .. ')')
    chat(207, '  ui - toggle the in-game browser (//mel ui help for browser keys)')
    chat(207, '  skin [name] - switch the browser skin (current: ' .. (mel_skin and mel_skin.name or 'default') .. ')')
    chat(207, '  skins - list available browser skins')
    chat(207, '  reload - rescan sounds/ and rebuild the catalog')
    chat(207, '  helper [start|autostart on|off] - helper status / start it / auto-start toggle')
    chat(207, '  update [auto on|off] - check GitHub for a newer version now / daily auto-check toggle')
    chat(207, '  help - this list')
end

local function set_enabled(on)
    settings.enabled = on
    save_settings()
    if on then
        chat(207, 'Melodiel on.')
        last_selection = 0
    else
        ui.previewing = false
        udp_send('DISCORD_CLEAR')
        mb.discord_last = nil
        if playing.zone.file then
            stop_alias('zone', true)
        end
        if playing.battle.file then
            stop_alias('battle', true)
        end
        restore_engine_music()
        chat(207, 'Melodiel off - engine music restored.')
    end
end

local function set_zone_enabled(on)
    local info = windower.ffxi.get_info()
    local zone = info and info.zone or nil
    if not zone then
        chat(167, 'Not logged in - no zone to toggle.')
        return
    end
    local canon = get_canonical_zone(zone)
    if on then
        settings.disabled_zones[tostring(canon)] = nil
        save_settings()
        chat(207, 'Melodiel on for zone ' .. canon .. '.')
        last_selection = 0
    else
        settings.disabled_zones[tostring(canon)] = true
        save_settings()
        if playing.zone.file then
            stop_alias('zone', true)
        end
        if playing.battle.file then
            stop_alias('battle', true)
        end
        restore_engine_music()
        chat(207, 'Melodiel off for zone ' .. canon .. ' - engine music restored.')
    end
end

windower.register_event('addon command', function(cmd, ...)
    cmd = cmd and cmd:lower() or ''
    local args = {...}

    if cmd == '' or cmd == 'help' then
        print_help()
    elseif cmd == 'on' then
        set_enabled(true)
    elseif cmd == 'off' then
        set_enabled(false)
    elseif cmd == 'toggle' then
        set_enabled(not settings.enabled)
    elseif cmd == 'volume' then
        local v = tonumber(args[1])
        if v == nil then
            chat(207, 'Volume is ' .. settings.volume .. ' (0-1000). Usage: //mel volume <0-1000>')
        else
            v = clamp(math.floor(v + 0.5), 0, 1000)
            settings.volume = v
            save_settings()
            if playing.zone.file then
                send_volume('zone', v)
            end
            if playing.battle.file then
                send_volume('battle', v)
            end
            chat(207, 'Volume set to ' .. v .. '.')
        end
    elseif cmd == 'delay' then
        local d = tonumber(args[1])
        if d == nil then
            chat(207, 'Battle delay is ' .. settings.battle_delay .. 's. Usage: //mel delay <seconds>')
        else
            d = math.max(0, d)
            settings.battle_delay = d
            save_settings()
            chat(207, 'Battle delay set to ' .. d .. 's.')
        end
    elseif cmd == 'zone' then
        local sub = args[1] and args[1]:lower() or 'toggle'
        if sub == 'on' then
            set_zone_enabled(true)
        elseif sub == 'off' then
            set_zone_enabled(false)
        elseif sub == 'toggle' then
            local info = windower.ffxi.get_info()
            local zone = info and info.zone or nil
            if zone then
                local canon = get_canonical_zone(zone)
                set_zone_enabled(settings.disabled_zones[tostring(canon)] ~= nil)
            else
                chat(167, 'Not logged in - no zone to toggle.')
            end
        else
            chat(167, 'Usage: //mel zone [on|off|toggle]')
        end
    elseif cmd == 'defaultzone' then
        local sub = args[1] and args[1]:lower() or 'toggle'
        if sub == 'on' or sub == 'off' or sub == 'toggle' then
            settings.use_default_zone = sub == 'on'
                or (sub == 'toggle' and not settings.use_default_zone)
            save_settings()
            last_selection = 0
            chat(207, 'Generic day/night default ' .. (settings.use_default_zone and 'on - day_default/night_default cover zones with no specific track.' or 'off - uncovered zones keep engine music.'))
        else
            chat(167, 'Usage: //mel defaultzone [on|off|toggle]')
        end
    elseif cmd == 'lock' then
        local sub = args[1] and args[1]:lower() or 'toggle'
        if sub == 'on' or sub == 'off' or sub == 'toggle' then
            mb.set_lock(sub == 'on'
                or (sub == 'toggle' and not settings.lock_owner))
        elseif sub == 'status' then
            local pin = mb.read_pin()
            chat(207, 'Melodiel client lock: '
                .. (pin and ('locked to ' .. pin) or 'off')
                .. (settings.lock_owner and ' (this client)' or '')
                .. '. //mel lock on pins music to this client, //mel lock off releases it.')
        else
            chat(167, 'Usage: //mel lock [on|off|toggle|status]')
        end
    elseif cmd == 'status' then
        print_status()
    elseif cmd == 'announce' then
        local sub = args[1] and args[1]:lower() or 'toggle'
        if sub == 'on' or sub == 'off' or sub == 'toggle' then
            settings.announce_track = sub == 'on'
                or (sub == 'toggle' and not settings.announce_track)
            save_settings()
            chat(207, 'Song name announcements ' .. (settings.announce_track and 'on' or 'off') .. '.')
        else
            chat(167, 'Usage: //mel announce [on|off|toggle]')
        end
    elseif cmd == 'discord' then
        local sub = args[1] and args[1]:lower() or 'status'
        if sub == 'id' then
            local id = tostring(args[2] or '')
            if id:lower() == 'public' or id:lower() == 'default' or id:lower() == 'reset' then
                set_discord_override(nil)
                mb.discord_last = nil
                mb.discord_update(true)
                chat(207, 'Discord application id reset to the built-in public Melodiel id.')
            elseif id:match('^%d+$') and #id >= 17 then
                local saved = set_discord_override(id ~= DISCORD_PUBLIC_APP_ID and id or nil)
                -- v1.8.5: saving an id no longer silently turns presence on
                save_settings()
                mb.discord_last = nil
                mb.discord_update(true)
                chat(207, 'Discord application id saved (Rich Presence is ' .. (settings.discord and 'on' or 'off - //mel discord on to enable') .. '). Needs helper 1.3+ and Discord running on this PC.'
                    .. (saved and '' or ' (Warning: could not write data/discord_app_id.txt, so this override lasts for this session only.)'))
            else
                chat(167, 'Usage: //mel discord id <application_id> - optional override with your own Discord application id (the public Melodiel id is built in; //mel discord on is enough). //mel discord id public clears an override. Your own app: discord.com/developers (New Application "Melodiel" -> Application ID).')
            end
        elseif sub == 'on' or sub == 'off' or sub == 'toggle' then
            local on = sub == 'on' or (sub == 'toggle' and not settings.discord)
            settings.discord = on
            save_settings()
            mb.discord_update(true)
            chat(207, 'Discord Rich Presence ' .. (on and 'on.' or 'off.'))
        elseif sub == 'status' then
            chat(207, 'Discord Rich Presence ' .. (settings.discord and 'on' or 'off')
                .. ', app id ' .. (discord_override_id and 'custom' or 'public (built in)')
                .. '. //mel discord on|off to toggle, //mel discord id <application_id> to override with your own app, //mel discord id public to clear it.')
        else
            chat(167, 'Usage: //mel discord [on|off|toggle|status|id <application_id>]')
        end
    elseif cmd == 'ui' then
        local sub = args[1] and args[1]:lower() or ''
        if sub == '' then
            if ui.open then ui_hide() else ui_show() end
        elseif sub == 'help' then
            ui_print_help()
        elseif sub == 'next' then
            ui_move(1)
        elseif sub == 'prev' then
            ui_move(-1)
        elseif sub == 'play' then
            ui_preview()
        elseif sub == 'stop' then
            ui_stop_preview()
            chat(207, 'Preview stopped - normal music resumes.')
        elseif sub == 'search' then
            local text = ''
            for i = 2, #args do
                text = text .. (i > 2 and ' ' or '') .. tostring(args[i])
            end
            ui_search(text)
        elseif sub == 'toggle' then
            ui_toggle_setting(args[2])
        elseif tonumber(sub) then
            ui.sel = math.floor(tonumber(sub))
            ui_render()
        else
            ui_set_tab(sub)
        end
    elseif cmd == 'skin' then
        local name = args[1]
        if not name or name == '' then
            chat(207, 'current skin: ' .. (mel_skin.name or 'default')
                .. ' — available: ' .. table.concat(mel_skin_names, ', '))
        else
            -- Hot reload: re-read the file from disk so an edit takes
            -- effect immediately, without //lua reload melodiel.
            local key = tostring(name):lower()
            local ok, err = mel_reload_skin_file(name)
            if ok then
                mel_apply_skin(name, false)
            elseif mel_skins[key] then
                chat(207, 'skin file "' .. key .. '" failed to load ('
                    .. tostring(err)
                    .. ') — keeping the previous version')
                mel_apply_skin(name, false)
            else
                chat(207, 'unknown skin "' .. tostring(name)
                    .. '" — available: '
                    .. table.concat(mel_skin_names, ', '))
            end
        end
    elseif cmd == 'skins' then
        -- Re-scan the folder so a brand-new skin file shows up
        -- without a reload.
        mel_load_skins()
        chat(207, 'skins: ' .. table.concat(mel_skin_names, ', ')
            .. '  (current: ' .. (mel_skin.name or 'default')
            .. ') — switch with //mel skin <name>')
    elseif cmd == 'reload' then
        local counts = scan_sounds()
        local nloops = load_loops()
        local ntitles = load_titles()
        last_selection = 0
        chat(207, 'Catalog rescanned: ' .. counts.day .. ' day, ' .. counts.night
            .. ' night, ' .. counts.battle .. ' battle, ' .. counts.boss
            .. ' boss, ' .. counts.moghouse .. ' moghouse, ' .. counts.generic .. ' generic, ' .. counts.scene .. ' scene tracks'
            .. (counts.ignored > 0 and (' (' .. counts.ignored .. ' ignored)') or '')
            .. ', ' .. nloops .. ' loop' .. (nloops == 1 and '' or 's') .. ' in loops.txt'
            .. ', ' .. ntitles .. ' title' .. (ntitles == 1 and '' or 's') .. ' in titles.txt.')
    elseif cmd == 'helper' then
        local sub = args[1] and args[1]:lower() or ''
        if sub == '' then
            local path = find_helper()
            chat(207, 'Helper: ' .. (helper_ok and ('connected' .. (mb.helper_version and (' v' .. mb.helper_version) or '')) or 'NOT RUNNING')
                .. ', auto-start: ' .. (settings.autostart_helper and 'on' or 'off')
                .. ', exe: ' .. (path or 'not found - put melodiel_helper.exe in addons/melodiel/ or addons/melodiel/helper/'))
        elseif sub == 'start' then
            if helper_ok and (os.clock() - mb.last_reply) <= 12 then
                chat(207, 'Helper is already running.')
            else
                last_launch_attempt = 0
                try_start_helper(os.clock(), false)
            end
        elseif sub == 'autostart' then
            local v = args[2] and args[2]:lower() or ''
            if v == 'on' then
                settings.autostart_helper = true
                save_settings()
                chat(207, 'Helper auto-start on - the addon will start melodiel_helper.exe when it is not running.')
            elseif v == 'off' then
                settings.autostart_helper = false
                save_settings()
                chat(207, 'Helper auto-start off - start melodiel_helper.exe by hand.')
            else
                chat(207, 'Helper auto-start is ' .. (settings.autostart_helper and 'on' or 'off') .. '. Usage: //mel helper autostart on|off')
            end
        else
            chat(167, 'Usage: //mel helper [start|autostart on|off]')
        end
    elseif cmd == 'update' then
        mb.updater.command(args)
    else
        chat(167, 'Unknown command "' .. cmd .. '". Try //mel help.')
    end
end)

-- ================================ init ====================================

do
    -- Make sure sounds/ exists so the user has somewhere to drop files.
    pcall(function()
        if not windower.dir_exists(sounds_path) then
            windower.create_dir(sounds_path)
        end
    end)

    local counts = scan_sounds()
    local nloops = load_loops()
    local ntitles = load_titles()

    -- MelodielHelper (libs/_MelodielHelper.dll): in-process .bgw hook that reports
    -- client-side cutscene scores via engine_music.signal. Optional — if
    -- the DLL fails to load the addon still works, packet-only.
    -- Windower's require does not search the addon's libs/ folder for
    -- DLLs, so add it to the C module search path first.
    pcall(function()
        package.cpath = package.cpath .. ';' .. windower.addon_path .. 'libs\\?.dll'
    end)
    local mel_ok, mel_err = pcall(require, '_MelodielHelper')
    melodiel_helper_loaded = mel_ok == true
    if not melodiel_helper_loaded then
        chat(167, 'MelodielHelper failed to load: ' .. tostring(mel_err)
            .. ' (check that libs/_MelodielHelper.dll is in addons/melodiel/libs/)')
    end

    udp_init()
    udp_ping(os.clock())

    chat(207, 'Melodiel ' .. _addon.version .. ' loaded - ' .. counts.day .. ' day, '
        .. counts.night .. ' night, ' .. counts.battle .. ' battle, ' .. counts.boss
        .. ' boss, ' .. counts.moghouse .. ' moghouse, ' .. counts.generic .. ' generic tracks in sounds/, ' .. nloops .. ' loop' .. (nloops == 1 and '' or 's')
        .. ', ' .. ntitles .. ' title' .. (ntitles == 1 and '' or 's') .. '.'
        .. ' Helper auto-start ' .. (settings.autostart_helper and 'on' or 'off') .. ' - //mel helper for helper commands.'
        .. (melodiel_helper_loaded and ' MelodielHelper loaded.' or ' (MelodielHelper not loaded: cutscene-score detection off.)'))
    if counts.day + counts.night + counts.battle + counts.boss + counts.moghouse + counts.generic == 0 then
        chat(167, 'sounds/ is empty. Add .mp3/.wav files named day_<zone>, night_<zone>, '
            .. 'battle_<zone>_solo, battle_<zone>_party, battle_default_solo/party, day_default/night_default, <boss>_battle, or moghouse_day/moghouse_night, then //mel reload.')
    end

    -- Browser skins: load skins/ and apply the saved one (default if
    -- none saved). The panel itself is created on first //mel ui, so
    -- this only sets the skin values + picture/border objects here.
    mel_load_skins()
    mel_apply_skin(settings.skin or 'default', true)
    chat(207, 'Browser skin: ' .. (mel_skin.name or 'default')
        .. '. //mel skin <name> to switch, //mel skins to list.')

    -- GitHub auto-update: daily check ~15s after load (see updater.lua).
    mb.updater.init{repo = 'melodiel', version = _addon.version,
        reload_name = 'melodiel', prefix = 'Melodiel'}
end
