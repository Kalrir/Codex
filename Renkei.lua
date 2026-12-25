--[[
* Renkei - Skillchain planner with per-player weapon selection + autochains
* Module loaded by Codex. Window-level state lives under cfg.renkei_*
* on the host (font_scale, lock, hide_on_menu, bg_color, open).
* Filter state lives under cfg.renkei_chain_filters.
--]]

local imgui = require('imgui')

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { 0.6, 0.6, 0.6, 1.0 },  -- 1
    { 1.0, 0.84, 0.0, 1.0 },  -- 2
    { 0.40, 0.70, 1.0, 1.0 },  -- 3
    { 0.70, 0.70, 0.70, 1.0 },  -- 4
    { 1.0, 0.5, 0.2, 1.0 },  -- 5
    { 1, 0.3, 0.3, 1 },  -- 6
    { 1.0, 1.0, 1.0, 1.0 },  -- 7
    { 0.18, 0.16, 0.24, 1.00 },  -- 8
    { 0.28, 0.26, 0.38, 0.90 },  -- 9
    { 0.14, 0.15, 0.20, 1.00 },  -- 10
    { 0.18, 0.20, 0.28, 1.00 },  -- 11
    { 0.14, 0.13, 0.20, 1.00 },  -- 12
    { 0.20, 0.18, 0.30, 1.00 },  -- 13
    { 0.16, 0.18, 0.26, 1.00 },  -- 14
    { 0.24, 0.28, 0.42, 1.00 },  -- 15
    { 0.32, 0.38, 0.58, 1.00 },  -- 16
    { 0.40, 0.50, 0.80, 1.00 },  -- 17
    { 0.55, 0.65, 1.00, 1.00 },  -- 18
    { 0.20, 0.20, 0.28, 1.00 },  -- 19
    { 0.85, 0.88, 0.95, 1.00 },  -- 20
}
local ws_db = require('data/weaponskills')
-- Blue magic closers (optional: a missing file just turns the feature off)
local blu_ok, blu_list = pcall(require, 'data/blue_magic')
if not blu_ok or type(blu_list) ~= 'table' then blu_list = {} end

local M = {}

-- =========================
-- Module-level defaults exported for Codex to merge into its
-- default_config. Window-level fields live as flat host fields.
-- =========================
M.default_window = {
    renkei_open         = false,
    renkei_win_x        = 400,
    renkei_win_y        = 300,
    renkei_font_scale   = 1.0,
    renkei_lock_ui      = false,
    renkei_hide_on_menu = false,
    renkei_bg_color_r   = 0.08,
    renkei_bg_color_g   = 0.09,
    renkei_bg_color_b   = 0.12,
    renkei_bg_color_a   = 0.96,
    renkei_preview      = false,
    renkei_detect_by_ws = true,
    renkei_detect_by_model = true,  -- weapon type from the weapon model a member is holding
}

M.default_chain_filters = T{
    hide_mages          = true,
    show_lv1            = true,
    show_lv2            = true,
    show_lv3            = true,
    hide_unavailable_ws = true,
    allow_self_sc       = false,
    blu_closers         = true,   -- offer blue magic as closers for BLU (read as ~= false)
    party_filter        = "All",
    excluded_members    = {},
    target              = "Any",
}

-- =========================
-- Bound on init():
-- =========================
local cfg_host      = nil  -- bound to host.cfg (the global)
local vt            = nil  -- bound to host.vt
local settings      = nil  -- bound to host.settings
local helpers       = nil  -- bound to host.helpers

-- Deferred save (host writes it from the frame loop, at most once a
-- second). Use this anywhere a chat/packet handler or a per-keystroke text
-- box would otherwise call settings.save() directly.
local function save_soon()
    if helpers and helpers.request_save then helpers.request_save()
    elseif settings then settings.save() end
end
local default_config = nil  -- bound for resets

-- Renkei's local 'cfg' table -- keys: is_open, preview, detect_by_ws, detect_by_model.
-- Backed by host.cfg fields via a metatable so existing code keeps working.
local cfg = setmetatable({}, {
    __index = function(_, k)
        if k == 'is_open'      then return cfg_host and cfg_host.renkei_open end
        if k == 'preview'      then return cfg_host and cfg_host.renkei_preview end
        if k == 'detect_by_ws' then return cfg_host and cfg_host.renkei_detect_by_ws end
        if k == 'detect_by_model' then return cfg_host and cfg_host.renkei_detect_by_model ~= false end
        return nil
    end,
    __newindex = function(_, k, v)
        if not cfg_host then return end
        if k == 'is_open'      then cfg_host.renkei_open         = v
        elseif k == 'preview'      then cfg_host.renkei_preview      = v
        elseif k == 'detect_by_ws' then cfg_host.renkei_detect_by_ws = v
        elseif k == 'detect_by_model' then cfg_host.renkei_detect_by_model = v
        end
    end,
})

local chain_filters = nil  -- bound to host.cfg.renkei_chain_filters in init()

-- Throttled autosave timestamp (used in render)
local _settings_last_save = os.clock()

-- Autosave only when a Renkei setting changed. settings.save() serialises and
-- writes all of Codex's settings synchronously (15-25 ms under Wine), so doing
-- it unconditionally every 3 s dropped a frame every 3 s.
local _settings_sig = nil

local function sig_add(v, out)
    if type(v) ~= 'table' then out[#out + 1] = tostring(v); return end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    out[#out + 1] = '{'
    for _, k in ipairs(keys) do
        out[#out + 1] = tostring(k)
        sig_add(v[k], out)
    end
    out[#out + 1] = '}'
end

local function renkei_signature()
    local mine = {}
    for k, v in pairs(cfg_host) do
        if type(k) == 'string' and k:sub(1, 7) == 'renkei_' then mine[k] = v end
    end
    local out = {}
    sig_add(mine, out)
    return table.concat(out, ';')
end

local function autosave_if_changed()
    if not settings then return end
    local now_t = os.clock()
    if _settings_sig ~= nil and (now_t - _settings_last_save) < 3.0 then return end
    _settings_last_save = now_t
    local s = renkei_signature()
    if _settings_sig ~= nil and s ~= _settings_sig then save_soon() end
    _settings_sig = s
end

-- =========================
-- WS JOB RESTRICTIONS (HorizonXI)
-- Source: the individual weapon skill pages on horizonffxi.wiki (Sep 2026).
-- The weapon-type category tables leave out the ToAU jobs (BLU/COR/PUP),
-- so each rule touching those jobs was checked on its own WS page. Only WS that appear in data/weaponskills.lua are
-- listed; anything not listed is limited by skill level alone.
--   main = main job must be one of these
--   any  = main OR sub job may be one of these ("Main or sub job" on wiki)
-- Quest WS with no job line on the wiki (Ground Strike, Decimation,
-- Steel Cyclone, Retribution) are skill + quest only, so not listed.
-- Relic/equip-only WS are handled separately by relic_ws.
-- =========================
local ws_job_whitelist = {
    -- Hand-to-Hand
    ["One Inch Punch"]  = { any ={"MNK","PUP"} },
    ["Raging Fists"]    = { any ={"MNK","PUP"} },
    ["Howling Fist"]    = { main={"MNK","PUP"} },
    ["Dragon Kick"]     = { main={"MNK","PUP"} },
    ["Asuran Fists"]    = { main={"MNK","PUP"} },

    -- Dagger
    ["Viper Bite"]      = { any ={"THF","RDM","BRD","RNG","NIN"} },
    ["Cyclone"]         = { any ={"THF","RDM","BRD","RNG","NIN"} },
    ["Dancing Edge"]    = { main={"THF"} },
    ["Shark Bite"]      = { main={"THF"} },
    ["Evisceration"]    = { main={"WAR","THF","RDM","BST","BRD","RNG","NIN","COR"} },

    -- Sword
    ["Red Lotus Blade"] = { any ={"WAR","RDM","PLD","DRK"} },
    ["Seraph Blade"]    = { any ={"WAR","RDM","PLD","DRK"} },
    ["Vorpal Blade"]    = { any ={"WAR","RDM","PLD","DRK","BLU"} },
    ["Swift Blade"]     = { main={"PLD"} },
    ["Savage Blade"]    = { main={"WAR","RDM","PLD","DRK","BLU","COR"} },

    -- Great Sword
    ["Sickle Moon"]     = { main={"PLD","DRK"} },
    ["Spinning Slash"]  = { main={"PLD","DRK"} },

    -- Axe
    ["Spinning Axe"]    = { any ={"WAR","DRK","BST"} },
    ["Calamity"]        = { main={"WAR","BST"} },
    ["Mistral Axe"]     = { main={"WAR","BST"} },

    -- Great Axe
    ["Raging Rush"]     = { main={"WAR"} },
    ["Full Break"]      = { main={"WAR"} },

    -- Scythe
    ["Shadow of Death"] = { any ={"WAR","DRK"} },
    ["Guillotine"]      = { main={"DRK"} },
    ["Cross Reaper"]    = { main={"DRK"} },
    ["Spiral Hell"]     = { main={"WAR","DRK","BST"} },

    -- Polearm
    ["Raiden Thrust"]   = { any ={"PLD","DRG"} },
    ["Skewer"]          = { main={"DRG"} },
    ["Wheeling Thrust"] = { main={"DRG"} },
    ["Impulse Drive"]   = { main={"WAR","SAM","DRG"} },

    -- Katana
    ["Blade: Jin"]      = { main={"NIN"} },
    ["Blade: Ten"]      = { main={"NIN"} },
    ["Blade: Ku"]       = { main={"NIN"} },

    -- Great Katana
    ["Tachi: Yukikaze"] = { main={"SAM"} },
    ["Tachi: Gekko"]    = { main={"SAM"} },
    ["Tachi: Kasha"]    = { main={"SAM"} },

    -- Club
    ["Seraph Strike"]   = { any ={"WAR","WHM","PLD","DRK","SAM","BLU"} },
    ["Judgment"]        = { any ={"WAR","WHM","PLD","DRK","SAM","BLU"} },
    ["Hexa Strike"]     = { main={"WHM"} },
    ["Black Halo"]      = { main={"WAR","MNK","WHM","BLM","PLD","SMN","BLU"} },

    -- Staff
    ["Earth Crusher"]   = { any ={"WAR","MNK","WHM","PLD"} },
    ["Sunburst"]        = { any ={"WAR","MNK","WHM","PLD"} },

    -- Archery
    ["Flaming Arrow"]   = { any ={"RNG"} },
    ["Piercing Arrow"]  = { any ={"RNG"} },
    ["Dulling Arrow"]   = { any ={"RNG"} },
    ["Sidewinder"]      = { any ={"RNG"} },
    ["Blast Arrow"]     = { main={"RNG"} },
    ["Arching Arrow"]   = { main={"RNG"} },
    ["Empyreal Arrow"]  = { main={"RNG"} },

    -- Marksmanship
    ["Hot Shot"]        = { any ={"RNG","COR"} },
    ["Split Shot"]      = { any ={"RNG","COR"} },
    ["Sniper Shot"]     = { any ={"RNG","COR"} },
    ["Slug Shot"]       = { any ={"RNG","COR"} },
    ["Blast Shot"]      = { main={"RNG"} },
    ["Heavy Shot"]      = { main={"RNG"} },
    ["Detonator"]       = { main={"RNG","COR"} },
}

local function list_has(list, job)
    if not list or not job then return false end
    for _, j in ipairs(list) do
        if j == job then return true end
    end
    return false
end

-- True if this job combo may use the WS. sub may be nil (unknown).
local function is_job_allowed(ws_name, job, sub)
    local rule = ws_job_whitelist[ws_name]
    if not rule then return true end -- no restriction
    if list_has(rule.main, job) then return true end
    if list_has(rule.any, job) or list_has(rule.any, sub) then return true end
    return false
end

-- =========================
-- WS ID -> WEAPON TYPE
-- Maps action packet WS IDs (from 0x28 type-3 packets) to weapon category
-- strings matching the keys in ws_db. Used by the packet handler to auto-
-- detect and update a party member's selected weapon when they use a WS.
-- ID values match the Chains/Ashita skills[3] numbering.
-- =========================
-- Item ID -> weapon type lookup table (used by packet-based weapon detection)
-- Skill ID -> weapon type string (from FFXI item resource res.Skill field)
-- Model ID (single byte, from 0x051/0x0D packets) -> weapon type string
-- Built at runtime from own equip changes via 0x051 packet.
-- Pre-seeded with values discovered during development on HorizonXI.


-- Get weapon type from an item ID (used by packet handler)
-- Get weapon type from an equipped item via ResourceManager

-- =========================
-- RELIC WS LIST
-- =========================
local relic_ws = {
    ["Knights of Round"] = true,
    ["Scourge"] = true,
    ["Onslaught"] = true,
    ["Metatron Torment"] = true,
    ["Catastrophe"] = true,
    ["Geirskogul"] = true,
    ["Blade: Metsu"] = true,
    ["Tachi: Kaiten"] = true,
    ["Coronach"] = true,
    ["Final Heaven"] = true,
    ["Namas Arrow"] = true,
    ["Randgrith"] = true,
    ["Mercy Stroke"] = true,
    ["Gate of Tartarus"] = true,
}

-- =========================
-- BLUE MAGIC CLOSERS
-- Physical blue magic can CLOSE a skillchain (step 2, or the step-3
-- continuer) but never open one. Openers keep reading ws_db[weapon]
-- directly; every closer list goes through closer_moves(), which adds
-- the spells for a BLU main job. Spell names never collide with WS names,
-- so ws_level_allowed() recognizes a spell by name.
-- Data: data/blue_magic.lua (levels from blutracker, props from Chains).
-- =========================
local CHAIN_AFFINITY_LEVEL = 40   -- blue magic only skillchains under Chain Affinity (BLU 40)
local BLU_SPELL_COLOR = {0.78, 0.62, 1.0, 1.0}  -- lavender: spell entries in the closer lists

local blu_spells = {}   -- [name] = { level, props }
local blu_props  = {}   -- [name] = props (same shape as ws_db[weapon])
local blu_count  = 0
for _, r in ipairs(blu_list) do
    if type(r) == 'table' and type(r[1]) == 'string' and type(r[3]) == 'table' then
        blu_spells[r[1]] = { level = tonumber(r[2]) or 1, props = r[3] }
        blu_props[r[1]]  = r[3]
        blu_count = blu_count + 1
    end
end
blu_list = nil

local function is_blu_spell(name)
    return name ~= nil and blu_spells[name] ~= nil
end

-- Lowest BLU level that can close with this spell: the spell's cast level,
-- but never below Chain Affinity. nil for a weapon skill.
local function blu_min_level(name)
    local sp = name and blu_spells[name]
    if not sp then return nil end
    return math.max(sp.level, CHAIN_AFFINITY_LEVEL)
end

local function blu_closers_on()
    return chain_filters == nil or chain_filters.blu_closers ~= false
end

-- Moves member m may CLOSE with while holding `weapon`: the weapon's WS,
-- plus every blue magic closer for a BLU main job. Returns ws_db[weapon]
-- itself (no allocation) for everyone else. The merged tables are static
-- (ws_db and the spell list never change), so they are built once per
-- weapon and reused. Callers still filter entries through
-- is_relic_allowed / ws_level_allowed as before.
local _closer_merged = {}
local _empty_moves = {}
local function closer_moves(m, weapon)
    local ws = ws_db[weapon] or _empty_moves
    if blu_count == 0 or not m or m.job ~= 'BLU' or not blu_closers_on() then
        return ws
    end
    local key = weapon or ''
    local t = _closer_merged[key]
    if not t then
        t = {}
        for n, p in pairs(ws) do t[n] = p end
        for n, p in pairs(blu_props) do t[n] = p end
        _closer_merged[key] = t
    end
    return t
end

-- Draws a move name in the tier color; blue magic gets a dim "(CA)" tag
-- as a reminder that the BLU must use Chain Affinity first.
local function draw_move_name(name, color)
    imgui.TextColored(color, name or '')
    if is_blu_spell(name) then
        imgui.SameLine(0, 4)
        imgui.TextColored(_K[1], '(CA)')
    end
end

-- =========================
-- AUTO-TRANSLATE WEAPONSKILL IDS
-- Token format (from autotranslate.cpp / doLookup):
--   key = (type << 0) | (lang << 8) | (cat << 16) | (index << 24)
-- On the wire: \xFD type lang cat index \xFD  (6 bytes)
-- All WS entries: type=0x02, lang=0x02, cat=0x21
-- No null-byte problem: cat=0x21 and all indices are non-zero.
-- WS names not present in the (incomplete) AT table fall back to [Name].
-- =========================
local ws_at_ids = {
    ["Aeolian Edge"]      = string.char(0xFD,0x02,0x02,0x21,0xA8,0xFD),
    ["Armor Break"]       = string.char(0xFD,0x02,0x02,0x21,0x20,0xFD),
    ["Ascetic's Fury"]    = string.char(0xFD,0x02,0x02,0x21,0x84,0xFD),
    ["Asuran Fists"]      = string.char(0xFD,0x02,0x02,0x21,0x75,0xFD),
    ["Atonement"]         = string.char(0xFD,0x02,0x02,0x21,0x8A,0xFD),
    ["Avalanche Axe"]     = string.char(0xFD,0x02,0x02,0x21,0x23,0xFD),
    ["Blade: Chi"]        = string.char(0xFD,0x02,0x02,0x21,0x60,0xFD),
    ["Blade: Ei"]         = string.char(0xFD,0x02,0x02,0x21,0x41,0xFD),
    ["Blade: Hi"]         = string.char(0xFD,0x02,0x02,0x21,0xBF,0xFD),
    ["Blade: Jin"]        = string.char(0xFD,0x02,0x02,0x21,0x38,0xFD),
    ["Blade: Kamu"]       = string.char(0xFD,0x02,0x02,0x21,0x90,0xFD),
    ["Blade: Ku"]         = string.char(0xFD,0x02,0x02,0x21,0x80,0xFD),
    ["Blade: Metsu"]      = string.char(0xFD,0x02,0x02,0x21,0xD4,0xFD),
    ["Blade: Retsu"]      = string.char(0xFD,0x02,0x02,0x21,0x5D,0xFD),
    ["Blade: Rin"]        = string.char(0xFD,0x02,0x02,0x21,0x5C,0xFD),
    ["Blade: Shun"]       = string.char(0xFD,0x02,0x02,0x21,0xA1,0xFD),
    ["Blade: Teki"]       = string.char(0xFD,0x02,0x02,0x21,0x5E,0xFD),
    ["Blade: Ten"]        = string.char(0xFD,0x02,0x02,0x21,0x65,0xFD),
    ["Blade: To"]         = string.char(0xFD,0x02,0x02,0x21,0x5F,0xFD),
    ["Blade: Yu"]         = string.char(0xFD,0x02,0x02,0x21,0xB3,0xFD),
    ["Bora Axe"]          = string.char(0xFD,0x02,0x02,0x21,0xAB,0xFD),
    ["Burning Blade"]     = string.char(0xFD,0x02,0x02,0x21,0x0F,0xFD),
    ["Calamity"]          = string.char(0xFD,0x02,0x02,0x21,0x61,0xFD),
    ["Camlann's Torment"] = string.char(0xFD,0x02,0x02,0x21,0xBE,0xFD),
    ["Catastrophe"]       = string.char(0xFD,0x02,0x02,0x21,0xD2,0xFD),
    ["Circle Blade"]      = string.char(0xFD,0x02,0x02,0x21,0x1C,0xFD),
    ["Cloudsplitter"]     = string.char(0xFD,0x02,0x02,0x21,0xBB,0xFD),
    ["Combo"]             = string.char(0xFD,0x02,0x02,0x21,0x25,0xFD),
    ["Crescent Moon"]     = string.char(0xFD,0x02,0x02,0x21,0x50,0xFD),
    ["Cross Reaper"]      = string.char(0xFD,0x02,0x02,0x21,0x64,0xFD),
    ["Cyclone"]           = string.char(0xFD,0x02,0x02,0x21,0x17,0xFD),
    ["Dancing Edge"]      = string.char(0xFD,0x02,0x02,0x21,0x1A,0xFD),
    ["Dark Harvest"]      = string.char(0xFD,0x02,0x02,0x21,0x33,0xFD),
    ["Death Blossom"]     = string.char(0xFD,0x02,0x02,0x21,0x88,0xFD),
    ["Decimation"]        = string.char(0xFD,0x02,0x02,0x21,0x78,0xFD),
    ["Dimidiation"]       = string.char(0xFD,0x02,0x02,0x21,0xC5,0xFD),
    ["Double Thrust"]     = string.char(0xFD,0x02,0x02,0x21,0x34,0xFD),
    ["Dragon Kick"]       = string.char(0xFD,0x02,0x02,0x21,0x68,0xFD),
    ["Drakesbane"]        = string.char(0xFD,0x02,0x02,0x21,0x91,0xFD),
    ["Energy Drain"]      = string.char(0xFD,0x02,0x02,0x21,0x19,0xFD),
    ["Energy Steal"]      = string.char(0xFD,0x02,0x02,0x21,0x29,0xFD),
    ["Entropy"]           = string.char(0xFD,0x02,0x02,0x21,0x9F,0xFD),
    ["Evisceration"]      = string.char(0xFD,0x02,0x02,0x21,0x76,0xFD),
    ["Exenterator"]       = string.char(0xFD,0x02,0x02,0x21,0x9A,0xFD),
    ["Expiacion"]         = string.char(0xFD,0x02,0x02,0x21,0x93,0xFD),
    ["Fast Blade"]        = string.char(0xFD,0x02,0x02,0x21,0x07,0xFD),
    ["Fell Cleave"]       = string.char(0xFD,0x02,0x02,0x21,0xAC,0xFD),
    ["Final Heaven"]      = string.char(0xFD,0x02,0x02,0x21,0xCB,0xFD),
    ["Flat Blade"]        = string.char(0xFD,0x02,0x02,0x21,0x08,0xFD),
    ["Freezebite"]        = string.char(0xFD,0x02,0x02,0x21,0x09,0xFD),
    ["Frostbite"]         = string.char(0xFD,0x02,0x02,0x21,0x0B,0xFD),
    ["Full Break"]        = string.char(0xFD,0x02,0x02,0x21,0x69,0xFD),
    ["Gale Axe"]          = string.char(0xFD,0x02,0x02,0x21,0x1D,0xFD),
    ["Geirskogul"]        = string.char(0xFD,0x02,0x02,0x21,0xD3,0xFD),
    ["Ground Strike"]     = string.char(0xFD,0x02,0x02,0x21,0x7C,0xFD),
    ["Guillotine"]        = string.char(0xFD,0x02,0x02,0x21,0x59,0xFD),
    ["Gust Slash"]        = string.char(0xFD,0x02,0x02,0x21,0x24,0xFD),
    ["Hard Slash"]        = string.char(0xFD,0x02,0x02,0x21,0x11,0xFD),
    ["Herculean Slash"]   = string.char(0xFD,0x02,0x02,0x21,0xAA,0xFD),
    ["Howling Fist"]      = string.char(0xFD,0x02,0x02,0x21,0x3B,0xFD),
    ["Impulse Drive"]     = string.char(0xFD,0x02,0x02,0x21,0x7D,0xFD),
    ["Infernal Scythe"]   = string.char(0xFD,0x02,0x02,0x21,0xAE,0xFD),
    ["Insurgency"]        = string.char(0xFD,0x02,0x02,0x21,0x8B,0xFD),
    ["Iron Tempest"]      = string.char(0xFD,0x02,0x02,0x21,0x21,0xFD),
    ["Keen Edge"]         = string.char(0xFD,0x02,0x02,0x21,0x55,0xFD),
    ["King's Justice"]    = string.char(0xFD,0x02,0x02,0x21,0x83,0xFD),
    ["Knights of Round"]  = string.char(0xFD,0x02,0x02,0x21,0xCE,0xFD),
    ["Leg Sweep"]         = string.char(0xFD,0x02,0x02,0x21,0x22,0xFD),
    ["Mandalic Stab"]     = string.char(0xFD,0x02,0x02,0x21,0x89,0xFD),
    ["Mercy Stroke"]      = string.char(0xFD,0x02,0x02,0x21,0xCD,0xFD),
    ["Metatron Torment"]  = string.char(0xFD,0x02,0x02,0x21,0xD1,0xFD),
    ["Mistral Axe"]       = string.char(0xFD,0x02,0x02,0x21,0x73,0xFD),
    ["Mordant Rime"]      = string.char(0xFD,0x02,0x02,0x21,0x8D,0xFD),
    ["Nightmare Scythe"]  = string.char(0xFD,0x02,0x02,0x21,0x35,0xFD),
    ["One Inch Punch"]    = string.char(0xFD,0x02,0x02,0x21,0x16,0xFD),
    ["Onslaught"]         = string.char(0xFD,0x02,0x02,0x21,0xD0,0xFD),
    ["Penta Thrust"]      = string.char(0xFD,0x02,0x02,0x21,0x5A,0xFD),
    ["Power Slash"]       = string.char(0xFD,0x02,0x02,0x21,0x06,0xFD),
    ["Primal Rend"]       = string.char(0xFD,0x02,0x02,0x21,0x8C,0xFD),
    ["Pyrrhic Kleos"]     = string.char(0xFD,0x02,0x02,0x21,0x96,0xFD),
    ["Quietus"]           = string.char(0xFD,0x02,0x02,0x21,0xBD,0xFD),
    ["Raging Axe"]        = string.char(0xFD,0x02,0x02,0x21,0x10,0xFD),
    ["Raging Fists"]      = string.char(0xFD,0x02,0x02,0x21,0x14,0xFD),
    ["Raging Rush"]       = string.char(0xFD,0x02,0x02,0x21,0x56,0xFD),
    ["Raiden Thrust"]     = string.char(0xFD,0x02,0x02,0x21,0x0E,0xFD),
    ["Rampage"]           = string.char(0xFD,0x02,0x02,0x21,0x53,0xFD),
    ["Red Lotus Blade"]   = string.char(0xFD,0x02,0x02,0x21,0x03,0xFD),
    ["Resolution"]        = string.char(0xFD,0x02,0x02,0x21,0x9C,0xFD),
    ["Rudra's Storm"]     = string.char(0xFD,0x02,0x02,0x21,0xB8,0xFD),
    ["Ruinator"]          = string.char(0xFD,0x02,0x02,0x21,0x9D,0xFD),
    ["Sanguine Blade"]    = string.char(0xFD,0x02,0x02,0x21,0xA9,0xFD),
    ["Savage Blade"]      = string.char(0xFD,0x02,0x02,0x21,0x74,0xFD),
    ["Scourge"]           = string.char(0xFD,0x02,0x02,0x21,0xCF,0xFD),
    ["Seraph Blade"]      = string.char(0xFD,0x02,0x02,0x21,0x1B,0xFD),
    ["Shadow of Death"]   = string.char(0xFD,0x02,0x02,0x21,0x2A,0xFD),
    ["Shadowstitch"]      = string.char(0xFD,0x02,0x02,0x21,0x2B,0xFD),
    ["Shark Bite"]        = string.char(0xFD,0x02,0x02,0x21,0x71,0xFD),
    ["Shield Break"]      = string.char(0xFD,0x02,0x02,0x21,0x36,0xFD),
    ["Shijin Spiral"]     = string.char(0xFD,0x02,0x02,0x21,0x99,0xFD),
    ["Shining Blade"]     = string.char(0xFD,0x02,0x02,0x21,0x1E,0xFD),
    ["Shockwave"]         = string.char(0xFD,0x02,0x02,0x21,0x4F,0xFD),
    ["Shoulder Tackle"]   = string.char(0xFD,0x02,0x02,0x21,0x02,0xFD),
    ["Sickle Moon"]       = string.char(0xFD,0x02,0x02,0x21,0x51,0xFD),
    ["Skewer"]            = string.char(0xFD,0x02,0x02,0x21,0x62,0xFD),
    ["Slice"]             = string.char(0xFD,0x02,0x02,0x21,0x31,0xFD),
    ["Smash Axe"]         = string.char(0xFD,0x02,0x02,0x21,0x30,0xFD),
    ["Sonic Thrust"]      = string.char(0xFD,0x02,0x02,0x21,0xAF,0xFD),
    ["Spinning Attack"]   = string.char(0xFD,0x02,0x02,0x21,0x15,0xFD),
    ["Spinning Axe"]      = string.char(0xFD,0x02,0x02,0x21,0x52,0xFD),
    ["Spinning Scythe"]   = string.char(0xFD,0x02,0x02,0x21,0x57,0xFD),
    ["Spinning Slash"]    = string.char(0xFD,0x02,0x02,0x21,0x72,0xFD),
    ["Spiral Hell"]       = string.char(0xFD,0x02,0x02,0x21,0x79,0xFD),
    ["Spirits Within"]    = string.char(0xFD,0x02,0x02,0x21,0x04,0xFD),
    ["Stardiver"]         = string.char(0xFD,0x02,0x02,0x21,0xA0,0xFD),
    ["Steel Cyclone"]     = string.char(0xFD,0x02,0x02,0x21,0x7B,0xFD),
    ["Stringing Pummel"]  = string.char(0xFD,0x02,0x02,0x21,0x95,0xFD),
    ["Sturmwind"]         = string.char(0xFD,0x02,0x02,0x21,0x2C,0xFD),
    ["Swift Blade"]       = string.char(0xFD,0x02,0x02,0x21,0x6E,0xFD),
    ["Tachi: Ageha"]      = string.char(0xFD,0x02,0x02,0x21,0xB4,0xFD),
    ["Tachi: Enpi"]       = string.char(0xFD,0x02,0x02,0x21,0x43,0xFD),
    ["Tachi: Fudo"]       = string.char(0xFD,0x02,0x02,0x21,0xC0,0xFD),
    ["Tachi: Gekko"]      = string.char(0xFD,0x02,0x02,0x21,0x6F,0xFD),
    ["Tachi: Goten"]      = string.char(0xFD,0x02,0x02,0x21,0x54,0xFD),
    ["Tachi: Hobaku"]     = string.char(0xFD,0x02,0x02,0x21,0x3A,0xFD),
    ["Tachi: Jinpu"]      = string.char(0xFD,0x02,0x02,0x21,0x3D,0xFD),
    ["Tachi: Kagero"]     = string.char(0xFD,0x02,0x02,0x21,0x3C,0xFD),
    ["Tachi: Kaiten"]     = string.char(0xFD,0x02,0x02,0x21,0xD5,0xFD),
    ["Tachi: Kasha"]      = string.char(0xFD,0x02,0x02,0x21,0x81,0xFD),
    ["Tachi: Koki"]       = string.char(0xFD,0x02,0x02,0x21,0x3E,0xFD),
    ["Tachi: Rana"]       = string.char(0xFD,0x02,0x02,0x21,0x8F,0xFD),
    ["Tachi: Shoha"]      = string.char(0xFD,0x02,0x02,0x21,0xA2,0xFD),
    ["Tachi: Yukikaze"]   = string.char(0xFD,0x02,0x02,0x21,0x3F,0xFD),
    ["Thunder Thrust"]    = string.char(0xFD,0x02,0x02,0x21,0x26,0xFD),
    ["Torcleaver"]        = string.char(0xFD,0x02,0x02,0x21,0xBA,0xFD),
    ["Tornado Kick"]      = string.char(0xFD,0x02,0x02,0x21,0xA7,0xFD),
    ["Ukko's Fury"]       = string.char(0xFD,0x02,0x02,0x21,0xBC,0xFD),
    ["Upheaval"]          = string.char(0xFD,0x02,0x02,0x21,0x9E,0xFD),
    ["Victory Smite"]     = string.char(0xFD,0x02,0x02,0x21,0xB7,0xFD),
    ["Viper Bite"]        = string.char(0xFD,0x02,0x02,0x21,0x27,0xFD),
    ["Vorpal Blade"]      = string.char(0xFD,0x02,0x02,0x21,0x39,0xFD),
    ["Vorpal Scythe"]     = string.char(0xFD,0x02,0x02,0x21,0x58,0xFD),
    ["Vorpal Thrust"]     = string.char(0xFD,0x02,0x02,0x21,0x5B,0xFD),
    ["Wasp Sting"]        = string.char(0xFD,0x02,0x02,0x21,0x13,0xFD),
    ["Weapon Break"]      = string.char(0xFD,0x02,0x02,0x21,0x4E,0xFD),
    ["Wheeling Thrust"]   = string.char(0xFD,0x02,0x02,0x21,0x70,0xFD),
}

-- Return a real auto-translate token for the WS if we have its ID,
-- otherwise fall back to [Name] so chat is still readable.
local function ws_at(ws_name)
    return ws_at_ids[ws_name] or ("[" .. ws_name .. "]")
end

-- =========================
-- AUTO-TRANSLATE SKILLCHAIN RESULT IDS
-- Same encoding: type=0x02, lang=0x02, cat=0x1E (General Terms section)
-- =========================
local sc_at_ids = {
    ["Compression"]   = string.char(0xFD,0x02,0x02,0x1E,0xC2,0xFD),
    ["Darkness"]      = string.char(0xFD,0x02,0x02,0x1E,0xCA,0xFD),
    ["Detonation"]    = string.char(0xFD,0x02,0x02,0x1E,0xC8,0xFD),
    ["Distortion"]    = string.char(0xFD,0x02,0x02,0x1E,0xC0,0xFD),
    ["Fragmentation"] = string.char(0xFD,0x02,0x02,0x1E,0xBF,0xFD),
    ["Fusion"]        = string.char(0xFD,0x02,0x02,0x1E,0xC1,0xFD),
    ["Gravitation"]   = string.char(0xFD,0x02,0x02,0x1E,0xBE,0xFD),
    ["Impaction"]     = string.char(0xFD,0x02,0x02,0x1E,0xC9,0xFD),
    ["Induration"]    = string.char(0xFD,0x02,0x02,0x1E,0xC4,0xFD),
    ["Light"]         = string.char(0xFD,0x02,0x02,0x1E,0x4B,0xFD),
    ["Liquefaction"]  = string.char(0xFD,0x02,0x02,0x1E,0xC3,0xFD),
    ["Reverberation"] = string.char(0xFD,0x02,0x02,0x1E,0xC5,0xFD),
    ["Scission"]      = string.char(0xFD,0x02,0x02,0x1E,0xC7,0xFD),
    ["Transfixion"]   = string.char(0xFD,0x02,0x02,0x1E,0xC6,0xFD),

}

local function sc_at(sc_name)
    return sc_at_ids[sc_name] or ("[" .. sc_name .. "]")
end

-- Send a skillchain plan to /p (party chat).
-- steps = list of { name, job, ws }
-- result = final skillchain name
local function post_chain_to_party(steps, result)
    local msg = "/p SC: "
    for i, s in ipairs(steps) do
        if i > 1 then msg = msg .. " -> " end
        msg = msg .. s.name .. ": " .. ws_at(s.ws)
        if s.sc then
            msg = msg .. " = " .. sc_at(s.sc)
        end
    end
    msg = msg .. " = " .. sc_at(result)
    AshitaCore:GetChatManager():QueueCommand(1, msg)
end

-- =========================
-- WEAPONSKILL SKILL REQUIREMENTS
-- =========================
local ws_skill_requirements = {
    -- Hand-to-Hand
    ["Combo"] = 5,
    ["Shoulder Tackle"] = 40,
    ["One Inch Punch"] = 75,
    ["Backhand Blow"] = 100,
    ["Raging Fists"] = 125,
    ["Spinning Attack"] = 150,
    ["Howling Fist"] = 200,
    ["Dragon Kick"] = 225,
    ["Asuran Fists"] = 250,
    ["Final Heaven"] = 0, -- Relic (equip required)
    
    -- Dagger
    ["Wasp Sting"] = 5,
    ["Gust Slash"] = 40,
    ["Shadowstitch"] = 70,
    ["Viper Bite"] = 100,
    ["Cyclone"] = 125,
    ["Energy Steal"] = 150,
    ["Energy Drain"] = 175,
    ["Dancing Edge"] = 200,
    ["Shark Bite"] = 225,
    ["Evisceration"] = 230,
    ["Mercy Stroke"] = 0, -- Relic (equip required)
    
    -- Sword
    ["Fast Blade"] = 5,
    ["Burning Blade"] = 30,
    ["Red Lotus Blade"] = 50,
    ["Flat Blade"] = 75,
    ["Shining Blade"] = 100,
    ["Seraph Blade"] = 125,
    ["Circle Blade"] = 150,
    ["Spirits Within"] = 175,
    ["Vorpal Blade"] = 200,
    ["Swift Blade"] = 225,
    ["Savage Blade"] = 240,
    ["Knights of Round"] = 0, -- Relic (equip required)
    
    -- Great Sword
    ["Hard Slash"] = 5,
    ["Power Slash"] = 30,
    ["Frostbite"] = 70,
    ["Freezebite"] = 100,
    ["Shockwave"] = 150,
    ["Crescent Moon"] = 175,
    ["Sickle Moon"] = 200,
    ["Spinning Slash"] = 225,
    ["Ground Strike"] = 250,
    ["Scourge"] = 0, -- Relic (equip required)
    
    -- Axe
    ["Raging Axe"] = 5,
    ["Smash Axe"] = 40,
    ["Gale Axe"] = 70,
    ["Avalanche Axe"] = 100,
    ["Spinning Axe"] = 150,
    ["Rampage"] = 175,
    ["Calamity"] = 200,
    ["Mistral Axe"] = 225,
    ["Decimation"] = 240,
    ["Onslaught"] = 0, -- Relic (equip required)
    
    -- Great Axe
    ["Shield Break"] = 5,
    ["Iron Tempest"] = 40,
    ["Sturmwind"] = 70,
    ["Armor Break"] = 100,
    ["Keen Edge"] = 150,
    ["Weapon Break"] = 175,
    ["Raging Rush"] = 200,
    ["Full Break"] = 225,
    ["Steel Cyclone"] = 240,
    ["Metatron Torment"] = 0, -- Relic (equip required)
    
    -- Scythe
    ["Slice"] = 5,
    ["Dark Harvest"] = 30,
    ["Shadow of Death"] = 70,
    ["Nightmare Scythe"] = 100,
    ["Spinning Scythe"] = 125,
    ["Vorpal Scythe"] = 150,
    ["Guillotine"] = 200,
    ["Cross Reaper"] = 225,
    ["Spiral Hell"] = 240,
    ["Catastrophe"] = 0, -- Relic (equip required)
    
    -- Polearm
    ["Double Thrust"] = 5,
    ["Thunder Thrust"] = 30,
    ["Raiden Thrust"] = 70,
    ["Leg Sweep"] = 100,
    ["Penta Thrust"] = 150,
    ["Vorpal Thrust"] = 175,
    ["Skewer"] = 200,
    ["Wheeling Thrust"] = 225,
    ["Impulse Drive"] = 240,
    ["Geirskogul"] = 0, -- Relic (equip required)
    
    -- Katana
    ["Blade: Rin"] = 5,
    ["Blade: Retsu"] = 30,
    ["Blade: Teki"] = 70,
    ["Blade: To"] = 100,
    ["Blade: Chi"] = 150,
    ["Blade: Ei"] = 175,
    ["Blade: Jin"] = 200,
    ["Blade: Ten"] = 225,
    ["Blade: Ku"] = 250,
    ["Blade: Metsu"] = 0, -- Relic (equip required)
    
    -- Great Katana
    ["Tachi: Enpi"] = 5,
    ["Tachi: Hobaku"] = 30,
    ["Tachi: Goten"] = 70,
    ["Tachi: Kagero"] = 100,
    ["Tachi: Jinpu"] = 150,
    ["Tachi: Koki"] = 175,
    ["Tachi: Yukikaze"] = 200,
    ["Tachi: Gekko"] = 225,
    ["Tachi: Kasha"] = 250,
    ["Tachi: Kaiten"] = 0, -- Relic (equip required)
    
    -- Club
    ["Shining Strike"] = 5,
    ["Starlight"] = 40,
    ["Brainshaker"] = 70,
    ["Seraph Strike"] = 100,
    ["Moonlight"] = 125,
    ["Skullbreaker"] = 150,
    ["True Strike"] = 175,
    ["Judgment"] = 200,
    ["Hexa Strike"] = 220,
    ["Black Halo"] = 230,
    ["Randgrith"] = 0, -- Relic (equip required)
    
    -- Staff
    ["Heavy Swing"] = 5,
    ["Rock Crusher"] = 40,
    ["Earth Crusher"] = 70,
    ["Starburst"] = 100,
    ["Sunburst"] = 150,
    ["Shell Crusher"] = 175,
    ["Full Swing"] = 200,
    ["Spirit Taker"] = 215,
    ["Retribution"] = 230,
    ["Gate of Tartarus"] = 0, -- Relic (equip required)
    
    -- Archery
    ["Flaming Arrow"] = 5,
    ["Piercing Arrow"] = 40,
    ["Dulling Arrow"] = 80,
    ["Sidewinder"] = 175,
    ["Blast Arrow"] = 200,
    ["Arching Arrow"] = 225,
    ["Empyreal Arrow"] = 250,
    ["Namas Arrow"] = 0, -- Relic (equip required)
    
    -- Marksmanship
    ["Hot Shot"] = 5,
    ["Split Shot"] = 40,
    ["Sniper Shot"] = 80,
    ["Slug Shot"] = 175,
    ["Blast Shot"] = 200,
    ["Heavy Shot"] = 225,
    ["Detonator"] = 250,
    ["Coronach"] = 0, -- Relic (equip required)
    -- Blood Pact avatar TP moves (min SMN player level required)
    ["Camisado"]       = 1,
    ["Punch"]          = 1,
    ["Rock Throw"]     = 1,
    ["Barracuda Dive"] = 1,
    ["Claw"]           = 1,
    ["Axe Kick"]       = 1,
    ["Shock Strike"]   = 1,
    ["Poison Nails"]   = 5,
    ["Moonlit Charge"] = 5,
    ["Crescent Fang"]  = 10,
    ["Rock Buster"]    = 21,
    ["Burning Strike"] = 23,
    ["Tail Whip"]      = 26,
    ["Double Punch"]   = 30,
    ["Megalith Throw"] = 35,
    ["Double Slap"]    = 50,
    ["Eclipse Bite"]   = 65,
    ["Mountain Buster"]= 70,
    ["Spinning Dive"]  = 70,
    ["Predator Claws"] = 70,
    ["Rush"]           = 70,
    ["Chaotic Strike"] = 70,
}

-- Skill cap table by job and level (skill at each level for different weapon types)
-- Format: [job][weapontype][level] = skill
local skill_caps = {
    WAR = {
        GreatAxe = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=227,[70]=251,[75]=276},
        Axe = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Sword = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=212,[70]=228,[75]=250},
        GreatSword = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=214,[70]=233,[75]=256},
        Polearm = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        HandToHand = {[1]=4,[2]=6,[3]=9,[4]=12,[5]=14,[6]=17,[7]=20,[8]=22,[9]=25,[10]=28,[11]=31,[12]=33,[13]=36,[14]=39,[15]=41,[16]=44,[17]=47,[18]=49,[19]=52,[20]=55,[21]=58,[22]=60,[23]=63,[24]=66,[25]=68,[26]=71,[27]=74,[28]=76,[29]=79,[30]=82,[31]=85,[32]=87,[33]=90,[34]=93,[35]=95,[36]=98,[37]=101,[38]=103,[39]=106,[40]=109,[41]=112,[42]=114,[43]=117,[44]=120,[45]=122,[46]=125,[47]=128,[48]=130,[49]=133,[50]=136,[51]=141,[52]=145,[53]=150,[54]=155,[55]=159,[56]=164,[57]=169,[58]=173,[59]=178,[60]=183,[61]=185,[62]=186,[63]=188,[64]=190,[65]=192,[66]=194,[67]=195,[68]=197,[69]=199,[70]=201,[71]=203,[72]=204,[73]=206,[74]=208,[75]=210},
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        Scythe = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=152,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=199,[62]=203,[63]=207,[64]=210,[65]=214,[66]=218,[67]=222,[68]=225,[69]=229,[70]=233,[71]=237,[72]=242,[73]=246,[74]=251,[75]=256},
        Club = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        Staff = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=152,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=199,[62]=202,[63]=205,[64]=208,[65]=212,[66]=215,[67]=218,[68]=221,[69]=224,[70]=228,[71]=232,[72]=236,[73]=241,[74]=245,[75]=250},
        Archery = {[1]=4,[2]=6,[3]=9,[4]=12,[5]=14,[6]=17,[7]=20,[8]=22,[9]=25,[10]=28,[11]=31,[12]=33,[13]=36,[14]=39,[15]=41,[16]=44,[17]=47,[18]=49,[19]=52,[20]=55,[21]=58,[22]=60,[23]=63,[24]=66,[25]=68,[26]=71,[27]=74,[28]=76,[29]=79,[30]=82,[31]=85,[32]=87,[33]=90,[34]=93,[35]=95,[36]=98,[37]=101,[38]=103,[39]=106,[40]=109,[41]=112,[42]=114,[43]=117,[44]=120,[45]=122,[46]=125,[47]=128,[48]=130,[49]=133,[50]=136,[51]=141,[52]=145,[53]=150,[54]=155,[55]=159,[56]=164,[57]=169,[58]=173,[59]=178,[60]=183,[61]=185,[62]=186,[63]=188,[64]=190,[65]=192,[66]=194,[67]=195,[68]=197,[69]=199,[70]=201,[71]=203,[72]=204,[73]=206,[74]=208,[75]=210},
        Marksmanship = {[1]=4,[2]=6,[3]=9,[4]=12,[5]=14,[6]=17,[7]=20,[8]=22,[9]=25,[10]=28,[11]=31,[12]=33,[13]=36,[14]=39,[15]=41,[16]=44,[17]=47,[18]=49,[19]=52,[20]=55,[21]=58,[22]=60,[23]=63,[24]=66,[25]=68,[26]=71,[27]=74,[28]=76,[29]=79,[30]=82,[31]=85,[32]=87,[33]=90,[34]=93,[35]=95,[36]=98,[37]=101,[38]=103,[39]=106,[40]=109,[41]=112,[42]=114,[43]=117,[44]=120,[45]=122,[46]=125,[47]=128,[48]=130,[49]=133,[50]=136,[51]=141,[52]=145,[53]=150,[54]=155,[55]=159,[56]=164,[57]=169,[58]=173,[59]=178,[60]=183,[61]=185,[62]=186,[63]=188,[64]=190,[65]=192,[66]=194,[67]=195,[68]=197,[69]=199,[70]=201,[71]=203,[72]=204,[73]=206,[74]=208,[75]=210},
    },
    MNK = {
        HandToHand = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=227,[70]=251,[75]=276},
        Staff = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=212,[70]=228,[75]=250},
        Club = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
    },
    WHM = {
        Club = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=152,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=199,[62]=203,[63]=207,[64]=210,[65]=214,[66]=218,[67]=222,[68]=225,[69]=229,[70]=233,[71]=237,[72]=242,[73]=246,[74]=251,[75]=256},
        Staff = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
    },
    BLM = {
        Staff = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        Dagger = {[1]=4,[2]=6,[3]=9,[4]=12,[5]=14,[6]=17,[7]=20,[8]=22,[9]=25,[10]=28,[11]=31,[12]=33,[13]=36,[14]=39,[15]=41,[16]=44,[17]=47,[18]=49,[19]=52,[20]=55,[21]=58,[22]=60,[23]=63,[24]=66,[25]=68,[26]=71,[27]=74,[28]=76,[29]=79,[30]=82,[31]=85,[32]=87,[33]=90,[34]=93,[35]=95,[36]=98,[37]=101,[38]=103,[39]=106,[40]=109,[41]=112,[42]=114,[43]=117,[44]=120,[45]=122,[46]=125,[47]=128,[48]=130,[49]=133,[50]=136,[51]=141,[52]=145,[53]=150,[54]=155,[55]=159,[56]=164,[57]=169,[58]=173,[59]=178,[60]=183,[61]=185,[62]=186,[63]=188,[64]=190,[65]=192,[66]=194,[67]=195,[68]=197,[69]=199,[70]=201,[71]=203,[72]=204,[73]=206,[74]=208,[75]=210},
        Scythe = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Club = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
    },
    RDM = {
        Sword = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=212,[70]=228,[75]=250},
        Dagger = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=212,[70]=228,[75]=250},
        Club = {[1]=4,[5]=14,[10]=28,[15]=41,[20]=55,[25]=68,[30]=82,[35]=95,[40]=109,[45]=122,[50]=136,[55]=159,[60]=183,[65]=192,[70]=201,[75]=210},
        Archery = {[1]=4,[2]=6,[3]=9,[4]=12,[5]=14,[6]=17,[7]=20,[8]=22,[9]=25,[10]=28,[11]=31,[12]=33,[13]=36,[14]=39,[15]=41,[16]=44,[17]=47,[18]=49,[19]=52,[20]=55,[21]=58,[22]=60,[23]=63,[24]=66,[25]=68,[26]=71,[27]=74,[28]=76,[29]=79,[30]=82,[31]=85,[32]=87,[33]=90,[34]=93,[35]=95,[36]=98,[37]=101,[38]=103,[39]=106,[40]=109,[41]=112,[42]=114,[43]=117,[44]=120,[45]=122,[46]=125,[47]=128,[48]=130,[49]=133,[50]=136,[51]=141,[52]=145,[53]=150,[54]=155,[55]=159,[56]=164,[57]=169,[58]=173,[59]=178,[60]=183,[61]=185,[62]=186,[63]=188,[64]=190,[65]=192,[66]=194,[67]=195,[68]=197,[69]=199,[70]=201,[71]=203,[72]=204,[73]=206,[74]=208,[75]=210},
    },
    THF = {
        Dagger = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Sword = {[1]=4,[5]=14,[10]=28,[15]=41,[20]=55,[25]=68,[30]=82,[35]=95,[40]=109,[45]=122,[50]=136,[55]=159,[60]=183,[65]=192,[70]=201,[75]=210},
        HandToHand = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Club = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Archery = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=198,[65]=200,[66]=202,[67]=204,[68]=206,[69]=208,[70]=210,[71]=212,[72]=214,[73]=216,[74]=218,[75]=220},
        Marksmanship = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
    },
    PLD = {
        Sword = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=227,[70]=251,[75]=276},
        GreatSword = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=212,[70]=228,[75]=250},
        Club = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Staff = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=198,[65]=200,[66]=202,[67]=204,[68]=206,[69]=208,[70]=210,[71]=212,[72]=214,[73]=216,[74]=218,[75]=220},
        Polearm = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
    },
    DRK = {
        Scythe = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=227,[70]=251,[75]=276},
        GreatSword = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Sword = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=209,[70]=223,[75]=240},
        GreatAxe = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        Axe = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=209,[70]=223,[75]=240},
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=199,[65]=201,[66]=203,[67]=205,[68]=207,[69]=210,[70]=212,[71]=214,[72]=217,[73]=220,[74]=222,[75]=225},  -- derived curve (exact at 37/75)
        Club = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=198,[65]=200,[66]=202,[67]=204,[68]=206,[69]=208,[70]=210,[71]=212,[72]=214,[73]=216,[74]=218,[75]=220},
        Marksmanship = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
    },
    BST = {
        Axe = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
        Scythe = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=209,[70]=223,[75]=240},
        Sword = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Club = {[1]=4,[2]=6,[3]=9,[4]=12,[5]=14,[6]=17,[7]=20,[8]=22,[9]=25,[10]=28,[11]=31,[12]=33,[13]=36,[14]=39,[15]=41,[16]=44,[17]=47,[18]=49,[19]=52,[20]=55,[21]=58,[22]=60,[23]=63,[24]=66,[25]=68,[26]=71,[27]=74,[28]=76,[29]=79,[30]=82,[31]=85,[32]=87,[33]=90,[34]=93,[35]=95,[36]=98,[37]=101,[38]=103,[39]=106,[40]=109,[41]=112,[42]=114,[43]=117,[44]=120,[45]=122,[46]=125,[47]=128,[48]=130,[49]=133,[50]=136,[51]=141,[52]=145,[53]=150,[54]=155,[55]=159,[56]=164,[57]=169,[58]=173,[59]=178,[60]=183,[61]=185,[62]=186,[63]=188,[64]=190,[65]=192,[66]=194,[67]=195,[68]=197,[69]=199,[70]=201,[71]=203,[72]=204,[73]=206,[74]=208,[75]=210},
    },
    BRD = {
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        Sword = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=198,[65]=200,[66]=202,[67]=204,[68]=206,[69]=208,[70]=210,[71]=212,[72]=214,[73]=216,[74]=218,[75]=220},
        Staff = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
        Club = {[1]=4,[2]=6,[3]=9,[4]=12,[5]=14,[6]=17,[7]=20,[8]=22,[9]=25,[10]=28,[11]=31,[12]=33,[13]=36,[14]=39,[15]=41,[16]=44,[17]=47,[18]=49,[19]=52,[20]=55,[21]=58,[22]=60,[23]=63,[24]=66,[25]=68,[26]=71,[27]=74,[28]=76,[29]=79,[30]=82,[31]=85,[32]=87,[33]=90,[34]=93,[35]=95,[36]=98,[37]=101,[38]=103,[39]=106,[40]=109,[41]=112,[42]=114,[43]=117,[44]=120,[45]=122,[46]=125,[47]=128,[48]=130,[49]=133,[50]=136,[51]=141,[52]=145,[53]=150,[54]=155,[55]=159,[56]=164,[57]=169,[58]=173,[59]=178,[60]=183,[61]=185,[62]=186,[63]=188,[64]=190,[65]=192,[66]=194,[67]=195,[68]=197,[69]=199,[70]=201,[71]=203,[72]=204,[73]=206,[74]=208,[75]=210},
    },
    RNG = {
        Archery = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Marksmanship = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        Sword = {[1]=4,[5]=14,[10]=28,[15]=41,[20]=55,[25]=68,[30]=82,[35]=95,[40]=109,[45]=122,[50]=136,[55]=159,[60]=183,[65]=192,[70]=201,[75]=210},
        Axe = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=209,[70]=223,[75]=240},
        Club = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
    },
    SAM = {
        GreatKatana = {[1]=6,[2]=9,[3]=12,[4]=15,[5]=18,[6]=21,[7]=24,[8]=27,[9]=30,[10]=33,[11]=36,[12]=39,[13]=42,[14]=45,[15]=48,[16]=51,[17]=54,[18]=57,[19]=60,[20]=63,[21]=66,[22]=69,[23]=72,[24]=75,[25]=78,[26]=81,[27]=84,[28]=87,[29]=90,[30]=93,[31]=96,[32]=99,[33]=102,[34]=105,[35]=108,[36]=111,[37]=114,[38]=117,[39]=120,[40]=123,[41]=126,[42]=129,[43]=132,[44]=135,[45]=138,[46]=141,[47]=144,[48]=147,[49]=150,[50]=153,[51]=158,[52]=163,[53]=168,[54]=173,[55]=178,[56]=183,[57]=188,[58]=193,[59]=198,[60]=203,[61]=207,[62]=212,[63]=217,[64]=222,[65]=227,[66]=232,[67]=236,[68]=241,[69]=246,[70]=251,[71]=256,[72]=261,[73]=266,[74]=271,[75]=276},
        Polearm = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        Archery = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
        Dagger = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Sword = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
        Club = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
    },
    NIN = {
        Katana = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=223,[70]=244,[75]=269},
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
        HandToHand = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Sword = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=199,[65]=201,[66]=203,[67]=205,[68]=207,[69]=210,[70]=212,[71]=214,[72]=217,[73]=220,[74]=222,[75]=225},  -- derived curve (exact at 37/75)
        GreatKatana = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=198,[65]=200,[66]=202,[67]=204,[68]=206,[69]=208,[70]=210,[71]=212,[72]=214,[73]=216,[74]=218,[75]=220},
        Club = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Archery = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Marksmanship = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=199,[65]=201,[66]=203,[67]=205,[68]=207,[69]=210,[70]=212,[71]=214,[72]=217,[73]=220,[74]=222,[75]=225},  -- derived curve (exact at 37/75)
    },
    DRG = {
        Polearm = {[1]=6,[5]=18,[10]=33,[15]=48,[20]=63,[25]=78,[30]=93,[35]=108,[40]=123,[45]=138,[50]=153,[55]=178,[60]=203,[65]=227,[70]=251,[75]=276},
        Sword = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=198,[65]=200,[66]=202,[67]=204,[68]=206,[69]=208,[70]=210,[71]=212,[72]=214,[73]=216,[74]=218,[75]=220},
        Staff = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
        Dagger = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Club = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
    },
    SMN = {
        ["Blood Pact"] = {[1]=1,[5]=5,[10]=10,[21]=21,[23]=23,[26]=26,[30]=30,[35]=35,[50]=50,[65]=65,[70]=70,[75]=75}, -- identity: player level = skill threshold
        Staff = {[1]=5,[5]=16,[10]=31,[15]=45,[20]=60,[25]=74,[30]=89,[35]=103,[40]=118,[45]=132,[50]=147,[55]=171,[60]=196,[65]=212,[70]=228,[75]=250},
        Dagger = {[1]=4,[2]=6,[3]=9,[4]=11,[5]=14,[6]=16,[7]=19,[8]=21,[9]=24,[10]=26,[11]=29,[12]=31,[13]=34,[14]=36,[15]=39,[16]=41,[17]=44,[18]=46,[19]=49,[20]=51,[21]=54,[22]=56,[23]=59,[24]=61,[25]=64,[26]=66,[27]=69,[28]=71,[29]=74,[30]=76,[31]=79,[32]=81,[33]=84,[34]=86,[35]=89,[36]=91,[37]=94,[38]=96,[39]=99,[40]=101,[41]=104,[42]=106,[43]=109,[44]=111,[45]=114,[46]=116,[47]=119,[48]=121,[49]=124,[50]=126,[51]=131,[52]=135,[53]=140,[54]=144,[55]=149,[56]=154,[57]=158,[58]=163,[59]=167,[60]=172,[61]=174,[62]=176,[63]=178,[64]=179,[65]=181,[66]=183,[67]=185,[68]=187,[69]=189,[70]=190,[71]=192,[72]=194,[73]=196,[74]=198,[75]=200},  -- derived curve (exact at 37/75)
        Club = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=131,[47]=133,[48]=136,[49]=139,[50]=142,[51]=147,[52]=151,[53]=156,[54]=161,[55]=166,[56]=171,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
    },
    -- ToAU jobs: exact per-level tables from the HorizonXI job skill-cap
    -- lists (BLU/PUP/COR, every level 1-75):
    --   BLU  Sword A+ 276, Club B- 240
    --   COR  Dagger B+ 256, Sword B- 240, Marksmanship B 250, Throwing C+ 230
    --   PUP  Hand-to-Hand B+ 256, Dagger C- 220, Club D 210
    -- These lists cover only these three jobs; other jobs' tables are separate.
    BLU = {
        Sword = {[1]=6,[2]=9,[3]=12,[4]=15,[5]=18,[6]=21,[7]=24,[8]=27,[9]=30,[10]=33,[11]=36,[12]=39,[13]=42,[14]=45,[15]=48,[16]=51,[17]=54,[18]=57,[19]=60,[20]=63,[21]=66,[22]=69,[23]=72,[24]=75,[25]=78,[26]=81,[27]=84,[28]=87,[29]=90,[30]=93,[31]=96,[32]=99,[33]=102,[34]=105,[35]=108,[36]=111,[37]=114,[38]=117,[39]=120,[40]=123,[41]=126,[42]=129,[43]=132,[44]=135,[45]=138,[46]=141,[47]=144,[48]=147,[49]=150,[50]=153,[51]=158,[52]=163,[53]=168,[54]=173,[55]=178,[56]=183,[57]=188,[58]=193,[59]=198,[60]=203,[61]=207,[62]=212,[63]=217,[64]=222,[65]=227,[66]=232,[67]=236,[68]=241,[69]=246,[70]=251,[71]=256,[72]=261,[73]=266,[74]=271,[75]=276},
        Club = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
    },
    COR = {
        Marksmanship = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=199,[62]=202,[63]=205,[64]=208,[65]=212,[66]=215,[67]=218,[68]=221,[69]=225,[70]=228,[71]=232,[72]=236,[73]=241,[74]=245,[75]=250},
        -- Throwing C+ 105/230: stored for completeness, but not in COR's
        -- job_weapons because weaponskills.lua has no Throwing WS (none in era).
        Throwing = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=130,[47]=133,[48]=136,[49]=139,[50]=142,[51]=146,[52]=151,[53]=156,[54]=161,[55]=166,[56]=170,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=195,[63]=197,[64]=200,[65]=202,[66]=205,[67]=207,[68]=210,[69]=212,[70]=215,[71]=218,[72]=221,[73]=224,[74]=227,[75]=230},
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=199,[62]=203,[63]=207,[64]=210,[65]=214,[66]=218,[67]=221,[68]=225,[69]=229,[70]=233,[71]=237,[72]=242,[73]=246,[74]=251,[75]=256},
        Sword = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=198,[62]=201,[63]=204,[64]=206,[65]=209,[66]=212,[67]=214,[68]=217,[69]=220,[70]=223,[71]=226,[72]=229,[73]=233,[74]=236,[75]=240},
    },
    PUP = {
        HandToHand = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=22,[8]=25,[9]=28,[10]=31,[11]=34,[12]=36,[13]=39,[14]=42,[15]=45,[16]=48,[17]=51,[18]=54,[19]=57,[20]=60,[21]=63,[22]=65,[23]=68,[24]=71,[25]=74,[26]=77,[27]=80,[28]=83,[29]=86,[30]=89,[31]=92,[32]=94,[33]=97,[34]=100,[35]=103,[36]=106,[37]=109,[38]=112,[39]=115,[40]=118,[41]=121,[42]=123,[43]=126,[44]=129,[45]=132,[46]=135,[47]=138,[48]=141,[49]=144,[50]=147,[51]=151,[52]=156,[53]=161,[54]=166,[55]=171,[56]=176,[57]=181,[58]=186,[59]=191,[60]=196,[61]=199,[62]=203,[63]=207,[64]=210,[65]=214,[66]=218,[67]=221,[68]=225,[69]=229,[70]=233,[71]=237,[72]=242,[73]=246,[74]=251,[75]=256},
        Dagger = {[1]=5,[2]=7,[3]=10,[4]=13,[5]=16,[6]=19,[7]=21,[8]=24,[9]=27,[10]=30,[11]=33,[12]=35,[13]=38,[14]=41,[15]=44,[16]=47,[17]=49,[18]=52,[19]=55,[20]=58,[21]=61,[22]=63,[23]=66,[24]=69,[25]=72,[26]=75,[27]=77,[28]=80,[29]=83,[30]=86,[31]=89,[32]=91,[33]=94,[34]=97,[35]=100,[36]=103,[37]=105,[38]=108,[39]=111,[40]=114,[41]=117,[42]=119,[43]=122,[44]=125,[45]=128,[46]=130,[47]=133,[48]=136,[49]=139,[50]=142,[51]=146,[52]=151,[53]=156,[54]=161,[55]=166,[56]=170,[57]=175,[58]=180,[59]=185,[60]=190,[61]=192,[62]=194,[63]=196,[64]=198,[65]=200,[66]=202,[67]=204,[68]=206,[69]=208,[70]=210,[71]=212,[72]=214,[73]=216,[74]=218,[75]=220},
        Club = {[1]=4,[2]=6,[3]=9,[4]=12,[5]=14,[6]=17,[7]=20,[8]=22,[9]=25,[10]=28,[11]=31,[12]=33,[13]=36,[14]=39,[15]=41,[16]=44,[17]=47,[18]=49,[19]=52,[20]=55,[21]=58,[22]=60,[23]=63,[24]=66,[25]=68,[26]=71,[27]=74,[28]=76,[29]=79,[30]=82,[31]=85,[32]=87,[33]=90,[34]=93,[35]=95,[36]=98,[37]=101,[38]=103,[39]=106,[40]=109,[41]=112,[42]=114,[43]=117,[44]=120,[45]=122,[46]=125,[47]=128,[48]=130,[49]=133,[50]=136,[51]=140,[52]=145,[53]=150,[54]=154,[55]=159,[56]=164,[57]=168,[58]=173,[59]=178,[60]=183,[61]=184,[62]=186,[63]=188,[64]=190,[65]=192,[66]=194,[67]=195,[68]=197,[69]=199,[70]=201,[71]=202,[72]=204,[73]=206,[74]=208,[75]=210},
    },
}

-- Function to find minimum level required for a skill level
local function get_min_level_for_skill(job, weapon, required_skill, skill_bonus)
    if required_skill == 0 then return 1 end -- Relic WS (equip-based)
    skill_bonus = skill_bonus or 0

    local caps = skill_caps[job]
    if not caps then return 75 end

    local weapon_caps = caps[weapon]
    if not weapon_caps then return 75 end

    -- Find the minimum level where (skill + bonus) >= required_skill.
    -- Bonus represents merit-purchased combat skill (+8 max for 8/8).
    for level = 1, 75 do
        local skill_at_level = weapon_caps[level]
        if skill_at_level and (skill_at_level + skill_bonus) >= required_skill then
            return level
        end
    end

    -- Above the job's skill cap even at 75 (with merits): never usable.
    -- 99 fails can_use_ws (level <= 75) and sorts these last. Missing
    -- caps data still returns 75 above, so unknown combos stay allowed.
    return 99
end

-- Function to check if a player can use a weaponskill
local function can_use_ws(job, weapon, ws_name, player_level, skill_bonus)
    local required_skill = ws_skill_requirements[ws_name]
    if not required_skill then return true end -- Unknown WS, allow it

    if required_skill == 0 then return true end -- Relic WS (equip-based, assume they have it)

    -- If the job has no skill caps entry for this weapon, they get NO WS from it
    -- (e.g. RDM with Staff: can equip for casting but gets zero Staff WS)
    local caps = skill_caps[job]
    if caps and not caps[weapon] then return false end
    local min_level = get_min_level_for_skill(job, weapon, required_skill, skill_bonus)
    return player_level >= min_level
end

local target_options = {
    "Any",
    -- Lv3
    "Light","Darkness",
    -- Lv2
    "Fragmentation","Distortion","Fusion","Gravitation",
    -- Lv1
    "Transfixion","Scission","Liquefaction","Impaction",
    "Detonation","Reverberation","Compression","Induration",
}

local party_filter_options = {
    "All",
    "Party 1",
    "Party 2",
    "Party 3",
}

-- Alliance party (1-3) of a member slot index (0-17).
local function party_of(index)
    if not index then return nil end
    if index >= 0 and index <= 5 then return 1 end
    if index >= 6 and index <= 11 then return 2 end
    if index >= 12 and index <= 17 then return 3 end
    return nil
end

-- AutoChain's party checkboxes: chain_filters.ac_parties = { bool, bool, bool }.
-- Separate from the Chains tab's single-choice party_filter dropdown.
-- Self-provisioned (not in default_chain_filters) so the first load can
-- start from the old dropdown value: "Party 2" -> only Party 2 ticked,
-- "All" -> all three.
local function ac_parties()
    local p = chain_filters.ac_parties
    if type(p) ~= 'table' then
        local pf = chain_filters.party_filter
        p = {
            pf == nil or pf == 'All' or pf == 'Party 1',
            pf == nil or pf == 'All' or pf == 'Party 2',
            pf == nil or pf == 'All' or pf == 'Party 3',
        }
        chain_filters.ac_parties = p
    end
    return p
end

local function ac_party_on(i)
    return ac_parties()[i] ~= false
end

-- "111" style signature, for the AutoChain rebuild check.
local function ac_parties_sig()
    local p = ac_parties()
    return (p[1] ~= false and '1' or '0') .. (p[2] ~= false and '1' or '0') .. (p[3] ~= false and '1' or '0')
end

-- =========================
-- JOB DATA
-- =========================
local jobIdToShort = {
    [0]='---',[1]='WAR',[2]='MNK',[3]='WHM',[4]='BLM',[5]='RDM',[6]='THF',
    [7]='PLD',[8]='DRK',[9]='BST',[10]='BRD',[11]='RNG',[12]='SAM',
    [13]='NIN',[14]='DRG',[15]='SMN',[16]='BLU',[17]='COR',[18]='PUP',
}

local function job_short(id)
    return jobIdToShort[id] or ('J'..tostring(id))
end

local all_jobs = {
    "WAR","MNK","WHM","BLM","RDM","THF",
    "PLD","DRK","BST","BRD","RNG","SAM",
    "NIN","DRG","SMN","BLU","COR","PUP"
}

local mage_jobs = {
    WHM=true, BLM=true, SMN=true, BRD=true, RDM=true,
}

-- =========================
-- SKILLCHAIN TIERS
-- =========================
local lv1_props = {
    Transfixion=true, Scission=true, Liquefaction=true, Impaction=true,
    Detonation=true, Reverberation=true, Compression=true, Induration=true,
}
local lv2_props = {
    Fusion=true, Distortion=true, Fragmentation=true, Gravitation=true,
}
local lv3_props = {
    Light=true, Darkness=true,
}

local function chain_tier(name)
    if not name then return 0 end
    if lv3_props[name] then return 3 end
    if lv2_props[name] then return 2 end
    if lv1_props[name] then return 1 end
    return 0
end

local function tier_allowed(tier)
    if tier == 1 then return chain_filters.show_lv1 end
    if tier == 2 then return chain_filters.show_lv2 end
    if tier == 3 then return chain_filters.show_lv3 end
    return false
end

-- Target filter is for Step 2 only (best2 in AutoChain; step2 lists in Chains)
local function target_allowed(result_name)
    if not result_name then return false end
    if chain_filters.target == nil or chain_filters.target == "Any" then
        return true
    end
    return (result_name == chain_filters.target)
end

-- Per-member "Has Relic" toggle. Session-only (not persisted): keyed by
-- name..index. Declared here (above is_relic_allowed) for the same
-- lexical-scoping reason called out near member_merits below -- a local
-- declared after the function body would resolve to a (nil) global
-- inside it.
--
-- Semantics: true == this player owns the relic, so relic WSes are
-- allowed for them. Default (nil/false) == relic WSes are filtered out
-- for this player. WS detection (see packet_in) will auto-flip this on
-- when a player is observed using a relic-only WS.
local member_has_relic = {}

-- Helper function to check if WS passes per-member relic filter and job restriction
local function is_relic_allowed(ws_name, member)
    if relic_ws[ws_name]
        and member and member.name and member.index
        and not member_has_relic[member.name .. member.index] then
        return false
    end
    if member and member.job and not is_job_allowed(ws_name, member.job, member.sub) then
        return false
    end
    return true
end

-- Helper function to check if WS passes level filter
local function ws_level_allowed(job, weapon, ws_name, player_level, skill_bonus)
    -- Blue magic closer: BLU main job only. With "Check level" on it needs
    -- the spell's cast level and Chain Affinity (blu_min_level).
    if blu_spells[ws_name] then
        if job ~= 'BLU' then return false end
        if not chain_filters.hide_unavailable_ws then return true end
        return (player_level or 75) >= blu_min_level(ws_name)
    end

    -- Always enforce: if the job has no skill caps for this weapon they get no WS
    -- (this applies even when "Check Level" filter is off)
    local caps = skill_caps[job]
    if caps and not caps[weapon] then return false end

    -- Level gating is only applied when "Check Level" is enabled
    if not chain_filters.hide_unavailable_ws then
        return true
    end
    return can_use_ws(job, weapon, ws_name, player_level or 75, skill_bonus)
end

-- Returns 0 or MERIT_SKILL_BONUS depending on whether the user has
-- ticked the merit checkbox for this member. Centralized so any new
-- ws_level_allowed / get_min_level_for_skill caller just funnels through
-- this and stays consistent with the UI toggle.
--
-- Note: member_merits and MERIT_SKILL_BONUS are declared here (not later
-- with selected_weapons) because Lua's lexical scoping means a local
-- declared after this function definition would NOT be visible inside
-- the function body — it would resolve to a (nil) global instead. So we
-- declare them up-front here, then reference them from the UI/render
-- code further down.
local member_merits = {}
local MERIT_SKILL_BONUS = 8
local function member_skill_bonus(m)
    if not m or not m.name or not m.index then return 0 end
    if member_merits[m.name .. m.index] then return MERIT_SKILL_BONUS end
    return 0
end

-- =========================
-- RENKEI TABLE (Directional)
-- Light + Light and Darkness + Darkness are the "Light II / Darkness II"
-- chains (HorizonXI wiki Level 3 table; Chains addon: level 4). A relic's
-- Lv3 attribute only chains off another Lv3 attribute: another relic WS,
-- or a Light/Darkness skillchain resonance. Nothing can follow them, so
-- the resolvers flag these results as final (see sc_final / sc_label).
-- =========================
local renkei = {
    -- LEVEL 1
    -- Source: HorizonXI wiki skillchain chart (authoritative for 75-era)
    Impaction = {
        Liquefaction = "Liquefaction",
        Detonation   = "Detonation",
    },
    Scission = {
        Liquefaction  = "Liquefaction",
        Detonation    = "Detonation",
        Reverberation = "Reverberation",
    },
    Reverberation = {
        Impaction   = "Impaction",
        Induration  = "Induration",
    },
    Induration = {
        Impaction     = "Impaction",
        Compression   = "Compression",
        Reverberation = "Fragmentation",
    },
    Compression = {
        Detonation   = "Detonation",
        Transfixion  = "Transfixion",
    },
    Detonation = {
        Scission     = "Scission",
        Compression  = "Gravitation",
    },
    Liquefaction = {
        Scission     = "Scission",
        Impaction    = "Fusion",
    },
    Transfixion = {
        Reverberation = "Reverberation",
        Compression   = "Compression",
        Scission      = "Distortion",
    },

    -- LEVEL 2
    Distortion = {
        Gravitation  = "Darkness",
        Fusion       = "Fusion",
    },
    Fusion = {
        Fragmentation = "Light",
        Gravitation   = "Gravitation",
    },
    Gravitation = {
        Distortion    = "Darkness",
        Fragmentation = "Fragmentation",
    },
    Fragmentation = {
        Fusion       = "Light",
        Distortion   = "Distortion",
    },

    -- LEVEL 3: only a matching Lv3 attribute (another relic WS) chains,
    -- giving Light II / Darkness II (same result name, flagged final)
    Light    = { Light    = "Light" },
    Darkness = { Darkness = "Darkness" },
}

-- Resolves a skillchain result matching the game's priority rules:
-- The opener's A property is tried first against the closer's properties in
-- priority order (A then B). Only if no chain is found does it fall to the
-- opener's B property, again checking the closer's properties in order.
-- This matches the in-game behavior described on the wiki:
-- "The attribute with highest priority is always chosen when multiple
--  Skillchain possibilities are presented."
-- Third return value `final`: true for Light II / Darkness II (the match
-- came from a Lv3 attribute), which can't be continued by a 3rd step.
local function compute_best(propsA, propsB)
    if not propsA or not propsB then return nil, 0 end

    for _, p1 in ipairs(propsA) do          -- opener: A first, then B
        local map = renkei[p1]
        if map then
            for _, p2 in ipairs(propsB) do  -- closer: A first, then B
                local r = map[p2]
                if r then
                    -- first valid match wins
                    return r, chain_tier(r), chain_tier(p1) == 3
                end
            end
        end
    end
    return nil, 0
end

local function compute_from_resonance(res_prop, propsB)
    if not res_prop or not propsB then return nil, 0 end
    local map = renkei[res_prop]
    if not map then return nil, 0 end

    local best_name, best_tier = nil, 0
    for _, p2 in ipairs(propsB) do
        local r = map[p2]
        if r then
            local t = chain_tier(r)
            if t > best_tier then
                best_name, best_tier = r, t
            end
        end
    end
    -- off a Light/Darkness resonance only a relic's Lv3 attribute chains:
    -- that is Light II / Darkness II (final)
    return best_name, best_tier, best_name ~= nil and chain_tier(res_prop) == 3
end

-- Display name for a result: "Light II" / "Darkness II" when final.
local function sc_label(name, final)
    if final and name then return name .. ' II' end
    return name
end

-- =========================
-- PRECOMPUTED SKILLCHAIN TABLE (built once, at module load)
-- Every possible combination is resolved here exactly once:
--   SC_PAIR[propsA][propsB]  every opener WS (all of ws_db) x every closer
--                            move (all of ws_db + blue magic closers)
--   SC_CONT[res][propsB]     every resonance x every closer move (step 3)
-- Values are shared {result, tier, final} tables (final = Light II /
-- Darkness II). Only combinations that chain are stored; a row is complete over
-- SC_CLOSER, so a missing entry means "no skillchain".
-- Keys are the props tables themselves (shared from ws_db / blu_props and
-- never mutated), so every existing resolve_best / resolve_from_resonance
-- call site -- AutoChain and the Chains tab -- becomes a lookup with no
-- changes. Props tables from anywhere else fall back to computing.
-- Blue magic is only ever a closer, so it never gets an SC_PAIR row.
-- =========================
local SC_PAIR, SC_CONT, SC_CLOSER = {}, {}, {}
local SC_STATS = { openers = 0, closers = 0, pairs = 0, chains = 0, conts = 0 }
do
    local res_shared = {}   -- one {name, tier, final} table per result
    local function res_of(name, tier, final)
        local key = final and (name .. '#final') or name
        local r = res_shared[key]
        if not r then r = { name, tier, final and true or false }; res_shared[key] = r end
        return r
    end

    local openers = {}
    for _, list in pairs(ws_db) do
        for _, props in pairs(list) do
            if type(props) == 'table' then openers[props] = true; SC_CLOSER[props] = true end
        end
    end
    for _, props in pairs(blu_props) do SC_CLOSER[props] = true end

    for _ in pairs(SC_CLOSER) do SC_STATS.closers = SC_STATS.closers + 1 end
    for pa in pairs(openers) do
        SC_STATS.openers = SC_STATS.openers + 1
        local row = {}
        for pb in pairs(SC_CLOSER) do
            SC_STATS.pairs = SC_STATS.pairs + 1
            local r, t, fin = compute_best(pa, pb)
            if r then row[pb] = res_of(r, t, fin); SC_STATS.chains = SC_STATS.chains + 1 end
        end
        SC_PAIR[pa] = row
    end
    for res in pairs(renkei) do
        local row = {}
        for pb in pairs(SC_CLOSER) do
            local r, t, fin = compute_from_resonance(res, pb)
            if r then row[pb] = res_of(r, t, fin); SC_STATS.conts = SC_STATS.conts + 1 end
        end
        SC_CONT[res] = row
    end
end

local function resolve_best(propsA, propsB)
    if not propsA or not propsB then return nil, 0 end
    local row = SC_PAIR[propsA]
    if row and SC_CLOSER[propsB] then
        local hit = row[propsB]
        if hit then return hit[1], hit[2], hit[3] end
        return nil, 0
    end
    return compute_best(propsA, propsB)
end

local function resolve_from_resonance(res_prop, propsB)
    if not res_prop or not propsB then return nil, 0 end
    local row = SC_CONT[res_prop]
    if row and SC_CLOSER[propsB] then
        local hit = row[propsB]
        if hit then return hit[1], hit[2], hit[3] end
        return nil, 0
    end
    return compute_from_resonance(res_prop, propsB)
end

-- =========================
-- WEAPON DATA
-- =========================
local job_weapons = {
    WAR = {"GreatAxe","Axe","Sword","GreatSword","Polearm","Scythe","Club"},
    MNK = {"HandToHand","Staff","Club"},
    WHM = {"Club","Staff"},
    BLM = {"Staff","Dagger","Club"},
    RDM = {"Sword","Dagger","Club"},
    THF = {"Dagger","Sword","HandToHand"},
    PLD = {"Sword","GreatSword","Club","Staff"},
    DRK = {"Scythe","GreatSword","GreatAxe","Sword","Axe"},
    BST = {"Axe","Dagger","Scythe"},
    BRD = {"Dagger","Sword","Staff"},
    RNG = {"Archery","Marksmanship","Dagger","Sword","Axe"},
    SAM = {"GreatKatana","Polearm","Archery"},
    NIN = {"Katana","Dagger","HandToHand"},
    DRG = {"Polearm","Sword","Staff"},
    SMN = {"Staff","Dagger","Club","Blood Pact"},
    BLU = {"Sword","Club"},
    COR = {"Marksmanship","Dagger","Sword"},
    PUP = {"HandToHand","Dagger","Club"},
}

local default_weapon = {
    WAR="GreatAxe", MNK="HandToHand", WHM="Club", BLM="Staff",
    RDM="Sword", THF="Dagger", PLD="Sword", DRK="Scythe",
    BST="Axe", BRD="Dagger", RNG="Archery", SAM="GreatKatana",
    NIN="Katana", DRG="Polearm", SMN="Blood Pact", BLU="Sword",
    COR="Marksmanship", PUP="HandToHand",
}

local selected_weapons = {}

-- Per-member merit toggle. Session-only (not persisted): keyed by
-- name..index. Declared earlier in the file (see member_skill_bonus
-- helper near line ~828) so the helper can capture it lexically.
-- Don't redeclare it here -- doing so would shadow the original and
-- break the helper.

-- =========================
-- PARTY CACHE
-- Stores last known good data per member (name..index key).
-- Used as fallback when a member is not in the same zone as the local player.
-- =========================
local party_cache = {}

-- =========================
-- CHAIN UI STATE
-- =========================

local chain_weapon_types = {
    "Axe","Club","Dagger","GreatAxe","GreatKatana","GreatSword",
    "HandToHand","Katana","Marksmanship","Polearm","Scythe",
    "Blood Pact","Staff","Sword",
}
local chain_ui = {
    initiator_index = 1,
    initiator_ws = nil,
    closer_index = 2,
    closer_ws = nil,
    third_index = 1,
    third_ws = nil,
    opener_weapon_override = nil, -- nil = use selected_weapons
    closer_weapon_override = nil, -- nil = use selected_weapons
}

-- =========================
-- AUTOCHAIN STATE
-- =========================
-- 3-step chains are not stored as rows. A 3-step chain is a 2-step chain
-- (from all_chains_2) plus a continuation, and continuations depend only on
-- the 2-step result (resonance). build_all_chains keeps one continuation
-- list per resonance and per-tier prefix counts; chain3_at(tier, i) makes
-- a row only when the UI asks for it (memoized until the next rebuild).
local function empty_c3()
    return {
        order  = {},                               -- 2-step chains in 3-step display order
        conts  = {},                               -- [resonance][tier] = { {c, ws3, result3, tier3}, ... }
        pref   = { [3] = {}, [2] = {}, [1] = {} }, -- [tier][k] = 3-step chains in order[1..k]
        count  = { [3] = 0, [2] = 0, [1] = 0 },
        total  = 0,
        self_sc = false,
        rows   = { [3] = {}, [2] = {}, [1] = {} }, -- memoized rows handed to the UI
    }
end

local autochain = {
    all_chains_2 = {},
    chains_by_tier_2 = { [3] = {}, [2] = {}, [1] = {} },
    c3 = empty_c3(),
    last_scan_members = 0,
    cache_valid = false,
    last_filter_state = nil,
    -- Pagination state
    display_offset_2 = { [3] = 0, [2] = 0, [1] = 0 },
    display_offset_3 = { [3] = 0, [2] = 0, [1] = 0 },
    chains_per_page = 100,
}

-- =========================
-- MAGIC BURST TOOLTIP
-- Hovering a skillchain result shows, on one line, the elements that can
-- magic burst on it (e.g. "Magic burst: Lightning, Wind"). Elements per
-- result from horizonffxi.wiki (Magic_Burst, Category:Skillchains).
-- =========================
local SC_BURST = {
    Liquefaction  = { 'Fire' },
    Induration    = { 'Ice' },
    Detonation    = { 'Wind' },
    Scission      = { 'Earth' },
    Impaction     = { 'Lightning' },
    Reverberation = { 'Water' },
    Transfixion   = { 'Light' },
    Compression   = { 'Dark' },
    Fusion        = { 'Fire', 'Light' },
    Fragmentation = { 'Lightning', 'Wind' },
    Distortion    = { 'Water', 'Ice' },
    Gravitation   = { 'Earth', 'Dark' },
    Light         = { 'Fire', 'Light', 'Lightning', 'Wind' },
    Darkness      = { 'Water', 'Ice', 'Earth', 'Dark' },
}

local BURST_COLORS = {
    Fire      = {1.00, 0.45, 0.35, 1.0},
    Ice       = {0.55, 0.85, 1.00, 1.0},
    Wind      = {0.45, 0.90, 0.50, 1.0},
    Earth     = {0.85, 0.70, 0.40, 1.0},
    Lightning = {0.80, 0.60, 1.00, 1.0},
    Water     = {0.40, 0.60, 1.00, 1.0},
    Light     = {1.00, 1.00, 0.85, 1.0},
    Dark      = {0.65, 0.55, 0.75, 1.0},
}

-- Call right after drawing a result (text or selectable): shows the
-- burst tooltip while that item is hovered. No-op for anything that is
-- not a skillchain result (e.g. the "Any" target).
local function burst_tooltip(result)
    local els = result and SC_BURST[result]
    if not els or not imgui.IsItemHovered() then return end
    local dim = {0.7, 0.7, 0.7, 1.0}
    imgui.BeginTooltip()
    imgui.TextColored(dim, 'Magic burst:')
    for i, el in ipairs(els) do
        imgui.SameLine(0, i == 1 and 6 or 4)
        imgui.TextColored(BURST_COLORS[el] or dim, el)
        if i < #els then
            imgui.SameLine(0, 0)
            imgui.TextColored(dim, ',')
        end
    end
    imgui.EndTooltip()
end

-- Helper function for colored tier text (needed by display functions)
local function draw_colored_text(text, tier)
    if tier == 3 then
        imgui.TextColored(_K[2], text)   -- Gold
    elseif tier == 2 then
        imgui.TextColored(_K[3], text)  -- Blue
    elseif tier == 1 then
        imgui.TextColored(_K[4], text) -- Gray
    else
        imgui.Text(text)
    end
end

-- Helper function to get color based on tier
local function get_tier_color(tier)
    if tier == 3 then
        return {1.0, 0.84, 0.0, 1.0}  -- Gold
    elseif tier == 2 then
        return {0.40, 0.70, 1.0, 1.0} -- Blue
    elseif tier == 1 then
        return {0.70, 0.70, 0.70, 1.0} -- Gray
    else
        return {1.0, 1.0, 1.0, 1.0}   -- White
    end
end

local function display_chain_2(r)
    -- Display result at the top
    imgui.Text("Result: ")
    imgui.SameLine()
    draw_colored_text(string.format("%s (Lv%d)", sc_label(r.result, r.final), r.tier), r.tier)
    burst_tooltip(r.result)
    imgui.SameLine()
    if imgui.SmallButton("Post##ac2_" .. r.a.name .. r.ws1 .. r.b.name .. r.ws2) then
        post_chain_to_party({
            { name = r.a.name, job = r.a.job, ws = r.ws1 },
            { name = r.b.name, job = r.b.job, ws = r.ws2 },
        }, r.result)
    end
    imgui.Spacing()

    imgui.Indent(10)
    imgui.Text(string.format("%s (%s)", r.a.name, r.a.job))
    imgui.SameLine()
    imgui.TextColored({0.7, 0.7, 0.7, 1.0}, "-->")
    imgui.SameLine()
    imgui.TextColored(get_tier_color(r.tier), r.ws1)
    imgui.Spacing()
    imgui.Text(string.format("%s (%s)", r.b.name, r.b.job))
    imgui.SameLine()
    imgui.TextColored({0.7, 0.7, 0.7, 1.0}, "-->")
    imgui.SameLine()
    draw_move_name(r.ws2, get_tier_color(r.tier))
    imgui.Unindent(10)
end

local function display_chain_3(r)
    -- Display final result at the top
    imgui.Text("Final Result: ")
    imgui.SameLine()
    draw_colored_text(string.format("%s (Lv%d)", sc_label(r.result3, r.final3), r.tier3), r.tier3)
    burst_tooltip(r.result3)
    imgui.SameLine()
    if imgui.SmallButton("Post##ac3_" .. r.a.name .. r.ws1 .. r.b.name .. r.ws2 .. r.c.name .. r.ws3) then
        post_chain_to_party({
            { name = r.a.name, job = r.a.job, ws = r.ws1 },
            { name = r.b.name, job = r.b.job, ws = r.ws2, sc = r.result2 },
            { name = r.c.name, job = r.c.job, ws = r.ws3 },
        }, r.result3)
    end
    imgui.Spacing()

    imgui.Indent(10)
    imgui.Text(string.format("%s (%s)", r.a.name, r.a.job))
    imgui.SameLine()
    imgui.TextColored({0.7, 0.7, 0.7, 1.0}, "-->")
    imgui.SameLine()
    imgui.TextColored(get_tier_color(r.tier3), r.ws1)
    imgui.Spacing()
    imgui.Text(string.format("%s (%s)", r.b.name, r.b.job))
    imgui.SameLine()
    imgui.TextColored({0.7, 0.7, 0.7, 1.0}, "-->")
    imgui.SameLine()
    draw_move_name(r.ws2, get_tier_color(r.tier3))
    imgui.Spacing()
    imgui.Text(string.format("%s (%s)", r.c.name, r.c.job))
    imgui.SameLine()
    imgui.TextColored({0.7, 0.7, 0.7, 1.0}, "-->")
    imgui.SameLine()
    draw_move_name(r.ws3, get_tier_color(r.tier3))
    imgui.Unindent(10)
end

local function invalidate_autochain()
    autochain.all_chains_2 = {}
    autochain.chains_by_tier_2 = { [3] = {}, [2] = {}, [1] = {} }
    autochain.c3 = empty_c3()
    autochain.cache_valid = false
    autochain.display_offset_2 = { [3] = 0, [2] = 0, [1] = 0 }
    autochain.display_offset_3 = { [3] = 0, [2] = 0, [1] = 0 }
end

-- =========================
-- AUTOCHAIN BUILDER
-- - Every skillchain combination is already resolved in SC_PAIR / SC_CONT
--   (built once at load); this only looks results up for the current party
-- - Each member's usable moves are filtered once per rebuild
-- - 2-step: filtered by target, must be A != B
-- - 3-step: continuer off the 2-step resonance, ignores target,
--   must be A != B != C; referenced, not stored (see empty_c3 / chain3_at)
-- - Sorted by tier (descending)
-- =========================
local function build_all_chains(members)
    autochain.all_chains_2 = {}
    autochain.chains_by_tier_2 = { [3] = {}, [2] = {}, [1] = {} }
    autochain.c3 = empty_c3()
    autochain.last_scan_members = #members

    -- Save current filter state for comparison
    autochain.last_filter_state = {
        hide_mages = chain_filters.hide_mages,
        show_lv1 = chain_filters.show_lv1,
        show_lv2 = chain_filters.show_lv2,
        show_lv3 = chain_filters.show_lv3,
        hide_unavailable_ws = chain_filters.hide_unavailable_ws,
        blu_closers = blu_closers_on(),
        target = chain_filters.target,
        ac_parties = ac_parties_sig(),
        excluded_members = chain_filters.excluded_members,
    }

    -- apply mage filter and party filter
    local list = {}
    for _,m in ipairs(members) do
        local passes_mage_filter = not (chain_filters.hide_mages and mage_jobs[m.job])

        local pidx = party_of(m.index)
        local passes_party_filter = pidx ~= nil and ac_party_on(pidx)

        if passes_mage_filter and passes_party_filter
            and not chain_filters.excluded_members[m.name .. m.index] then
            table.insert(list, m)
        end
    end

    local self_sc = chain_filters.allow_self_sc and true or false
    local min_list_size = self_sc and 1 or 2
    if #list < min_list_size then
        autochain.cache_valid = true
        return
    end

    -- Each member's usable moves, filtered once (relic, job, level).
    -- Openers: weapon WS only. Closers: closer_moves() (+ blue magic for BLU).
    local opens, closes = {}, {}
    for i, m in ipairs(list) do
        local w = selected_weapons[m.name .. m.index]
        local bonus = member_skill_bonus(m)
        local o, c = {}, {}
        for ws, props in pairs(ws_db[w] or {}) do
            if is_relic_allowed(ws, m) and ws_level_allowed(m.job, w, ws, m.level, bonus) then
                o[#o + 1] = { ws, props }
            end
        end
        for ws, props in pairs(closer_moves(m, w)) do
            if is_relic_allowed(ws, m) and ws_level_allowed(m.job, w, ws, m.level, bonus) then
                c[#c + 1] = { ws, props }
            end
        end
        opens[i], closes[i] = o, c
    end

    -- PASS 1: ALL 2-STEP CHAINS (A != B enforced)
    local all2 = autochain.all_chains_2
    for i, a in ipairs(list) do
        local oa = opens[i]
        for j, b in ipairs(list) do
            if i ~= j or self_sc then
                local cb = closes[j]
                for x = 1, #oa do
                    local ws1, p1 = oa[x][1], oa[x][2]
                    for y = 1, #cb do
                        local r2, t2, fin2 = resolve_best(p1, cb[y][2])
                        if r2 and tier_allowed(t2) and target_allowed(r2) then
                            all2[#all2 + 1] = {
                                a=a, b=b,
                                ws1=ws1, ws2=cb[y][1],
                                result=r2, tier=t2,
                                final=fin2,   -- Light II / Darkness II: no step 3
                            }
                        end
                    end
                end
            end
        end
    end

    -- Sort 2-step chains by tier (descending)
    table.sort(all2, function(x, y)
        if x.tier ~= y.tier then return x.tier > y.tier end
        if x.a.name ~= y.a.name then return x.a.name < y.a.name end
        if x.b.name ~= y.b.name then return x.b.name < y.b.name end
        if x.ws1 ~= y.ws1 then return x.ws1 < y.ws1 end
        return x.ws2 < y.ws2
    end)

    -- Group 2-step chains by tier and cache
    for _, chain in ipairs(all2) do
        table.insert(autochain.chains_by_tier_2[chain.tier], chain)
    end

    if #list < (self_sc and 1 or 3) or #all2 == 0 then
        autochain.cache_valid = true
        return
    end

    -- PASS 2: 3-STEP CHAINS (A != B != C enforced), referenced not stored
    local c3 = autochain.c3
    c3.self_sc = self_sc

    -- 2-step chains in 3-step display order (opener, closer, their WS);
    -- each one's continuations then follow sorted by continuer and WS.
    local order = c3.order
    for k, ch in ipairs(all2) do order[k] = ch end
    table.sort(order, function(x, y)
        if x.a.name ~= y.a.name then return x.a.name < y.a.name end
        if x.b.name ~= y.b.name then return x.b.name < y.b.name end
        if x.ws1 ~= y.ws1 then return x.ws1 < y.ws1 end
        return x.ws2 < y.ws2
    end)

    -- One continuation list per resonance (at most one per property),
    -- plus how many entries each continuer contributes per tier, so the
    -- A/B exclusion is a subtraction instead of a scan.
    local conts, cnt_by = c3.conts, {}
    local function by_continuer(x, y)
        if x.c.name ~= y.c.name then return x.c.name < y.c.name end
        return x.ws3 < y.ws3
    end
    for _, ch in ipairs(order) do
        local res = ch.result
        if not conts[res] then
            local byt = { [3] = {}, [2] = {}, [1] = {} }
            local cnt = { [3] = {}, [2] = {}, [1] = {} }
            for k, c in ipairs(list) do
                local cc = closes[k]
                for y = 1, #cc do
                    local r3, t3, fin3 = resolve_from_resonance(res, cc[y][2])
                    if r3 and tier_allowed(t3) then
                        local lst = byt[t3]
                        lst[#lst + 1] = { c = c, ws3 = cc[y][1], result3 = r3, tier3 = t3, final3 = fin3 }
                        cnt[t3][c.index] = (cnt[t3][c.index] or 0) + 1
                    end
                end
            end
            for t = 1, 3 do table.sort(byt[t], by_continuer) end
            conts[res], cnt_by[res] = byt, cnt
        end
    end

    -- Per-tier prefix counts over `order` (for totals and paging)
    local pref = c3.pref
    for t = 1, 3 do pref[t][0] = 0 end
    for k, ch in ipairs(order) do
        local byt, cnt = conts[ch.result], cnt_by[ch.result]
        for t = 1, 3 do
            local n = #byt[t]
            if ch.final then
                n = 0   -- Light II / Darkness II can't be continued
            elseif not self_sc then
                n = n - (cnt[t][ch.a.index] or 0)
                if ch.b.index ~= ch.a.index then n = n - (cnt[t][ch.b.index] or 0) end
            end
            pref[t][k] = pref[t][k - 1] + n
        end
    end
    local total = 0
    for t = 1, 3 do
        c3.count[t] = pref[t][#order]
        total = total + c3.count[t]
    end
    c3.total = total

    -- Mark cache as valid
    autochain.cache_valid = true
end

-- The i-th 3-step chain (1-based) of tier t, in display order, as a row
-- with the same fields display_chain_3 has always used. Built on first
-- access and memoized until the next rebuild, so only rows that are
-- actually shown (one page of 100) are ever created.
local function chain3_at(t, i)
    local c3 = autochain.c3
    local memo = c3.rows[t]
    local row = memo and memo[i]
    if row then return row end
    local pref, order = c3.pref[t], c3.order
    local n = #order
    if not pref or n == 0 or i < 1 or i > (pref[n] or 0) then return nil end

    -- smallest k with pref[k] >= i
    local lo, hi = 1, n
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if pref[mid] >= i then hi = mid else lo = mid + 1 end
    end
    local ch = order[lo]
    local j = i - pref[lo - 1]
    for _, e in ipairs(c3.conts[ch.result][t]) do
        if c3.self_sc or (e.c.index ~= ch.a.index and e.c.index ~= ch.b.index) then
            j = j - 1
            if j == 0 then
                row = {
                    a=ch.a, b=ch.b, c=e.c,
                    ws1=ch.ws1, ws2=ch.ws2, ws3=e.ws3,
                    result2=ch.result, tier2=ch.tier,
                    result3=e.result3, tier3=e.tier3, final3=e.final3,
                }
                memo[i] = row
                return row
            end
        end
    end
    return nil
end

-- =========================
-- PREVIEW ALLIANCE (18)
-- =========================
local preview_party = {
    {index=0,  name="Alice", job="SAM", sub="WAR", level=75},
    {index=1,  name="Bob",   job="WAR", sub="NIN", level=75},
    {index=2,  name="Cid",   job="DRK", sub="SAM", level=75},
    {index=3,  name="Rena",  job="RDM", sub="WHM", level=75},
    {index=4,  name="Kain",  job="DRG", sub="SAM", level=75},
    {index=5,  name="Lock",  job="THF", sub="NIN", level=75},

    {index=6,  name="Mina",  job="MNK", sub="WAR", level=75},
    {index=7,  name="Tara",  job="PLD", sub="WAR", level=75},
    {index=8,  name="Galen", job="BLU", sub="NIN", level=75},
    {index=9,  name="Serin", job="BRD", sub="WHM", level=75},
    {index=10, name="Faye",  job="BST", sub="WHM", level=75},
    {index=11, name="Orin",  job="SMN", sub="WHM", level=75},

    {index=12, name="Nash",  job="RNG", sub="NIN", level=75},
    {index=13, name="Vera",  job="COR", sub="NIN", level=75},
    {index=14, name="Iris",  job="WHM", sub="BLM", level=75},
    {index=15, name="Zane",  job="BLM", sub="WHM", level=75},
    {index=16, name="Quinn", job="WAR", sub="SAM", level=75},
    {index=17, name="Roth",  job="SAM", sub="RNG", level=75},
}

-- Initialize preview party weapons
for _, m in ipairs(preview_party) do
    local key = m.name .. m.index
    selected_weapons[key] = default_weapon[m.job]
end

local function randomize_preview()
    for _, m in ipairs(preview_party) do
        local job = all_jobs[math.random(1, #all_jobs)]
        m.job = job
        local sub
        repeat sub = all_jobs[math.random(1, #all_jobs)] until sub ~= job
        m.sub = sub
        m.level = math.random(1, 75)
        selected_weapons[m.name .. m.index] = default_weapon[job]
    end
end

-- The live member list is rebuilt at most every MEMBERS_TTL seconds, or
-- right away after a party/zone/job packet (members_dirty, set in
-- M.packet_in), instead of on every call (each Renkei tab asked for it
-- once or twice per frame). Preview mode is returned directly as before.
local MEMBERS_TTL   = 0.5
local members_cache = nil
local members_at    = -1
local members_dirty = true

local get_members_live

local function get_members()
    if cfg.preview then
        return preview_party
    end
    local now = os.clock()
    if members_cache and not members_dirty and (now - members_at) < MEMBERS_TTL then
        return members_cache
    end
    members_cache = get_members_live()
    members_at    = now
    members_dirty = false
    return members_cache
end

get_members_live = function()
    local party = AshitaCore:GetMemoryManager():GetParty()
    if not party then return {} end

    -- Local player is always index 0; use their zone as the reference zone.
    local local_zone = party:GetMemberZone(0)

    local members = {}
    for i = 0, 17 do
        -- Check if member is active/present
        local is_active = party:GetMemberIsActive(i)
        if is_active == 1 then
            local name = (party:GetMemberName(i) or ''):gsub('\0','')
            local job  = party:GetMemberMainJob(i) or 0
            local level = party:GetMemberMainJobLevel(i) or 75
            local okS, subid = pcall(party.GetMemberSubJob, party, i)
            local sub_str = (okS and subid and subid > 0) and job_short(subid) or nil
            
            -- Double check name is valid
            if name ~= '' and name ~= nil then
                local job_str = job_short(job)
                local key = name .. i
                local member_zone = party:GetMemberZone(i)
                local in_same_zone = (member_zone == local_zone)

                if in_same_zone then
                    -- Live data is good — update the cache and use it.
                    party_cache[key] = {
                        index = i,
                        name  = name,
                        job   = job_str,
                        sub   = sub_str,
                        level = level,
                    }

                    -- Initialize weapon if not already set
                    if not selected_weapons[key] then
                        selected_weapons[key] = default_weapon[job_str]
                    end

                    table.insert(members, {
                        index = i,
                        name  = name,
                        job   = job_str,
                        sub   = sub_str,
                        level = level,
                    })
                else
                    -- Member is zoning / in a different zone.
                    -- Fall back to whatever we last saw from them.
                    local cached = party_cache[key]
                    if cached then
                        -- Ensure weapon slot still exists for them
                        if not selected_weapons[key] then
                            selected_weapons[key] = default_weapon[cached.job]
                        end
                        table.insert(members, {
                            index = cached.index,
                            name  = cached.name,
                            job   = cached.job,
                            sub   = cached.sub,
                            level = cached.level,
                        })
                    end
                    -- If there is no cache entry yet (never saw them in-zone),
                    -- we skip them rather than showing garbage data.
                end
            end
        end
    end
    return members
end

-- =========================
-- UI HELPERS
-- =========================
-- (draw_colored_text / get_tier_color are defined once, above display_chain_2)

local function sort_keys(t)
    local keys = {}
    for k,_ in pairs(t or {}) do table.insert(keys, k) end
    table.sort(keys)
    return keys
end

-- Weapon skill names of a list in alphabetical order (Chains tab dropdowns).
local function sort_ws_names(ws_list)
    local names = {}
    for ws_name in pairs(ws_list or {}) do names[#names + 1] = ws_name end
    table.sort(names)
    return names
end

local function clamp_indices(list)
    if #list < 1 then return end
    if chain_ui.initiator_index < 1 then chain_ui.initiator_index = 1 end
    if chain_ui.initiator_index > #list then chain_ui.initiator_index = #list end
    if chain_ui.closer_index < 1 then chain_ui.closer_index = 1 end
    if chain_ui.closer_index > #list then chain_ui.closer_index = #list end
    if chain_ui.third_index < 1 then chain_ui.third_index = 1 end
    if chain_ui.third_index > #list then chain_ui.third_index = #list end
end

local function reset_chain_selections()
    chain_ui.initiator_index = 1
    chain_ui.closer_index = 2
    chain_ui.third_index = 1
    chain_ui.initiator_ws = nil
    chain_ui.closer_ws = nil
    chain_ui.third_ws = nil
    chain_ui.opener_weapon_override = nil
    chain_ui.closer_weapon_override = nil
end

local function draw_target_dropdown(id_suffix)
    imgui.SetNextItemWidth(220)

    local current = chain_filters.target or "Any"
    if imgui.BeginCombo("##target_" .. id_suffix, current) then
        for _,opt in ipairs(target_options) do
            local sel = (opt == current)
            local picked = imgui.Selectable(opt, sel)
            burst_tooltip(opt)
            if picked then
                chain_filters.target = opt
                invalidate_autochain()
                -- Reset chain selections when target changes
                chain_ui.initiator_ws = nil
                chain_ui.closer_ws = nil
                chain_ui.third_ws = nil
                -- Reset player indices to force reload of filtered lists
                chain_ui.initiator_index = 1
                chain_ui.closer_index = 1
                chain_ui.third_index = 1
            end
        end
        imgui.EndCombo()
    end
end

-- =========================
-- WS DETECTION
-- =========================

local function apply_weapon_detection(key, weapon)
    if not weapon then return end
    local party = AshitaCore:GetMemoryManager():GetParty()
    if party then
        for i = 0, 17 do
            local mkey = (party:GetMemberName(i) or ''):gsub('\0','') .. i
            if mkey == key then
                local job = party:GetMemberMainJob(i)
                if job == 15 then
                    weapon = 'Blood Pact'
                else
                    local job_str = job_short(job)
                    local valid_weapons = job_weapons[job_str]
                    if valid_weapons then
                        local is_valid = false
                        for _, w in ipairs(valid_weapons) do
                            if w == weapon then is_valid = true; break end
                        end
                        if not is_valid then return end
                    end
                end
                break
            end
        end
    end
    if selected_weapons[key] ~= weapon then
        selected_weapons[key] = weapon
        invalidate_autochain()
    end
end

-- =========================
-- WEAPON MODEL DETECTION (read once, cached per party slot; weapon skills win)
--
-- The cache is a fixed table of the 18 party/alliance slots (0 = you,
-- 1-5 party, 6-17 alliance). Each entry records the slot occupant's server
-- id, so it is replaced the moment someone else takes that slot. Nothing
-- is ever stored per player or for anyone outside the party.
--
-- What a member is visibly holding (entity Main / Ranged look) is read
-- ONCE, when they are within render distance. A weapon skill seen from
-- them (0x028) always takes priority: it writes the slot as source 'ws'
-- and a model read never overrides that.
--
-- No timer. Reads are triggered by events:
--   * 0x00D (another player's entity update) arrives when a PC is within
--     render distance. If its server id is in an unsettled party slot, that
--     slot is marked and read on the next render frame. Anyone else is
--     ignored without storing anything.
--   * You get no 0x00D, so slot 0 is read after load, after zoning (0x00A)
--     and when your job info changes (0x01B / 0x061).
--   * 0x0DD / 0x0C8 (party updates) mark the slot list for a refresh on
--     the next frame: 18 server ids and jobs. A slot whose occupant left or
--     changed job is re-read on their next sighting.
--
-- Model -> weapon type comes from data/item_models.txt (itemId -> model,
-- slot mask) joined with data/items.lua (itemId -> weapon type) once; the
-- items table is released afterwards. Look values carry the slot in the
-- top bits (0x6000 main, 0x8000 ranged) and two items store that prefix
-- in their model id, so both are masked with 0x0FFF. A model counts only
-- when >= MODEL_MIN_SHARE of its items are one weapon type (items.lua
-- files some arrows as HandToHand).
-- =========================
local SLOT_MAX        = 17      -- slots 0..17
local MODEL_MIN_SHARE = 0.75
local RANGED_FIRST    = { Archery = true, Marksmanship = true }  -- default weapon is ranged (RNG, COR)
local RETRY_SECS      = 2.0     -- a member seen but not readable yet (entity still loading)

local model_types  = nil   -- { main = {[model]=type}, ranged = {[model]=type}, ok, err }

-- Fixed per-slot state, indices 0..17 only.
local slot_cache   = {}    -- { sid, job, type (string|false), source 'model'|'ws' } or nil
local slot_sid     = {}    -- current occupant's server id (0 = empty)
local slot_job     = {}    -- current occupant's job short name
local slot_pending = {}    -- read this slot on the next frame
local slot_retry   = {}    -- clock before which a failed read is not retried
local pending_n    = 0
local party_dirty  = true  -- refresh slot_sid / slot_job on the next frame

for i = 0, SLOT_MAX do
    slot_sid[i], slot_job[i], slot_pending[i], slot_retry[i] = 0, '', false, 0
end

local function mark_pending(i)
    if not slot_pending[i] then slot_pending[i] = true; pending_n = pending_n + 1 end
end
local function clear_pending(i)
    if slot_pending[i] then slot_pending[i] = false; pending_n = pending_n - 1 end
end
mark_pending(0)   -- read your own weapon once after load

local function build_model_types()
    -- Fast path: the table precomputed by tools/build_weapon_models.lua
    -- (~760 entries) instead of joining item_models.txt with items.lua
    -- in game. Falls back to the join below if the file is missing.
    local ok_pre, pre = pcall(require, 'data/weapon_models')
    if ok_pre and type(pre) == 'table' and type(pre.main) == 'table' and type(pre.ranged) == 'table' then
        package.loaded['data/weapon_models'] = nil   -- only model_types keeps it
        model_types = { main = pre.main, ranged = pre.ranged, ok = true, err = nil }
        return model_types
    end

    model_types = { main = {}, ranged = {}, ok = false, err = nil }
    local ok_items, item_types = pcall(require, 'data/items')
    if not ok_items or type(item_types) ~= 'table' then
        model_types.err = 'could not load data/items.lua'
        return model_types
    end
    local f = io.open(addon.path .. 'data/item_models.txt', 'r')
    if not f then
        model_types.err = 'could not open data/item_models.txt'
        return model_types
    end
    local counts = { main = {}, ranged = {} }
    local function add(tbl, model, wtype)
        if model == 0 then return end
        local c = tbl[model]
        if not c then c = {}; tbl[model] = c end
        c[wtype] = (c[wtype] or 0) + 1
    end
    for line in f:lines() do
        local iid, mid, slot = line:match('^(%d+)%s+(%d+)%s+(%d+)')
        if iid then
            local wtype = item_types[tonumber(iid)]
            if wtype then
                local model = bit.band(tonumber(mid), 0x0FFF)
                local mask  = tonumber(slot)
                if bit.band(mask, 1) ~= 0 then add(counts.main,   model, wtype) end
                if bit.band(mask, 4) ~= 0 then add(counts.ranged, model, wtype) end
            end
        end
    end
    f:close()
    for which, tbl in pairs(counts) do
        for model, c in pairs(tbl) do
            local best, best_n, total = nil, 0, 0
            for t, n in pairs(c) do
                total = total + n
                if n > best_n then best, best_n = t, n end
            end
            if best and best_n / total >= MODEL_MIN_SHARE then
                model_types[which][model] = best
            end
        end
    end
    -- Only the model table is kept; let the 4.4k-entry items table go.
    package.loaded['data/items'] = nil
    model_types.ok = true
    return model_types
end

-- Raw Main / Ranged look values for an entity index (0 when unreadable).
-- The IEntity getters are tried first, then the raw entity struct.
local function read_weapon_looks(ti)
    local main, ranged = 0, 0
    pcall(function()
        local ent = AshitaCore:GetMemoryManager():GetEntity()
        main   = ent:GetLookMain(ti)   or 0
        ranged = ent:GetLookRanged(ti) or 0
    end)
    if main == 0 and ranged == 0 then
        pcall(function()
            local e = GetEntity(ti)
            if e and e.Look then
                main   = e.Look.Main   or 0
                ranged = e.Look.Ranged or 0
            end
        end)
    end
    return main, ranged
end

-- Weapon type for a member from their masked models, or nil.
local function type_from_models(job_str, main_m, ranged_m)
    local mt = model_types or build_model_types()
    local main_t   = mt.main[main_m]
    local ranged_t = mt.ranged[ranged_m]
    if RANGED_FIRST[default_weapon[job_str] or ''] then
        return ranged_t or main_t
    end
    return main_t
end

-- Re-read the 18 slot occupants (server id + job). A slot now held by
-- someone else, or emptied, loses its cache entry.
local function refresh_slots(party)
    for i = 0, SLOT_MAX do
        local sid, job = 0, ''
        local oka, active = pcall(function() return party:GetMemberIsActive(i) end)
        if oka and active == 1 then
            local oks, v = pcall(function() return party:GetMemberServerId(i) end)
            if oks and v then sid = v end
            local okj, j = pcall(function() return party:GetMemberMainJob(i) end)
            if okj and j then job = job_short(j) end
        end
        slot_sid[i], slot_job[i] = sid, job
        local c = slot_cache[i]
        if c and c.sid ~= sid then
            slot_cache[i] = nil
        elseif c and c.job ~= job then
            -- Same person, new job: re-read now (their 0x00D may already
            -- have been checked against the old job in this batch).
            slot_retry[i] = 0
            mark_pending(i)
        end
    end
    party_dirty = false
end

-- Cached and still describing the current occupant and job.
local function slot_settled(i)
    local c = slot_cache[i]
    return c ~= nil and c.sid == slot_sid[i] and c.job == slot_job[i]
end

-- Read what slot i is holding. Returns true when done, false if the
-- entity is not readable yet.
local function read_slot(party, i)
    local name = (party:GetMemberName(i) or ''):gsub('\0', '')
    if name == '' then return false end
    local okt, ti = pcall(function() return party:GetMemberTargetIndex(i) end)
    if not okt or not ti or ti == 0 then return false end
    local main_raw, ranged_raw = read_weapon_looks(ti)
    local main_m   = bit.band(main_raw,   0x0FFF)
    local ranged_m = bit.band(ranged_raw, 0x0FFF)
    if main_m == 0 and ranged_m == 0 then return false end      -- not loaded yet

    local wtype = type_from_models(slot_job[i], main_m, ranged_m)
    slot_cache[i] = { sid = slot_sid[i], job = slot_job[i], type = wtype or false, source = 'model' }
    if wtype then apply_weapon_detection(name .. i, wtype) end
    return true
end

-- Called from render (and the config tab). Returns at once unless a slot
-- is marked or the party list needs a refresh; never scans on its own.
local function process_model_checks()
    if not cfg_host or not cfg.detect_by_model or cfg.preview then return end
    if pending_n == 0 and not party_dirty then return end
    local party = AshitaCore:GetMemoryManager():GetParty()
    if not party then return end
    if party_dirty then refresh_slots(party) end
    if pending_n == 0 then return end

    local now = os.clock()
    for i = 0, SLOT_MAX do
        if slot_pending[i] and now >= slot_retry[i] then
            if slot_sid[i] == 0 or slot_settled(i) or read_slot(party, i) then
                clear_pending(i)
            else
                -- Not readable yet. You (slot 0) retry shortly; others wait
                -- for their next 0x00D sighting.
                slot_retry[i] = now + RETRY_SECS
                if i ~= 0 then clear_pending(i) end
            end
        end
    end
end

-- Forget model reads (weapon-skill entries stay) so members are re-read
-- on their next sighting. Used when the setting is turned back on.
local function reset_model_cache()
    for i = 0, SLOT_MAX do
        local c = slot_cache[i]
        if c and c.source ~= 'ws' then slot_cache[i] = nil end
        slot_retry[i] = 0
    end
    party_dirty = true
    mark_pending(0)
end

function M.packet_in(e)
    -- Zone in/out: hard save (matches Codex flow)
    if e.id == 0x00A or e.id == 0x00B then
        if settings then
            save_soon()
            _settings_last_save = os.clock()
        end
        if e.id == 0x00A then party_dirty = true; members_dirty = true; slot_retry[0] = 0; mark_pending(0) end
        return
    end

    -- Weapon-model triggers (see WEAPON MODEL DETECTION). Cheap: one table
    -- lookup for anyone already settled; the read itself happens in render.
    if e.id == 0x00D then
        local ok, sid = pcall(struct.unpack, '<I', e.data, 0x04 + 1)
        if ok and sid and sid ~= 0 then
            for i = 1, SLOT_MAX do
                if slot_sid[i] == sid then
                    if not slot_settled(i) then mark_pending(i) end
                    break
                end
            end
        end
        return
    end
    if e.id == 0x0DD or e.id == 0x0C8 then
        party_dirty = true                          -- someone joined, left, zoned or changed job
        members_dirty = true
        return
    end
    if e.id == 0x01B or e.id == 0x061 then
        party_dirty = true; slot_retry[0] = 0; mark_pending(0)   -- your job info changed
        members_dirty = true
        return
    end

    if e.id == 0x28 and cfg.detect_by_ws then
        local action_type = ashita.bits.unpack_be(e.data_raw, 82, 4)
        if action_type == 3 then
            local actor_id = ashita.bits.unpack_be(e.data_raw, 40, 32)
            local action_id = ashita.bits.unpack_be(e.data_raw, 86, 32)
            local ws_id    = bit.band(action_id, 0xFFFF)
            -- Look up weapon type from ws_db by ability name
            local rm = AshitaCore:GetResourceManager()
            if rm then
                local ok, wsres = pcall(function() return rm:GetAbilityById(ws_id) end)
                if ok and wsres then
                    local ok2, wsname = pcall(function() return wsres.Name[1] end)
                    if ok2 and wsname then
                        for wtype, wskills in pairs(ws_db) do
                            if wskills[wsname] then
                                local party = AshitaCore:GetMemoryManager():GetParty()
                                if party then
                                    for i = 0, 17 do
                                        if party:GetMemberIsActive(i) == 1 and
                                           party:GetMemberServerId(i) == actor_id then
                                            local name = (party:GetMemberName(i) or ''):gsub('\0','')
                                            if name ~= '' then
                                                apply_weapon_detection(name .. i, wtype)
                                                -- Weapon skills are the primary source:
                                                -- cache it in the slot so a model read
                                                -- never overrides it.
                                                local wjob = job_short(party:GetMemberMainJob(i))
                                                slot_sid[i], slot_job[i] = actor_id, wjob
                                                slot_cache[i] = { sid = actor_id, job = wjob, type = wtype, source = 'ws' }
                                                clear_pending(i)
                                                -- If the observed WS is a relic-only WS,
                                                -- auto-tick "Has Relic" for this player so
                                                -- the chain builder will consider their
                                                -- relic WSes from here on.
                                                if relic_ws[wsname] then
                                                    local rkey = name .. i
                                                    if not member_has_relic[rkey] then
                                                        member_has_relic[rkey] = true
                                                        invalidate_autochain()
                                                    end
                                                end
                                            end
                                            break
                                        end
                                    end
                                end
                                break
                            end
                        end
                    end
                end
            end
        end
    end
end

function M.unload()
    if settings then settings.save() end
end

-- =========================
-- UI
-- =========================






-- =========================
-- in-game menu detection
-- =========================
local function in_game_menu_open()
    local mm = AshitaCore and AshitaCore:GetMemoryManager()
    if not mm then return false end
    local interface = mm:GetInterfaceControl()
    if not interface then return false end
    return interface:GetMenuOpen() ~= 0
end

-- =========================
-- Window body: preview buttons and the Party/Alliance, Chains, AutoChain
-- and Settings tabs. Drawn inside the Renkei window (M.render) and inside
-- the Renkei tab of the Codex config window (M.render_embedded).
-- =========================
-- AutoChain page controls on one line:
--   Showing 1-100 of N   [< Previous] [Next >]
-- Previous is greyed out on the first page, Next on the last page.
local function draw_pager(offsets, tier, total, id)
    local per_page = autochain.chains_per_page
    local offset   = offsets[tier] or 0
    local last     = math.min(offset + per_page, total)

    if imgui.AlignTextToFramePadding then imgui.AlignTextToFramePadding() end
    imgui.Text(string.format("Showing %d-%d of %d", offset + 1, last, total))

    imgui.SameLine(0, 12)
    local at_start = offset <= 0
    if at_start then imgui.BeginDisabled() end
    if imgui.Button("< Previous##" .. id) and not at_start then
        offsets[tier] = math.max(0, offset - per_page)
    end
    if at_start then imgui.EndDisabled() end

    imgui.SameLine(0, 6)
    local at_end = last >= total
    if at_end then imgui.BeginDisabled() end
    if imgui.Button("Next >##" .. id) and not at_end then
        offsets[tier] = offset + per_page
    end
    if at_end then imgui.EndDisabled() end
end

------------------------------------------------------------
-- CHAINS TAB MEMO
-- The Chains tab asks the same questions every frame: can this player
-- open the target, can this opener WS reach it, does any closer work with
-- it, can this player close it. Each is a nested search over every listed
-- member's moves, so answers are kept until something they read changes.
-- cmemo_sync(list) compares a signature of those inputs once per frame:
-- the filters used (target, Lv1/2/3, Self SC, Check level, Blue magic) and,
-- per listed member in order, key/job/sub/level/selected weapon/relic/
-- merits. Any change drops every cached answer. Answers match the old
-- inline loops exactly (same move lists, same tests).
------------------------------------------------------------
local cmemo = { sig = nil }
local _cm_parts = {}

local function cmemo_clear()
    cmemo.usable = {}      -- [member key][weapon#side] = { props, ... }
    cmemo.closer = {}      -- [mode][opener index][propsA] = bool
    cmemo.open   = {}      -- [member key] = bool (can open the target)
    cmemo.close  = {}      -- [member key][propsA] = bool (can close to the target)
end
cmemo_clear()

function cmemo.sync(list)
    local p, n, f = _cm_parts, 0, chain_filters
    n = n + 1; p[n] = tostring(f.target)
    n = n + 1; p[n] = (f.show_lv1 and '1' or '0') .. (f.show_lv2 and '1' or '0') .. (f.show_lv3 and '1' or '0')
                      .. (f.allow_self_sc and '1' or '0') .. (f.hide_unavailable_ws and '1' or '0')
                      .. (blu_closers_on() and '1' or '0')
    for _, m in ipairs(list) do
        local key = m.name .. m.index
        n = n + 1; p[n] = key
        n = n + 1; p[n] = m.job or ''
        n = n + 1; p[n] = m.sub or ''
        n = n + 1; p[n] = tostring(m.level)
        n = n + 1; p[n] = selected_weapons[key] or ''
        n = n + 1; p[n] = (member_has_relic[key] and 'R' or '') .. (member_merits[key] and 'M' or '')
    end
    for i = #p, n + 1, -1 do p[i] = nil end
    local sig = table.concat(p, '|')
    if sig ~= cmemo.sig then
        cmemo.sig = sig
        cmemo_clear()
    end
end

-- A member's usable moves for a weapon (props tables only), filtered the
-- same way as every Chains-tab loop: relic/job rules + level filter.
-- closing = true adds BLU closers (closer_moves); false = ws_db only.
local function cmemo_usable(m, weapon, closing)
    local mk = m.name .. m.index
    local per = cmemo.usable[mk]
    if not per then per = {}; cmemo.usable[mk] = per end
    local wk = (weapon or '') .. (closing and '#c' or '#o')
    local out = per[wk]
    if out then return out end
    out = {}
    local src = closing and closer_moves(m, weapon) or (ws_db[weapon] or _empty_moves)
    local bonus = member_skill_bonus(m)
    for name, props in pairs(src) do
        if is_relic_allowed(name, m) and ws_level_allowed(m.job, weapon, name, m.level, bonus) then
            out[#out + 1] = props
        end
    end
    per[wk] = out
    return out
end

-- Does any listed closer (not the opener unless Self SC) chain with propsA?
-- mode 'target': result must equal the target (old "can reach target").
-- mode 'any':    any result the tier + target filters allow (old
--                "any valid closers").
function cmemo.closer_exists(propsA, opener_index, list, mode)
    local byMode = cmemo.closer[mode]
    if not byMode then byMode = {}; cmemo.closer[mode] = byMode end
    local byOpener = byMode[opener_index]
    if not byOpener then byOpener = {}; byMode[opener_index] = byOpener end
    local hit = byOpener[propsA]
    if hit ~= nil then return hit end

    hit = false
    local target = chain_filters.target
    for _, c in ipairs(list) do
        if c.index ~= opener_index or chain_filters.allow_self_sc then
            local moves = cmemo_usable(c, selected_weapons[c.name .. c.index], true)
            for k = 1, #moves do
                local result, tier = resolve_best(propsA, moves[k])
                local ok
                if mode == 'target' then
                    ok = (result == target) and tier_allowed(tier)
                else
                    ok = result and tier_allowed(tier) and target_allowed(result)
                end
                if ok then hit = true; break end
            end
            if hit then break end
        end
    end
    byOpener[propsA] = hit
    return hit
end

-- Can player p open a chain that reaches the target (their detected weapon)?
function cmemo.can_open(p, list)
    local mk = p.name .. p.index
    local hit = cmemo.open[mk]
    if hit ~= nil then return hit end
    hit = false
    local moves = cmemo_usable(p, selected_weapons[mk], false)
    for k = 1, #moves do
        if cmemo.closer_exists(moves[k], p.index, list, 'target') then hit = true; break end
    end
    cmemo.open[mk] = hit
    return hit
end

-- Can player p close propsA into the target (their detected weapon)?
function cmemo.can_close(p, propsA)
    local mk = p.name .. p.index
    local per = cmemo.close[mk]
    if not per then per = {}; cmemo.close[mk] = per end
    local hit = per[propsA]
    if hit ~= nil then return hit end
    hit = false
    local target = chain_filters.target
    local moves = cmemo_usable(p, selected_weapons[mk], true)
    for k = 1, #moves do
        local result, tier = resolve_best(propsA, moves[k])
        if result == target and tier_allowed(tier) then hit = true; break end
    end
    per[propsA] = hit
    return hit
end

------------------------------------------------------------
-- draw_body row/panel wrappers, defined once instead of as six new
-- closures per frame. draw_body sets RKW.ui/ctx/pw/tbl_open at its start
-- (it runs once for the window and once for the config tab, never nested).
-- Panel/table ids are id..ctx / ctx..id, cached per ctx.
------------------------------------------------------------
local RKW = { ui = nil, ctx = 'win', pw = 0, tbl_open = false }
local _rkw_rows_ids, _rkw_sec_ids = {}, {}

function RKW.rows(id)
    local ctx = RKW.ctx
    local c = _rkw_rows_ids[ctx]
    if not c then c = {}; _rkw_rows_ids[ctx] = c end
    local full = c[id]
    if not full then full = id .. ctx; c[id] = full end
    RKW.tbl_open = RKW.ui.rows_begin(full)
end
function RKW.row(label, help)
    if RKW.tbl_open then RKW.ui.row(label, help) end
end
function RKW.rows_end()
    if RKW.tbl_open then imgui.EndTable(); RKW.tbl_open = false end
end
function RKW.sec(id, title)
    local ctx = RKW.ctx
    local c = _rkw_sec_ids[ctx]
    if not c then c = {}; _rkw_sec_ids[ctx] = c end
    local full = c[id]
    if not full then full = ctx .. id; c[id] = full end
    RKW.ui.section_begin(full, title, RKW.pw)
end
function RKW.sec_end()
    RKW.rows_end(); RKW.ui.section_end()
end
function RKW.combo_w(w)
    imgui.SetNextItemWidth(math.min(w, (imgui.GetContentRegionAvail())))
end

local function draw_body(ctx)
    -- Panel layout and tab colors come from Codex's UI kit (host.helpers.ui).
    local ui = helpers and helpers.ui
    if not ui then
        imgui.TextDisabled('Renkei needs Codex to draw its window.')
        return
    end
    ctx = ctx or 'win'   -- 'win' = own window, 'cfg' = config tab; keeps their layouts apart
    local pw = ui.panel_width()

    -- Row-table helpers that never skip logic: the chain code runs inside
    -- these rows, so rows are only decoration when a table is open.
    -- (Defined once in RKW; this call's ctx/pw/ui are set here.)
    RKW.ui, RKW.ctx, RKW.pw, RKW.tbl_open = ui, ctx, pw, false
    local rows, row, rows_end = RKW.rows, RKW.row, RKW.rows_end
    local sec, sec_end, combo_w = RKW.sec, RKW.sec_end, RKW.combo_w

    local bar = 'pc_tabs##' .. ctx
    if ui.tab_bar_begin(bar) then

        -- =========================
        -- TAB 1: PARTY / ALLIANCE
        -- =========================
        if ui.tab_item(bar, "Party/Alliance") then

            local members = get_members()
            
            -- Group members by party
            local party1 = {}  -- indices 0-5
            local party2 = {}  -- indices 6-11
            local party3 = {}  -- indices 12-17
            
            for _, m in ipairs(members) do
                if m.index >= 0 and m.index <= 5 then
                    table.insert(party1, m)
                elseif m.index >= 6 and m.index <= 11 then
                    table.insert(party2, m)
                elseif m.index >= 12 and m.index <= 17 then
                    table.insert(party3, m)
                end
            end
            
            -- Function to display a party group
            local function display_party_table(party_members, party_name)
                if #party_members == 0 then return end

                sec('ren_party_' .. party_name, party_name)
                
                if imgui.BeginTable("pc_roster_"..party_name, 7, 0, { pw - 2 * ui.PAD_X, 0 }) then
                    imgui.TableSetupColumn("Name", 0, 1)
                    imgui.TableSetupColumn("Merits", 0, 0.4)
                    imgui.TableSetupColumn("Has Relic", 0, 0.5)
                    imgui.TableSetupColumn("Job", 0, 0.5)
                    imgui.TableSetupColumn("Sub", 0, 0.5)
                    imgui.TableSetupColumn("Level", 0, 0.5)
                    imgui.TableSetupColumn("Weapon", 0, 1)

                    -- Custom centered header row
                    imgui.TableNextRow()
                    local headers = {"Name", "Merits", "Has Relic", "Job", "Sub", "Level", "Weapon"}
                    for i, header in ipairs(headers) do
                        imgui.TableSetColumnIndex(i-1)
                        local tw, _ = imgui.CalcTextSize(header)
                        local col_w = imgui.GetContentRegionAvail()
                        if col_w > tw then
                            imgui.SetCursorPosX(imgui.GetCursorPosX() + (col_w - tw) * 0.5)
                        end
                        imgui.TableHeader(header)
                    end

                    for _,m in ipairs(party_members) do
                        imgui.TableNextRow()

                        imgui.TableSetColumnIndex(0)
                        imgui.Text(m.name)

                        -- ----- Merit checkbox column -----
                        imgui.TableSetColumnIndex(1)
                        do
                            local mkey = m.name .. m.index
                            local merit_var = { member_merits[mkey] == true }
                            -- Center the checkbox in the column
                            local col_w = imgui.GetContentRegionAvail()
                            local cb_w  = imgui.GetFrameHeight()  -- checkbox is roughly square
                            if col_w > cb_w then
                                imgui.SetCursorPosX(imgui.GetCursorPosX() + (col_w - cb_w) * 0.5)
                            end
                            if imgui.Checkbox("##merit_"..mkey, merit_var) then
                                member_merits[mkey] = merit_var[1]
                                invalidate_autochain()
                            end
                        end

                        -- ----- Has Relic checkbox column (per-member) -----
                        imgui.TableSetColumnIndex(2)
                        do
                            local rkey = m.name .. m.index
                            local relic_var = { member_has_relic[rkey] == true }
                            -- Center the checkbox in the column
                            local col_w = imgui.GetContentRegionAvail()
                            local cb_w  = imgui.GetFrameHeight()
                            if col_w > cb_w then
                                imgui.SetCursorPosX(imgui.GetCursorPosX() + (col_w - cb_w) * 0.5)
                            end
                            if imgui.Checkbox("##relic_"..rkey, relic_var) then
                                member_has_relic[rkey] = relic_var[1]
                                -- Clear current chain selections that may have
                                -- referenced a relic WS for this member, since
                                -- flipping this changes the available WS pool.
                                chain_ui.initiator_ws = nil
                                chain_ui.closer_ws = nil
                                chain_ui.third_ws = nil
                                invalidate_autochain()
                            end
                        end

                        -- ----- Job column -----
                        imgui.TableSetColumnIndex(3)
                        if cfg.preview then
                            local current_job = m.job
                            local job_key = m.name .. m.index .. "_job"
                            imgui.SetNextItemWidth(-1)

                            if imgui.BeginCombo("##job_"..job_key, current_job) then
                                for _, job in ipairs(all_jobs) do
                                    local isSelected = (job == current_job)
                                    if imgui.Selectable(job, isSelected) then
                                        m.job = job
                                        if m.sub == job then m.sub = nil end
                                        local wep_key = m.name .. m.index
                                        selected_weapons[wep_key] = default_weapon[job]
                                        invalidate_autochain()
                                    end
                                end
                                imgui.EndCombo()
                            end
                        else
                            local txt = m.job
                            local tw, _ = imgui.CalcTextSize(txt)
                            local col_w = imgui.GetContentRegionAvail()
                            if col_w > tw then
                                imgui.SetCursorPosX(imgui.GetCursorPosX() + (col_w - tw) * 0.5)
                            end
                            imgui.Text(txt)
                        end

                        -- ----- Sub job column -----
                        imgui.TableSetColumnIndex(4)
                        if cfg.preview then
                            local sub_key = m.name .. m.index .. "_sub"
                            imgui.SetNextItemWidth(-1)
                            if imgui.BeginCombo("##sub_"..sub_key, m.sub or "--") then
                                if imgui.Selectable("--", m.sub == nil) then
                                    m.sub = nil
                                    invalidate_autochain()
                                end
                                for _, job in ipairs(all_jobs) do
                                    if job ~= m.job then
                                        if imgui.Selectable(job, job == m.sub) then
                                            m.sub = job
                                            invalidate_autochain()
                                        end
                                    end
                                end
                                imgui.EndCombo()
                            end
                        else
                            local txt = m.sub or "--"
                            local tw, _ = imgui.CalcTextSize(txt)
                            local col_w = imgui.GetContentRegionAvail()
                            if col_w > tw then
                                imgui.SetCursorPosX(imgui.GetCursorPosX() + (col_w - tw) * 0.5)
                            end
                            imgui.Text(txt)
                        end

                        -- ----- Level column -----
                        imgui.TableSetColumnIndex(5)
                        if cfg.preview then
                            local level_key = m.name .. m.index .. "_level"
                            local level_str = tostring(m.level)
                            local level_input = {level_str}
                            -- Center a fixed-width 36px InputText within the column
                            local LEVEL_W = 36
                            local col_w = imgui.GetContentRegionAvail()
                            if col_w > LEVEL_W then
                                imgui.SetCursorPosX(imgui.GetCursorPosX() + (col_w - LEVEL_W) * 0.5)
                            end
                            imgui.PushItemWidth(LEVEL_W)
                            if imgui.InputText("##level_"..level_key, level_input, 3) then
                                local new_level = tonumber(level_input[1])
                                if new_level and new_level >= 1 and new_level <= 75 then
                                    m.level = new_level
                                    invalidate_autochain()
                                end
                            end
                            imgui.PopItemWidth()
                        else
                            -- Read-only mode: center the text too
                            local txt = tostring(m.level)
                            local tw, _ = imgui.CalcTextSize(txt)
                            local col_w = imgui.GetContentRegionAvail()
                            if col_w > tw then
                                imgui.SetCursorPosX(imgui.GetCursorPosX() + (col_w - tw) * 0.5)
                            end
                            imgui.Text(txt)
                        end

                        -- ----- Weapon column -----
                        imgui.TableSetColumnIndex(6)
                        local weapons = job_weapons[m.job] or {}
                        local key = m.name .. m.index

                        if #weapons > 0 then
                            if not selected_weapons[key] then
                                selected_weapons[key] = default_weapon[m.job] or weapons[1]
                                invalidate_autochain()
                            end
                            local current = selected_weapons[key]
                            imgui.SetNextItemWidth(-1)

                            if imgui.BeginCombo("##weapon_"..key, current) then
                                for _, w in ipairs(weapons) do
                                    local isSelected = (current == w)
                                    if imgui.Selectable(w, isSelected) then
                                        selected_weapons[key] = w
                                        invalidate_autochain()
                                    end
                                end
                                imgui.EndCombo()
                            end
                        end
                    end

                    imgui.EndTable()
                end
                sec_end()
            end
            
            -- Display each party group
            display_party_table(party1, "Party 1")
            display_party_table(party2, "Party 2")
            display_party_table(party3, "Party 3")
            if #members == 0 then
                sec('ren_party_none', 'Party')
                ui.note('No party members found. Join a party, or turn on Preview party in the Settings tab.')
                sec_end()
            end

            imgui.EndTabItem()
        end

        -- =========================
        -- TAB 2: CHAINS (manual)
        -- =========================
        if ui.tab_item(bar, "Chains") then

            sec('ren_chains_target', 'Target')
            rows('##ren_rows_chains_target')
            row('Target Result', 'Only shows chains that can reach this skillchain. Any shows everything.')
            draw_target_dropdown("chains")
            row('Party Filter', 'Limits the player lists to one party of the alliance.')
            imgui.SetNextItemWidth(120)
            local current_party_f = chain_filters.party_filter or "All"
            if imgui.BeginCombo("##party_filter_chains", current_party_f) then
                for _, opt in ipairs(party_filter_options) do
                    local sel = (opt == current_party_f)
                    if imgui.Selectable(opt, sel) then
                        chain_filters.party_filter = opt
                        reset_chain_selections()
                        invalidate_autochain()
                    end
                end
                imgui.EndCombo()
            end
            sec_end()

            local members = get_members()

            local list = {}
            for _, m in ipairs(members) do
                local passes_mage_filter = not (chain_filters.hide_mages and mage_jobs[m.job])
                
                -- Apply party filter
                local passes_party_filter = true
                if chain_filters.party_filter == "Party 1" then
                    passes_party_filter = (m.index >= 0 and m.index <= 5)
                elseif chain_filters.party_filter == "Party 2" then
                    passes_party_filter = (m.index >= 6 and m.index <= 11)
                elseif chain_filters.party_filter == "Party 3" then
                    passes_party_filter = (m.index >= 12 and m.index <= 17)
                end
                
                if passes_mage_filter and passes_party_filter then
                    table.insert(list, m)
                end
            end

            if #list == 0 then
                sec('ren_chain_none', 'Chain')
                ui.note("No valid players (filters removed everyone).")
                sec_end()
                imgui.EndTabItem()
            else
                clamp_indices(list)
                cmemo.sync(list)

                -- Find first valid initiator for the current target
                -- (answers cached in cmemo until an input changes).
                local first_valid_init_index = nil
                for i, p in ipairs(list) do
                    if chain_filters.target == "Any" or cmemo.can_open(p, list) then
                        first_valid_init_index = i
                        break
                    end
                end

                -- Validate current initiator selection
                local init = list[chain_ui.initiator_index] or list[1]
                local current_init_valid = (chain_filters.target == "Any") or cmemo.can_open(init, list)
                
                -- Reset to first valid if current is invalid
                if not current_init_valid and first_valid_init_index then
                    chain_ui.initiator_index = first_valid_init_index
                    chain_ui.initiator_ws = nil
                    chain_ui.closer_ws = nil
                    chain_ui.third_ws = nil
                    init = list[first_valid_init_index]
                end
                
                -- Check if any chains are possible (we already computed this as first_valid_init_index)
                local any_chains_possible = (first_valid_init_index ~= nil)
                
                if not any_chains_possible then
                    sec('ren_chain_none', 'Chain')
                    imgui.TextColored(_K[5], "No Possible Skillchain")
                    ui.note("No players in the current party can create a chain that results in: " .. chain_filters.target)
                    sec_end()
                else

                local init = list[chain_ui.initiator_index] or list[1]
                sec('ren_opener', 'Opener')
                rows('##ren_rows_opener')
                row('Player', 'Who opens the chain. Only players who can reach the target result are listed.')
                combo_w(260)
                if imgui.BeginCombo("##init_player", init.name .. " (" .. init.job .. ")") then
                    for i, p in ipairs(list) do
                        -- Only players who can lead to the target result
                        -- ("Any" shows everyone).
                        local can_lead_to_target = (chain_filters.target == "Any") or cmemo.can_open(p, list)
                        
                        if can_lead_to_target then
                            if imgui.Selectable(p.name .. " (" .. p.job .. ")", i == chain_ui.initiator_index) then
                                chain_ui.initiator_index = i
                                chain_ui.opener_weapon_override = nil
                                chain_ui.initiator_ws = nil
                                chain_ui.closer_ws = nil
                                chain_ui.third_ws = nil
                            end
                        end
                    end
                    imgui.EndCombo()
                end

                local keyA = init.name .. init.index
                local weaponA = chain_ui.opener_weapon_override or selected_weapons[keyA] or "Blood Pact"
                local ws_listA = ws_db[weaponA] or {}

                -- Opener weapon override: dropdown + reset
                row('Weapon', "The opener's weapon type. Pick another to try it; Reset goes back to the detected one.")
                imgui.SetNextItemWidth(130)
                if imgui.BeginCombo('##opener_weapon', weaponA or '(none)') then
                    local opener_weapons = job_weapons[init.job] or chain_weapon_types
                    for _, wt in ipairs(opener_weapons) do
                        if imgui.Selectable(wt, wt == weaponA) then
                            chain_ui.opener_weapon_override = wt
                            chain_ui.initiator_ws = nil
                            chain_ui.closer_ws = nil
                            chain_ui.third_ws = nil
                            invalidate_autochain()
                        end
                    end
                    imgui.EndCombo()
                end
                imgui.SameLine()
                if imgui.SmallButton('Reset##opener_reset') then
                    chain_ui.opener_weapon_override = nil
                    chain_ui.initiator_ws = nil
                    chain_ui.closer_ws = nil
                    chain_ui.third_ws = nil
                    invalidate_autochain()
                end

                row('Weapon Skill', 'The opening weapon skill, in alphabetical order. Only ones that can reach the target result are listed.')
                combo_w(260)
                local labelA = chain_ui.initiator_ws or "Select WS"
                if imgui.BeginCombo("##init_ws", labelA) then
                    local keysA = sort_ws_names(ws_listA)
                    for _, ws_name in ipairs(keysA) do
                        if is_relic_allowed(ws_name, init) and ws_level_allowed(init.job, weaponA, ws_name, init.level, member_skill_bonus(init)) then
                            -- Check if this WS can lead to the target result
                            local can_lead_to_target = (chain_filters.target == "Any")
                                or cmemo.closer_exists(ws_listA[ws_name], init.index, list, 'target')
                            
                            if can_lead_to_target then
                                if imgui.Selectable(ws_name, ws_name == chain_ui.initiator_ws) then
                                    chain_ui.initiator_ws = ws_name
                                    chain_ui.closer_ws = nil
                                    chain_ui.third_ws = nil
                                end
                            end
                        end
                    end
                    imgui.EndCombo()
                end
                
                rows_end()

                -- Check if any closers can make the target with the selected initiator WS
                local any_valid_closers = false
                if chain_ui.initiator_ws then
                    local propsA = ws_listA[chain_ui.initiator_ws]
                    if propsA then
                        any_valid_closers = cmemo.closer_exists(propsA, init.index, list, 'any')
                    end
                end
                
                -- Show "No Possible Skillchain" if initiator WS is selected but no valid closers exist
                if chain_ui.initiator_ws and not any_valid_closers then
                    imgui.Spacing()
                    imgui.TextColored(_K[5], "No Possible Skillchain")
                    imgui.Text("No players can make: " .. chain_filters.target)
                    imgui.Text("with " .. chain_ui.initiator_ws)
                end
                sec_end()

                -- Only show closer selection if there are valid closers
                if not chain_ui.initiator_ws or any_valid_closers then

                local close = list[chain_ui.closer_index] or list[1]
                sec('ren_closer', 'Closer')
                rows('##ren_rows_closer')
                row('Player', 'Who closes the chain. Only players who can make the target result with the opener are listed.')
                combo_w(260)
                if imgui.BeginCombo("##close_player", close.name .. " (" .. close.job .. ")") then
                    for i, p in ipairs(list) do
                        -- Skip if same player as opener (unless self SC allowed)
                        if p.index == init.index and not chain_filters.allow_self_sc then
                            goto continue_closer_player
                        end
                        
                        -- Check if this player can make the target result with the initiator
                        -- ("Any" or no opener WS yet shows everyone).
                        local can_make_target = false
                        if chain_filters.target == "Any" or not chain_ui.initiator_ws then
                            can_make_target = true
                        else
                            local propsA = ws_listA[chain_ui.initiator_ws]
                            can_make_target = propsA ~= nil and cmemo.can_close(p, propsA)
                        end
                        
                        if can_make_target then
                            if imgui.Selectable(p.name .. " (" .. p.job .. ")", i == chain_ui.closer_index) then
                                chain_ui.closer_index = i
                                chain_ui.closer_weapon_override = nil
                                chain_ui.closer_ws = nil
                                chain_ui.third_ws = nil
                            end
                        end
                        
                        ::continue_closer_player::
                    end
                    imgui.EndCombo()
                end

                local keyB = close.name .. close.index
                local weaponB = chain_ui.closer_weapon_override or selected_weapons[keyB] or "Blood Pact"
                local ws_listB = closer_moves(close, weaponB)

                -- Closer weapon type override dropdown
                row('Weapon', "The closer's weapon type. Pick another to try it; Reset goes back to the detected one.")
                imgui.SetNextItemWidth(130)
                local cwLabel = weaponB or '(none)'
                if imgui.BeginCombo('##closer_weapon', cwLabel) then
                    local closer_weapons = job_weapons[close.job] or chain_weapon_types
                    for _, wt in ipairs(closer_weapons) do
                        local sel = (wt == weaponB)
                        if imgui.Selectable(wt, sel) then
                            chain_ui.closer_weapon_override = wt
                            chain_ui.closer_ws = nil
                            chain_ui.third_ws = nil
                            invalidate_autochain()
                        end
                    end
                    imgui.EndCombo()
                end
                imgui.SameLine()
                if imgui.SmallButton('Reset##closer_reset') then
                    chain_ui.closer_weapon_override = nil
                    chain_ui.closer_ws = nil
                    chain_ui.third_ws = nil
                    invalidate_autochain()
                end


                local filteredB = {}
                if chain_ui.initiator_ws and ws_listA[chain_ui.initiator_ws] then
                    local propsA = ws_listA[chain_ui.initiator_ws]
                    for wsB, propsB in pairs(ws_listB) do
                        if is_relic_allowed(wsB, close) and ws_level_allowed(close.job, weaponB, wsB, close.level, member_skill_bonus(close)) then
                            local result, tier, fin = resolve_best(propsA, propsB)
                            if result and tier_allowed(tier) and target_allowed(result) then
                                table.insert(filteredB, { ws=wsB, result=result, tier=tier, final=fin })
                            end
                        end
                    end
                    table.sort(filteredB, function(x,y) return x.ws < y.ws end)
                else
                    for wsB,_ in pairs(ws_listB) do
                        if is_relic_allowed(wsB, close) and ws_level_allowed(close.job, weaponB, wsB, close.level, member_skill_bonus(close)) then
                            table.insert(filteredB, { ws=wsB, result=nil, tier=0 })
                        end
                    end
                    table.sort(filteredB, function(x,y) return x.ws < y.ws end)
                end

                row('Weapon Skill', 'The closing weapon skill, in alphabetical order. For a BLU, physical blue magic is listed too (lavender); it needs Chain Affinity and can only close, never open.')
                combo_w(260)
                local labelB = chain_ui.closer_ws or "Select WS"
                if imgui.BeginCombo("##close_ws", labelB) then
                    for _, item in ipairs(filteredB) do
                        local ws_name = item.ws
                        local isSel = (ws_name == chain_ui.closer_ws)
                        local is_spell = is_blu_spell(ws_name)

                        if is_spell then imgui.PushStyleColor(ImGuiCol_Text, BLU_SPELL_COLOR) end
                        if imgui.Selectable(ws_name, isSel) then
                            chain_ui.closer_ws = ws_name
                            chain_ui.third_ws = nil
                        end
                        if is_spell then
                            imgui.PopStyleColor(1)
                            ui.tip('Blue magic. Use Chain Affinity first.')
                        end

                        if item.tier > 0 and item.result then
                            imgui.SameLine(130)
                            imgui.TextColored(_K[4], "|")
                            imgui.SameLine()
                            draw_colored_text(("Lv%d: %s"):format(item.tier, sc_label(item.result, item.final)), item.tier)
                            burst_tooltip(item.result)
                        end
                    end
                    imgui.EndCombo()
                end
                
                rows_end()

                -- Show message if no valid weaponskills for closer
                if chain_ui.initiator_ws and #filteredB == 0 then
                    imgui.Spacing()
                    imgui.TextColored(_K[5], "No weaponskills available for " .. close.name)
                    imgui.Text("This player cannot make: " .. chain_filters.target)
                    imgui.Text("with " .. chain_ui.initiator_ws)
                end
                sec_end()

                -- Validate that the selected initiator WS is still valid for the
                -- current initiator player's weapon (weapon detection may have changed it).
                if chain_ui.initiator_ws and not ws_listA[chain_ui.initiator_ws] then
                    chain_ui.initiator_ws = nil
                    chain_ui.closer_ws = nil
                    chain_ui.third_ws = nil
                end

                -- Validate that the selected closer WS is still in the filtered list.
                -- If the closer player's weapon changed (e.g. via detection), the
                -- previously selected WS may no longer be the best or even valid choice.
                if chain_ui.closer_ws then
                    local still_valid = false
                    for _, item in ipairs(filteredB) do
                        if item.ws == chain_ui.closer_ws then
                            still_valid = true
                            break
                        end
                    end
                    if not still_valid then
                        chain_ui.closer_ws = nil
                        chain_ui.third_ws = nil
                    end
                end

                local step2_result, step2_tier, step2_final = nil, 0, false
                sec('ren_result', 'Result')
                if chain_ui.initiator_ws and chain_ui.closer_ws then
                    local propsA = ws_listA[chain_ui.initiator_ws]
                    local propsB = ws_listB[chain_ui.closer_ws]
                    step2_result, step2_tier, step2_final = resolve_best(propsA, propsB)

                    if step2_result and tier_allowed(step2_tier) and target_allowed(step2_result) then
                        imgui.Text("Result: ")
                        imgui.SameLine()
                        draw_colored_text(string.format("%s (Lv%d)", sc_label(step2_result, step2_final), step2_tier), step2_tier)
                        burst_tooltip(step2_result)
                        imgui.SameLine()
                        if imgui.SmallButton("Post##post2") then
                            post_chain_to_party({
                                { name = init.name,  job = init.job,  ws = chain_ui.initiator_ws },
                                { name = close.name, job = close.job, ws = chain_ui.closer_ws   },
                            }, step2_result)
                        end
                        imgui.Spacing()
                    end

                    imgui.Text("Step 2 Chain:")
                    imgui.Spacing()
                    imgui.Indent(10)
                    imgui.Text(string.format("%s (%s)", init.name, init.job))
                    imgui.SameLine()
                    imgui.TextColored({0.7, 0.7, 0.7, 1.0}, "-->")
                    imgui.SameLine()
                    imgui.TextColored(get_tier_color(step2_tier), chain_ui.initiator_ws)
                    imgui.Spacing()
                    imgui.Text(string.format("%s (%s)", close.name, close.job))
                    imgui.SameLine()
                    imgui.TextColored({0.7, 0.7, 0.7, 1.0}, "-->")
                    imgui.SameLine()
                    draw_move_name(chain_ui.closer_ws, get_tier_color(step2_tier))
                    imgui.Unindent(10)
                    imgui.Spacing()

                    if not (step2_result and tier_allowed(step2_tier) and target_allowed(step2_result)) then
                        imgui.TextColored(_K[6], "No Skillchain (Or Filtered Out)")
                        step2_result = nil
                    end
                else
                    imgui.TextDisabled("Select an Opener WS and a Closer WS to see Step 2.")
                end
                sec_end()

                if step2_result and step2_final then
                    sec('ren_third', 'Continuer (Optional Step 3)')
                    ui.note(sc_label(step2_result, true) .. " can't be continued: no skillchain can follow it.")
                    sec_end()
                elseif step2_result then
                    sec('ren_third', 'Continuer (Optional Step 3)')
                    rows('##ren_rows_third')
                    row('Player', 'Who continues the chain with a third weapon skill.')

                    local third = list[chain_ui.third_index] or list[1]
                    combo_w(260)
                    if imgui.BeginCombo("##third_player", third.name .. " (" .. third.job .. ")") then
                        for i, p in ipairs(list) do
                            -- Skip if this is the opener or closer (unless self SC allowed)
                            if not chain_filters.allow_self_sc and (p.index == init.index or p.index == close.index) then
                                goto continue_third_player
                            end
                            
                            if imgui.Selectable(p.name .. " (" .. p.job .. ")", i == chain_ui.third_index) then
                                chain_ui.third_index = i
                                chain_ui.third_ws = nil
                            end
                            
                            ::continue_third_player::
                        end
                        imgui.EndCombo()
                    end

                    local keyC = third.name .. third.index
                    local weaponC = selected_weapons[keyC]
                    local ws_listC = closer_moves(third, weaponC)

                    local filteredC = {}
                    for wsC, propsC in pairs(ws_listC) do
                        if is_relic_allowed(wsC, third) and ws_level_allowed(third.job, weaponC, wsC, third.level, member_skill_bonus(third)) then
                            local r3, t3, fin3 = resolve_from_resonance(step2_result, propsC)
                            if r3 and tier_allowed(t3) then
                                table.insert(filteredC, { ws=wsC, result=r3, tier=t3, final=fin3 })
                            end
                        end
                    end
                    table.sort(filteredC, function(x,y) return x.ws < y.ws end)

                    row('Weapon Skill', 'The third weapon skill, in alphabetical order. For a BLU, physical blue magic is listed too (lavender); it needs Chain Affinity.')
                    combo_w(260)
                    local labelC = chain_ui.third_ws or "Select WS"
                    if imgui.BeginCombo("##third_ws", labelC) then
                        for _, item in ipairs(filteredC) do
                            local ws_name = item.ws
                            local isSel = (ws_name == chain_ui.third_ws)
                            local is_spell = is_blu_spell(ws_name)

                            if is_spell then imgui.PushStyleColor(ImGuiCol_Text, BLU_SPELL_COLOR) end
                            if imgui.Selectable(ws_name, isSel) then
                                chain_ui.third_ws = ws_name
                            end
                            if is_spell then
                                imgui.PopStyleColor(1)
                                ui.tip('Blue magic. Use Chain Affinity first.')
                            end

                            imgui.SameLine(130)
                            imgui.TextColored(_K[4], "|")
                            imgui.SameLine()
                            draw_colored_text(("Lv%d: %s"):format(item.tier, sc_label(item.result, item.final)), item.tier)
                            burst_tooltip(item.result)
                        end
                        imgui.EndCombo()
                    end

                    rows_end()

                    if chain_ui.third_ws then
                        local propsC = ws_listC[chain_ui.third_ws]
                        local step3_result, step3_tier, step3_final = resolve_from_resonance(step2_result, propsC)

                        imgui.Spacing()
                        
                        if step3_result and tier_allowed(step3_tier) then
                            imgui.Text("Final Result: ")
                            imgui.SameLine()
                            draw_colored_text(string.format("%s (Lv%d)", sc_label(step3_result, step3_final), step3_tier), step3_tier)
                            burst_tooltip(step3_result)
                            imgui.SameLine()
                            if imgui.SmallButton("Post##post3") then
                                post_chain_to_party({
                                    { name = init.name,  job = init.job,  ws = chain_ui.initiator_ws },
                                    { name = close.name, job = close.job, ws = chain_ui.closer_ws, sc = step2_result },
                                    { name = third.name, job = third.job, ws = chain_ui.third_ws    },
                                }, step3_result)
                            end
                            imgui.Spacing()
                        end
                        
                        imgui.Text("Step 3 Chain:")
                        imgui.Spacing()
                        imgui.Indent(10)
                        imgui.Text(string.format("%s (%s)", third.name, third.job))
                        imgui.SameLine()
                        imgui.TextColored({0.7, 0.7, 0.7, 1.0}, "-->")
                        imgui.SameLine()
                        draw_move_name(chain_ui.third_ws, get_tier_color(step3_tier))
                        imgui.Unindent(10)
                        imgui.Spacing()
                        
                        if not (step3_result and tier_allowed(step3_tier)) then
                            imgui.TextColored(_K[6], "No Skillchain")
                        end
                    end
                    sec_end()
                end
                
                end  -- Close the any_valid_closers conditional block

                end  -- Close the else block for any_chains_possible

                imgui.EndTabItem()
            end
        end

        -- =========================
        -- TAB 3: AUTOCHAIN
        -- =========================
        if ui.tab_item(bar, "AutoChain") then

            sec('ren_autochain_target', 'Target')
            rows('##ren_rows_autochain_target')
            row('Target Result', 'Only shows chains that can reach this skillchain. Any shows everything.')
            draw_target_dropdown("autochain")
            row('Party Filter', 'Which parties of the alliance AutoChain uses. Tick any combination. Separate from the Chains tab filter.')
            local any_party = false
            for i = 1, 3 do
                if i > 1 then imgui.SameLine(0, 14) end
                local v = { ac_party_on(i) }
                if imgui.Checkbox(('Party %d##ren_ac_party%d'):format(i, i), v) then
                    ac_parties()[i] = v[1]
                    invalidate_autochain()
                end
                if v[1] then any_party = true end
            end
            if not any_party then ui.side('none ticked', ui.UI.warn) end
            sec_end()

            -- Per-member checkboxes scoped to the current party filter
            do
                local ac_members = get_members()
                -- Bucket members into parties 1/2/3 (only the ticked parties)
                local parties = { {}, {}, {} }
                for _, m in ipairs(ac_members) do
                    local pidx = party_of(m.index)
                    if pidx and ac_party_on(pidx) then
                        table.insert(parties[pidx], m)
                    end
                end

                -- Only include non-empty parties as columns
                local active = {}
                for i = 1, 3 do
                    if #parties[i] > 0 then
                        table.insert(active, { label = "Party " .. i, members = parties[i] })
                    end
                end

                if #active > 0 then
                    sec('ren_ac_members', 'Include Members')
                    local changed = false
                    local cols = #active
                    if imgui.BeginTable("##acmember_filter", cols, 0, { pw - 2 * ui.PAD_X, 0 }) then
                        -- Equal-width columns
                        for c = 1, cols do
                            imgui.TableSetupColumn("", 0, 1)
                        end

                        -- Bold left-aligned party-name headers
                        -- (TableHeader provides the tint/background; draw-list
                        --  overlay at +1px X fakes a bolder stroke on top)
                        imgui.TableNextRow()
                        local _hdl  = imgui.GetWindowDrawList()
                        local _hfn  = imgui.GetFont()
                        local _hbf  = imgui.GetTextLineHeight()
                        local _hcol = imgui.GetColorU32(_K[7])
                        for c, ap in ipairs(active) do
                            imgui.TableSetColumnIndex(c - 1)
                            local tx, ty = imgui.GetCursorScreenPos()
                            imgui.TableHeader(ap.label)
                            _hdl:AddText(_hfn, _hbf, { tx + 1, ty }, _hcol, ap.label)
                        end

                        -- Render row-by-row using the longest party as row count
                        local max_rows = 0
                        for _, ap in ipairs(active) do
                            if #ap.members > max_rows then max_rows = #ap.members end
                        end

                        for r = 1, max_rows do
                            imgui.TableNextRow()
                            for c, ap in ipairs(active) do
                                imgui.TableSetColumnIndex(c - 1)
                                local m = ap.members[r]
                                if m then
                                    local key = m.name .. m.index
                                    local included = not chain_filters.excluded_members[key]
                                    local chk = { included }
                                    if imgui.Checkbox(string.format("%s (%s)##acmember_%s", m.name, m.job, key), chk) then
                                        if chk[1] then
                                            chain_filters.excluded_members[key] = nil
                                        else
                                            chain_filters.excluded_members[key] = true
                                        end
                                        changed = true
                                    end
                                end
                            end
                        end

                        imgui.EndTable()
                    end
                    sec_end()
                    if changed then
                        -- Replace table reference so dirty check fires
                        local new_excl = {}
                        for k, v in pairs(chain_filters.excluded_members) do
                            new_excl[k] = v
                        end
                        chain_filters.excluded_members = new_excl
                        invalidate_autochain()
                    end
                end
            end

            local members = get_members()

            -- Check if we need to rebuild chains
            local need_rebuild = false
            
            -- Check if cache is invalid
            if not autochain.cache_valid then
                need_rebuild = true
            end
            
            -- Check if member count changed
            if autochain.last_scan_members ~= #members then
                need_rebuild = true
            end

            -- Check if anyone's job, sub job or level changed
            do
                local parts = {}
                for _, m in ipairs(members) do
                    parts[#parts + 1] = string.format('%s%d:%s/%s:%s', m.name or '', m.index or 0,
                        m.job or '', m.sub or '', tostring(m.level or ''))
                end
                local sig = table.concat(parts, '|')
                if autochain.last_comp_sig ~= sig then
                    autochain.last_comp_sig = sig
                    need_rebuild = true
                end
            end
            
            -- Check if filters changed
            if autochain.last_filter_state then
                if autochain.last_filter_state.hide_mages ~= chain_filters.hide_mages or
                   autochain.last_filter_state.show_lv1 ~= chain_filters.show_lv1 or
                   autochain.last_filter_state.show_lv2 ~= chain_filters.show_lv2 or
                   autochain.last_filter_state.show_lv3 ~= chain_filters.show_lv3 or
                   autochain.last_filter_state.hide_unavailable_ws ~= chain_filters.hide_unavailable_ws or
                   autochain.last_filter_state.blu_closers ~= blu_closers_on() or
                   autochain.last_filter_state.target ~= chain_filters.target or
                   autochain.last_filter_state.ac_parties ~= ac_parties_sig() or
                   autochain.last_filter_state.excluded_members ~= chain_filters.excluded_members then
                    need_rebuild = true
                end
            else
                need_rebuild = true
            end
            
            -- Only rebuild if needed
            if need_rebuild then
                build_all_chains(members)
            end

            -- Display 2-step chains (panel; the lists sit in a one-column
            -- block so headers and separators stop at the panel edge)
            sec('ren_ac2', string.format('2-step chains (%d)', #autochain.all_chains_2))
            local blk2 = ui.block_begin('##ren_ac2_blk' .. ctx)
            if #autochain.all_chains_2 > 0 then
                
                -- Use cached grouped chains
                local chains_by_tier = autochain.chains_by_tier_2
                
                -- Display Lv3 chains (default collapsed)
                if #chains_by_tier[3] > 0 then
                    if imgui.CollapsingHeader(string.format("Level 3 Chains (%d)", #chains_by_tier[3])) then
                        local offset = autochain.display_offset_2[3]
                        local total = #chains_by_tier[3]
                        local per_page = autochain.chains_per_page
                        local start_idx = offset + 1
                        local end_idx = math.min(offset + per_page, total)
                        
                        -- Pagination controls at top
                        if total > per_page then
                            draw_pager(autochain.display_offset_2, 3, total, "2step_lv3")
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                        
                        -- Display chains for current page
                        for i = start_idx, end_idx do
                            display_chain_2(chains_by_tier[3][i])
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                    end
                end
                
                -- Display Lv2 chains (default closed)
                if #chains_by_tier[2] > 0 then
                    if imgui.CollapsingHeader(string.format("Level 2 Chains (%d)", #chains_by_tier[2])) then
                        local offset = autochain.display_offset_2[2]
                        local total = #chains_by_tier[2]
                        local per_page = autochain.chains_per_page
                        local start_idx = offset + 1
                        local end_idx = math.min(offset + per_page, total)
                        
                        if total > per_page then
                            draw_pager(autochain.display_offset_2, 2, total, "2step_lv2")
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                        
                        for i = start_idx, end_idx do
                            display_chain_2(chains_by_tier[2][i])
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                    end
                end
                
                -- Display Lv1 chains (default closed)
                if #chains_by_tier[1] > 0 then
                    if imgui.CollapsingHeader(string.format("Level 1 Chains (%d)", #chains_by_tier[1])) then
                        local offset = autochain.display_offset_2[1]
                        local total = #chains_by_tier[1]
                        local per_page = autochain.chains_per_page
                        local start_idx = offset + 1
                        local end_idx = math.min(offset + per_page, total)
                        
                        if total > per_page then
                            draw_pager(autochain.display_offset_2, 1, total, "2step_lv1")
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                        
                        for i = start_idx, end_idx do
                            display_chain_2(chains_by_tier[1][i])
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                    end
                end
            else
                imgui.TextDisabled("No valid 2-step chains found with current filters")
            end
            if blk2 then ui.block_end() end
            sec_end()

            -- Display 3-step chains
            sec('ren_ac3', string.format('3-step chains (%d)', autochain.c3.total))
            local blk3 = ui.block_begin('##ren_ac3_blk' .. ctx)
            if autochain.c3.total > 0 then
                
                -- Use cached grouped chains
                local count_3 = autochain.c3.count
                
                -- Display Lv3 chains (default collapsed)
                if count_3[3] > 0 then
                    if imgui.CollapsingHeader(string.format("Level 3 Chains (%d)##3step", count_3[3])) then
                        local offset = autochain.display_offset_3[3]
                        local total = count_3[3]
                        local per_page = autochain.chains_per_page
                        local start_idx = offset + 1
                        local end_idx = math.min(offset + per_page, total)
                        
                        if total > per_page then
                            draw_pager(autochain.display_offset_3, 3, total, "3step_lv3")
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                        
                        for i = start_idx, end_idx do
                            local row3 = chain3_at(3, i)
                            if row3 then display_chain_3(row3) end
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                    end
                end
                
                -- Display Lv2 chains (default closed)
                if count_3[2] > 0 then
                    if imgui.CollapsingHeader(string.format("Level 2 Chains (%d)##3step", count_3[2])) then
                        local offset = autochain.display_offset_3[2]
                        local total = count_3[2]
                        local per_page = autochain.chains_per_page
                        local start_idx = offset + 1
                        local end_idx = math.min(offset + per_page, total)
                        
                        if total > per_page then
                            draw_pager(autochain.display_offset_3, 2, total, "3step_lv2")
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                        
                        for i = start_idx, end_idx do
                            local row3 = chain3_at(2, i)
                            if row3 then display_chain_3(row3) end
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                    end
                end
                
                -- Display Lv1 chains (default closed)
                if count_3[1] > 0 then
                    if imgui.CollapsingHeader(string.format("Level 1 Chains (%d)##3step", count_3[1])) then
                        local offset = autochain.display_offset_3[1]
                        local total = count_3[1]
                        local per_page = autochain.chains_per_page
                        local start_idx = offset + 1
                        local end_idx = math.min(offset + per_page, total)
                        
                        if total > per_page then
                            draw_pager(autochain.display_offset_3, 1, total, "3step_lv1")
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                        
                        for i = start_idx, end_idx do
                            local row3 = chain3_at(1, i)
                            if row3 then display_chain_3(row3) end
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.Spacing()
                        end
                    end
                end
            else
                if #autochain.all_chains_2 > 0 then
                    imgui.TextDisabled("No valid 3-step chains found")
                else
                    imgui.TextDisabled("3-step chains require valid 2-step chains")
                end
            end
            if blk3 then ui.block_end() end
            sec_end()

            imgui.EndTabItem()
        end

        -- =========================
        -- TAB 4: SETTINGS
        -- =========================
        if ui.tab_item(bar, "Settings") then

            sec('ren_preview', 'Preview')
            rows('##ren_rows_preview')
            row('Preview Party', 'Fills the calculator with a made-up 18-member alliance so you can try chains without a party. Jobs and levels can be edited in the Party/Alliance tab.')
            local pv = { cfg.preview == true }
            if imgui.Checkbox('##ren_preview', pv) then
                cfg.preview = pv[1]
                reset_chain_selections()
                invalidate_autochain()
            end
            if cfg.preview then
                imgui.SameLine(0, 14)
                if ui.button('Randomize Party##ren_rand') then
                    randomize_preview()
                    reset_chain_selections()
                    invalidate_autochain()
                end
                ui.tip('Gives every preview member a random job and level.')
            else
                ui.side('using your real party')
            end
            sec_end()

            sec('ren_filters', 'Filters')
            rows('##ren_rows_filters')
            row('Hide Mage Jobs', 'Leaves mage jobs out of the player lists (Chains and AutoChain).')
            local hide_t = { chain_filters.hide_mages }
            if imgui.Checkbox("##ren_set_hidemage", hide_t) then
                chain_filters.hide_mages = hide_t[1]
                reset_chain_selections()
                invalidate_autochain()
            end

            row('Chain Levels', 'Which skillchain levels to offer. Lv1 is the weakest, Lv3 the strongest.')
            local lv1_t = { chain_filters.show_lv1 }
            if imgui.Checkbox("Lv1##ren_set", lv1_t) then
                chain_filters.show_lv1 = lv1_t[1]
                chain_ui.closer_ws = nil
                chain_ui.third_ws = nil
                invalidate_autochain()
            end
            imgui.SameLine(0, 14)
            local lv2_t = { chain_filters.show_lv2 }
            if imgui.Checkbox("Lv2##ren_set", lv2_t) then
                chain_filters.show_lv2 = lv2_t[1]
                chain_ui.closer_ws = nil
                chain_ui.third_ws = nil
                invalidate_autochain()
            end
            imgui.SameLine(0, 14)
            local lv3_t = { chain_filters.show_lv3 }
            if imgui.Checkbox("Lv3##ren_set", lv3_t) then
                chain_filters.show_lv3 = lv3_t[1]
                chain_ui.closer_ws = nil
                chain_ui.third_ws = nil
                invalidate_autochain()
            end

            row('Check Level', "Only offers weapon skills each member's level and skill can use. Blue magic also needs Chain Affinity (BLU 40).")
            local lvl_t = { chain_filters.hide_unavailable_ws }
            if imgui.Checkbox("##ren_set_checklvl", lvl_t) then
                chain_filters.hide_unavailable_ws = lvl_t[1]
                chain_ui.initiator_ws = nil
                chain_ui.closer_ws = nil
                chain_ui.third_ws = nil
                invalidate_autochain()
            end

            row('Blue Magic', 'Offers physical blue magic as a closer (step 2 or 3) for BLU members, in Chains and AutoChain. Blue magic never opens a chain. With Self SC on, a BLU can open with a weapon skill and close with a spell.')
            local blu_t = { blu_closers_on() }
            if imgui.Checkbox("##ren_set_blu", blu_t) then
                chain_filters.blu_closers = blu_t[1]
                chain_ui.closer_ws = nil
                chain_ui.third_ws = nil
                invalidate_autochain()
            end
            if blu_count == 0 then
                ui.side('data/blue_magic.lua missing', ui.UI.warn)
            else
                ui.side('closers only, needs Chain Affinity')
            end

            row('Self SC', 'Lets one player be both the opener and the closer.')
            local self_t = { chain_filters.allow_self_sc }
            if imgui.Checkbox("##ren_set_selfsc", self_t) then
                chain_filters.allow_self_sc = self_t[1]
                reset_chain_selections()
                invalidate_autochain()
            end
            sec_end()


            sec('ren_settings', 'Detection')
            rows('##ren_rows_settings')
            row('WS Detection', 'Sets a party member\'s weapon type automatically when they use a weapon skill. A relic weapon skill also ticks Has Relic.')
            local ws_tbl = { cfg.detect_by_ws }
            if imgui.Checkbox("##ren_ws_detect", ws_tbl) then
                cfg.detect_by_ws = ws_tbl[1]
            end
            ui.side('reads weapon skills from battle')

            row('Weapon Models', 'Reads what each party member is visibly holding once, when they first come within render distance, and caches it (again only if their job changes). A weapon skill seen from them always takes priority over the model. A weapon you pick by hand is not overridden. RNG and COR are read from the ranged slot first.')
            local wm_tbl = { cfg.detect_by_model }
            if imgui.Checkbox("##ren_model_detect", wm_tbl) then
                cfg.detect_by_model = wm_tbl[1]
                if wm_tbl[1] then reset_model_cache() end   -- re-read everyone on re-enable
            end
            if model_types and not model_types.ok then
                ui.side(model_types.err or 'model data unavailable', ui.UI.warn)
            else
                ui.side('read once per member')
            end
            sec_end()

            imgui.EndTabItem()
        end

        ui.tab_bar_end()
    end
end

function M.render()
    if not cfg_host then return end

    -- Throttled autosave -- captures UI mutations within ~3s.
    -- Runs even when the window is closed so toggles via /renkei persist.
    autosave_if_changed()

    -- Queued weapon-model reads (event-driven; no-op when nothing is queued).
    pcall(process_model_checks)

    if not cfg.is_open then return end
    if cfg_host.renkei_hide_on_menu and in_game_menu_open() then return end

    -- BG color from host config (set in Codex's Renkei tab)
    local bg_r = cfg_host.renkei_bg_color_r or 0.08
    local bg_g = cfg_host.renkei_bg_color_g or 0.09
    local bg_b = cfg_host.renkei_bg_color_b or 0.12
    local bg_a = cfg_host.renkei_bg_color_a or 0.96

    -- =========================
    -- CLOCKXI-STYLE THEME
    -- Dark blue-purple palette, soft rounded corners, subtle borders.
    -- Uses only constants confirmed present in AshitaV4 imgui (the same
    -- ones Codex itself uses). Tab colors are not pushed here: the tab bar
    -- in draw_body uses Codex's ui.tab_bar_begin, which pushes only the tab
    -- constants this client defines (several were renamed in imgui 1.91+).
    -- 17 PushStyleColor + 3 PushStyleVar -- matched by pops after imgui.End().
    -- =========================
    imgui.PushStyleColor(ImGuiCol_WindowBg,         { bg_r, bg_g, bg_b, bg_a })
    imgui.PushStyleColor(ImGuiCol_TitleBg,          _K[8])
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    _K[8])
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, _K[8])
    imgui.PushStyleColor(ImGuiCol_Border,           _K[9])
    imgui.PushStyleColor(ImGuiCol_FrameBg,          _K[10])
    imgui.PushStyleColor(ImGuiCol_FrameBgHovered,   _K[11])
    imgui.PushStyleColor(ImGuiCol_Header,           _K[12])
    imgui.PushStyleColor(ImGuiCol_HeaderHovered,    _K[13])
    imgui.PushStyleColor(ImGuiCol_Button,           _K[14])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,    _K[15])
    imgui.PushStyleColor(ImGuiCol_ButtonActive,     _K[16])
    imgui.PushStyleColor(ImGuiCol_CheckMark,        _K[3])
    imgui.PushStyleColor(ImGuiCol_SliderGrab,       _K[17])
    imgui.PushStyleColor(ImGuiCol_SliderGrabActive, _K[18])
    imgui.PushStyleColor(ImGuiCol_Separator,        _K[19])
    imgui.PushStyleColor(ImGuiCol_Text,             _K[20])

    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,   6.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)
    imgui.PushStyleVar(ImGuiStyleVar_FrameRounding,    4.0)

    local flags = 0
    if cfg_host.renkei_lock_ui then
        flags = bit.bor(flags, ImGuiWindowFlags_NoMove)
    end

    imgui.SetNextWindowPos(
        { cfg_host.renkei_win_x or 400, cfg_host.renkei_win_y or 300 },
        ImGuiCond_FirstUseEver
    )

    local visible = { cfg.is_open }
    local begin_ok = imgui.Begin('Renkei - A Skillchain Calculator###Renkei V1.0', visible, flags)

    -- Title-bar gear runs OUTSIDE the begin_ok branch so it stays drawn
    -- and clickable on the title bar when the window is collapsed.
    if helpers and helpers.draw_titlebar_gear then
        helpers.draw_titlebar_gear('renkei', 1.0,
            function()
                if vt and vt.config_open then
                    vt.config_open[1] = not vt.config_open[1]
                    vt.cfg_tab = 7
                end
            end)
    end

    if begin_ok then

        -- Persist window position
        local px, py = imgui.GetWindowPos()
        if px and py then
            if math.abs(px - (cfg_host.renkei_win_x or 0)) > 0.5
            or math.abs(py - (cfg_host.renkei_win_y or 0)) > 0.5 then
                cfg_host.renkei_win_x = px
                cfg_host.renkei_win_y = py
            end
        end

        draw_body('win')
    end

    imgui.End()

    imgui.PopStyleVar(3)
    imgui.PopStyleColor(17)

    -- Update is_open state based on window close button
    if visible[1] ~= cfg.is_open then
        cfg.is_open = visible[1]
        if vt and vt.cfg_renkei_open then vt.cfg_renkei_open[1] = cfg.is_open end
    end
end

-- Draws the window body inside whatever window/child is current (used by
-- the Codex config window's Renkei tab). Keeps the throttled autosave
-- running so edits made here persist even while the Renkei window is
-- closed. No Begin/End: the caller owns the window.
function M.render_embedded()
    if not cfg_host then return end
    autosave_if_changed()
    -- M.render already handles queued reads unless Renkei is disabled.
    if not cfg_host.renkei_disabled then pcall(process_model_checks) end
    draw_body('cfg')
end

-- =========================
-- COMMANDS
-- =========================
function M.command(e)
    local args = e.command:args()
    if #args == 0 then return false end
    if args[1]:lower() ~= '/renkei' and args[1]:lower() ~= '/ren' then return false end
    e.blocked = true

    if #args == 1 then
        cfg.is_open = not cfg.is_open
        if vt and vt.cfg_renkei_open then vt.cfg_renkei_open[1] = cfg.is_open end
        if settings then settings.save() end
        return true
    end

    local sub = args[2] and args[2]:lower() or ''
    if sub == 'show' then
        cfg.is_open = true
        if vt and vt.cfg_renkei_open then vt.cfg_renkei_open[1] = cfg.is_open end
    end
    if sub == 'hide' then
        cfg.is_open = false
        if vt and vt.cfg_renkei_open then vt.cfg_renkei_open[1] = cfg.is_open end
    end
    if sub == 'preview' then
        cfg.preview = not cfg.preview
        reset_chain_selections()
        invalidate_autochain()
    end

    if sub == 'models' then
        local mt = model_types or build_model_types()
        if not mt.ok then
            print('[Renkei] weapon model data not loaded: ' .. tostring(mt.err))
        end
        local party = AshitaCore:GetMemoryManager():GetParty()
        if party then
            print('[Renkei] === WEAPON MODELS ===')
            for i = 0, 17 do
                local ok, active = pcall(function() return party:GetMemberIsActive(i) end)
                if ok and active == 1 then
                    local name = (party:GetMemberName(i) or ''):gsub('\0', '')
                    local job  = job_short(party:GetMemberMainJob(i))
                    local okt, ti = pcall(function() return party:GetMemberTargetIndex(i) end)
                    local m, r = 0, 0
                    if okt and ti and ti ~= 0 then m, r = read_weapon_looks(ti) end
                    local mm, rm = bit.band(m, 0x0FFF), bit.band(r, 0x0FFF)
                    local c = slot_cache[i]
                    local cached = c and string.format('%s from %s (%s)', tostring(c.type or 'unknown'), c.source, c.job) or 'not cached'
                    print(string.format('[Renkei]   [%d] %s %s main=0x%04X(%d)->%s ranged=0x%04X(%d)->%s cache=%s now=%s',
                        i, name, job, m, mm, tostring(mt.main[mm]), r, rm, tostring(mt.ranged[rm]),
                        cached, tostring(selected_weapons[name .. i])))
                end
            end
            print('[Renkei] ======================')
        end
    end

    if sub == 'debug' then
        local party = AshitaCore:GetMemoryManager():GetParty()
        if party then
            print('[Renkei] === PARTY STATE ===')
            for i = 0, 17 do
                local ok, active = pcall(function() return party:GetMemberIsActive(i) end)
                if ok and active == 1 then
                    local name = (party:GetMemberName(i) or ''):gsub('\0','')
                    local key = name .. i
                    local weapon = selected_weapons[key] or '(nil)'
                    local job = job_short(party:GetMemberMainJob(i))
                    local lvl = party:GetMemberMainJobLevel(i)
                    print(string.format('[Renkei]   [%d] %s %s/%d weapon=%s', i, name, job, lvl, weapon))
                end
            end
            print('[Renkei] ====================')
        end
    end

    if settings then settings.save() end
    return true
end

function M.text_in(e)
    -- Renkei has no text-in handling currently
end

-- Reset all Renkei-owned window fields to defaults. Called from the
-- config tab's Reset button.
function M.reset_settings(dc)
    if not cfg_host then return end
    cfg_host.renkei_font_scale   = dc.renkei_font_scale
    cfg_host.renkei_lock_ui      = dc.renkei_lock_ui
    cfg_host.renkei_hide_on_menu = dc.renkei_hide_on_menu
    cfg_host.renkei_bg_color_r   = dc.renkei_bg_color_r
    cfg_host.renkei_bg_color_g   = dc.renkei_bg_color_g
    cfg_host.renkei_bg_color_b   = dc.renkei_bg_color_b
    cfg_host.renkei_bg_color_a   = dc.renkei_bg_color_a
    if settings then settings.save() end
end

-- Initializer -- bind to host. Must be called before render/command/etc.
function M.init(host)
    cfg_host       = host.cfg
    vt             = host.vt
    settings       = host.settings
    helpers        = host.helpers
    default_config = host.default_config
    chain_filters  = cfg_host.renkei_chain_filters
end

return M