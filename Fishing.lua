--[[
* Fishing - Skill tracking, restock countdown, inventory display, and a
* full mini-game stamina bar that mirrors / replaces the in-game fishing bar.
*
* Module loaded by Codex. Uses cfg.fish_*, vt.fish_*, vt.hh/mm/ss
* (vana time) directly from the host. Detects skill-ups via two
* paths: text_in chat parsing (primary) and packet 0x029 (backup).
*
* Fishing mini-game data flow (LandSandBoat / HorizonXI new system):
*   - Server -> client packet 0x115 (GP_SERV_COMMAND_FISH) is sent the
*     instant a fish is hooked. It carries the *entire* fight stat block:
*       stamina (fish max HP), regen, move_frequency, arrow_damage,
*       arrow_regen (heal on a wrong arrow), time (seconds), angler_sense,
*       intuition (special %). We capture this and open the bar.
*   - The mini-game itself runs entirely client-side. There is NO per-arrow
*     packet, so the live HP drop cannot be read from the network alone.
*     We therefore show the captured stat block + an exact countdown timer,
*     and snap the bar to the TRUE remaining stamina the moment the game
*     ends.
*   - Client -> server packet 0x0110 (GP_CLI_COMMAND_FISHING_2) mode 3
*     (RequestEndMiniGame) carries `para` = the fish's remaining stamina.
*     The server maps that value to the outcome with these thresholds:
*       para <= 4     -> caught (reel succeeds)
*       para <= 0x14  -> lost (low skill)
*       para <= 0x64  -> line breaks
*       para <= 0x100 -> you give up
*       else          -> you lost your catch
*     We use the same thresholds to label the result banner.
*   - mode 4 (RequestRelease) = player let go. mode 2 = cast/hook-check.
*
* Live stamina: while a fight is active, render_bar -> poll_live_hp reads
* [cfg.fish_bar_live_module + fish_bar_live_base] + fish_bar_live_offsets
* each frame and feeds M.feed_live_hp() for a 1:1 depleting bar. If the
* read fails, the packet-driven bar stays in place.
--]]

local imgui = require 'imgui'
local Stats = require 'FishingStats'   -- session statistics (casts, catches, gil, zones)

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { 0.28, 0.26, 0.38, 0.90 },  -- 1
    { 10.0, 8.0 },  -- 2
    { 6.0, 5.0 },  -- 3
    { 0.10, 0.11, 0.15, 1.0 },  -- 4
    { 0.95, 0.95, 0.95, 0.55 },  -- 5
    { 0.30, 0.30, 0.38, 1.0 },  -- 6
    { 0.0, 0.0, 0.0, 0.55 },  -- 7
    { 0.96, 0.97, 1.0, 1.0 },  -- 8
    { 1.0, 1.0, 1.0, 1.0 },  -- 9
    { 0.95, 0.30, 0.30, 1.0 },  -- 10
    { 0.18, 0.16, 0.24, 1.00 },  -- 11
    { 0.16, 0.18, 0.26, 1.00 },  -- 12
    { 0.24, 0.28, 0.42, 1.00 },  -- 13
    { 0.32, 0.38, 0.58, 1.00 },  -- 14
}

local M = {}
M.stats = Stats   -- Codex.lua draws its settings tabs and merges its defaults

------------------------------------------------------------
-- POOL RESTOCK TABLE  (from xitools/fishe.lua)
-- Maps the current Vana'diel hour to the next restock hour.
------------------------------------------------------------
local POOL_RESETS = {
    [ 0]=4,  [ 1]=4,  [ 2]=4,  [ 3]=4,
    [ 4]=6,  [ 5]=6,
    [ 6]=7,
    [ 7]=17, [ 8]=17, [ 9]=17, [10]=17,
    [11]=17, [12]=17, [13]=17, [14]=17,
    [15]=17, [16]=17,
    [17]=18,
    [18]=20, [19]=20,
    [20]=0,  [21]=0,  [22]=0,  [23]=0,
}

local function fmt_et(sec)
    sec = math.floor(sec)
    if sec < 0 then sec = 0 end
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then return string.format('%dh %02dm', h, m) end
    if m > 0 then return string.format('%dm %02ds', m, s) end
    return string.format('%ds', s)
end

------------------------------------------------------------
-- MANACLIPPER TICKET TRACKER
------------------------------------------------------------
-- HorizonXI multi-ticket = 10 rides per ticket, sold by Tswe Panipahr.
-- The game prints the remaining count on the chatlog every time the
-- ticket is used, so the chat parser is the single source of truth.
local CLIPPER_MAX = 10

local function clipper_clamp(n)
    if type(n) ~= 'number' then return 0 end
    if n < 0 then return 0 end
    if n > CLIPPER_MAX then return CLIPPER_MAX end
    return math.floor(n + 0.5)
end

------------------------------------------------------------
-- HOST BINDINGS (set in M.init)
------------------------------------------------------------
local cfg      = nil
local vt       = nil
local helpers  = nil
local settings = nil

-- Deferred save (host writes it from the frame loop, at most once a
-- second). Use this anywhere a chat/packet handler or a per-keystroke text
-- box would otherwise call settings.save() directly.
local function save_soon()
    if helpers and helpers.request_save then helpers.request_save()
    elseif settings then settings.save() end
end

------------------------------------------------------------
-- FISH REFERENCE DATA  (data/Fishing_Data.txt)
-- Lua-syntax table keyed by catch id. Loaded once, lazily.
------------------------------------------------------------
local DATA      = nil    -- { fish=, zones=, bait= } once loaded
local DATA_TRY  = false   -- have we attempted a load yet?
local FISH_DB   = nil    -- alias to DATA.fish
local ZONE_DB   = nil    -- alias to DATA.zones
local ZONEBASE_DB = nil  -- zone id -> FISHING_MESSAGE_OFFSET (baked premade table)
local RODFISH_DB = nil   -- rod id -> set(catch id) it can hook (soft tiebreaker)
local MOBS_DB   = nil    -- zone id -> list of fishable monsters {name,level,difficulty,move,delay,bait}
local BAIT_DB   = nil    -- bait id -> set(fish id), built from DATA.bait

-- Load the single consolidated reference file. New format returns
--   { fish = {...}, zones = {...}, bait = {...} }
-- Older builds returned a flat [id]->{...} fish table; we detect that and treat
-- the whole thing as the fish section so an old data file still works.
local function load_data()
    if DATA_TRY then return DATA end
    DATA_TRY = true
    DATA = { fish = {}, zones = {}, bait = {} }
    local base = (addon and addon.path) or ''
    -- Windows is case-insensitive, so data\ and Data\ resolve the same.
    local candidates = {
        base .. 'data\\Fishing_Data.txt',
        base .. 'Data\\Fishing_Data.txt',
    }
    for _, path in ipairs(candidates) do
        local f = io.open(path, 'r')
        if f then
            local src = f:read('*a'); f:close()
            local chunk = (loadstring or load)(src, '@Fishing_Data')
            if chunk then
                local ok, tbl = pcall(chunk)
                if ok and type(tbl) == 'table' then
                    if type(tbl.fish) == 'table' or type(tbl.zones) == 'table' or type(tbl.bait) == 'table' then
                        DATA.fish  = tbl.fish  or {}
                        DATA.zones = tbl.zones or {}
                        DATA.bait  = tbl.bait  or {}
                        DATA.zonebase = tbl.zonebase or {}
                        DATA.rodfish  = tbl.rodfish  or {}
                        DATA.mobs     = tbl.mobs     or {}
                    else
                        -- legacy flat fish table
                        DATA.fish = tbl
                    end
                end
            end
            break
        end
    end
    FISH_DB = DATA.fish
    ZONE_DB = DATA.zones
    ZONEBASE_DB = DATA.zonebase or {}
    MOBS_DB = DATA.mobs or {}
    -- rod id -> set(catch id) it is known to hook (community catch data; used
    -- only as a soft tiebreaker since it is incomplete).
    RODFISH_DB = {}
    for rid, list in pairs(DATA.rodfish or {}) do
        local set = {}
        for _, fid in ipairs(list) do set[fid] = true end
        RODFISH_DB[rid] = set
    end
    -- Build the bait lookup sets once.
    BAIT_DB = {}
    for bid, list in pairs(DATA.bait or {}) do
        local s = {}
        for _, fid in ipairs(list) do s[fid] = true end
        BAIT_DB[bid] = s
    end
    return DATA
end

local function load_fish_db()
    load_data(); return FISH_DB or {}
end

-- Expose a lookup so other code (or the user) can query the reference DB.
function M.fish_info(catch_id)
    local db = load_fish_db()
    return db and db[catch_id] or nil
end

------------------------------------------------------------
-- ZONE FISH POOL + HOOKED-FISH IDENTIFICATION
--
-- The 0x115 packet exposes several fish-derived stats. Most are gear/skill/
-- RNG dependent, but a few map back to the fish's own row:
--   * move_frequency  -> fish base_move (cap 15, +rod/count perturbation)
--   * arrow_delay     -> fish base_delay (cap 15, +rod/count perturbation)
--   * arrow_damage    -> floor(difficulty * rodAttack/100 * 20); only nonzero
--                        on attack rods (Ebisu, Lu Shang's +1, ...), but when
--                        nonzero it pins the fish's difficulty exactly.
--   * angler_sense    -> small vs large size.
--   * stamina         -> a band set by the FISH's level cap (separates fish of
--                        very different level even when move/delay collide).
-- None is a global fingerprint, but the server only offers fish in the current
-- zone's pool, and the equipped bait further gates which fish can bite. So we
-- match the packet stats against this zone's catchable fish, filtered by bait,
-- and return a candidate list (often a single fish).
------------------------------------------------------------
local function load_zone_pool()
    load_data(); return ZONE_DB or {}
end

function M.zone_pool(zone_id)
    local zp = load_zone_pool()
    return zp and zp[zone_id] or nil
end

local function load_bait_affinity()
    load_data(); return BAIT_DB or {}
end

-- Read the item id currently equipped in the ammo (bait) slot, or nil.
local SLOT_AMMO = 3
local function equipped_bait_id()
    local id = nil
    pcall(function()
        local inv = AshitaCore:GetMemoryManager():GetInventory()
        local eq  = inv:GetEquippedItem(SLOT_AMMO)   -- slot only (an extra leading arg read the main hand)
        if eq and eq.Index and eq.Index > 0 then
            -- Equipped items reference an inventory container slot. Resolve the
            -- actual item id from the referenced container/index.
            local container = bit.band(eq.Index, 0xFF00) / 0x100
            local index     = bit.band(eq.Index, 0x00FF)
            local item = inv:GetContainerItem(container, index)
            if item and item.Id and item.Id > 0 then id = item.Id end
        end
    end)
    return id
end


function M.equipped_bait()
    return equipped_bait_id()
end

-- Read the rod equipped in the ranged slot (fishing rods equip there), or nil.
local SLOT_RANGED = 2
local function equipped_rod_id()
    local id = nil
    pcall(function()
        local inv = AshitaCore:GetMemoryManager():GetInventory()
        local eq  = inv:GetEquippedItem(SLOT_RANGED)
        if eq and eq.Index and eq.Index > 0 then
            local container = bit.band(eq.Index, 0xFF00) / 0x100
            local index     = bit.band(eq.Index, 0x00FF)
            local item = inv:GetContainerItem(container, index)
            if item and item.Id and item.Id > 0 then id = item.Id end
        end
    end)
    return id
end

function M.equipped_rod()
    return equipped_rod_id()
end

------------------------------------------------------------
-- MINI-GAME BAR STATE
------------------------------------------------------------
-- Server threshold for RequestEndMiniGame `para` (remaining stamina).
local CATCH_THRESHOLD = 4   -- para <= 4 => the reel check runs (success path)

local bar = {
    active    = false,  -- a fish is currently hooked / fight in progress
    max       = 0,      -- fish max stamina (== starting HP)
    hp        = 0,      -- current displayed stamina
    regen     = 0,      -- passive regen rate (raw packet value, 128 = baseline)
    move      = 0,      -- move_frequency (raw)
    delay     = 0,      -- arrow_delay (raw; fish base_delay before rod/count)
    dmg       = 0,      -- HP removed per correct arrow
    heal      = 0,      -- HP restored per wrong arrow
    time      = 0,      -- total seconds for the fight (packet value)
    sense     = 0,      -- angler sense byte
    special   = 0,      -- intuition / special %
    start     = 0,      -- os.clock() when the fight began
    result    = nil,    -- nil | 'caught' | 'lowskill' | 'linebreak' | 'giveup' | 'lost' | 'released'
    result_at = 0,      -- os.clock() when the result was set
    live_hp   = nil,    -- set by M.feed_live_hp() if a memory reader is wired
    live_at   = 0,      -- os.clock() of last feed_live_hp call
    first_draw = true,  -- center-on-first-show flag
}

local function bar_reset()
    bar.active   = false
    bar.result   = nil
    bar.live_hp  = nil
    bar.hp       = 0
end

-- Open the bar with a fresh stat block (from a real 0x115 or the Test button).
local function bar_begin(d)
    bar.active    = true
    bar.max       = d.stamina or 0
    bar.hp        = bar.max
    bar.regen     = d.regen or 0
    bar.move      = d.move or 0
    bar.delay     = d.delay or 0
    bar.dmg       = d.dmg or 0
    bar.heal      = d.heal or 0
    bar.time      = d.time or 0
    bar.sense     = d.sense or 0
    bar.special   = d.special or 0
    bar.start     = os.clock()
    bar.result    = nil
    bar.result_at = 0
    bar.live_hp   = nil
    bar.live_at   = 0
    bar.ident_done  = false
    bar.ident_label = nil
    bar.ident_confirmed = false
    bar.item_ident_done  = false
    bar.item_ident_label = nil
    bar.item_ident_confirmed = false
    bar.mob_ident_done   = false
    bar.mob_ident_label  = nil
    bar.mob_ident_confirmed = false
    -- Adopt a feeling message that arrived just before this hook (the server
    -- sends it immediately before the 0x115 packet). Otherwise clear.
    if M._pending_feel and (os.clock() - (M._pending_feel[3] or 0)) < 2.0 then
        bar.feel_label = M._pending_feel[1]
        bar.feel_col   = M._pending_feel[2]
    else
        bar.feel_label = nil
        bar.feel_col   = nil
    end
    M._pending_feel = nil
    -- Adopt a hook-type chat line that arrived just before this hook (the text
    -- and the 0x115 packet are near-simultaneous). This is the authoritative
    -- catch type. Clear otherwise.
    if M._hook_chat and (os.clock() - (M._hook_chat_at or 0)) < 2.0 then
        bar.chat_kind = M._hook_chat
    else
        bar.chat_kind = nil
    end
    M._hook_chat = nil
    -- Expire a stale keen-sense fish name (only valid for the hook it preceded).
    if M._keen_at and (os.clock() - M._keen_at) >= 2.0 then
        M._keen_name = nil
    end
    M._keen_at = nil
end

-- Map a final remaining-stamina value to the server's outcome label.
local function outcome_from_stamina(para)
    if para <= CATCH_THRESHOLD then return 'caught'  end
    if para <= 0x14            then return 'lowskill' end
    if para <= 0x64            then return 'linebreak' end
    if para <= 0x100           then return 'giveup'   end
    return 'lost'
end

-- Called when the client reports the end of the mini-game.
local function bar_end(remaining)
    if not bar.active then return end
    remaining = math.max(0, remaining or 0)
    bar.hp        = math.min(remaining, bar.max > 0 and bar.max or remaining)
    bar.result    = outcome_from_stamina(remaining)
    bar.result_at = os.clock()
    bar.active    = false
end

-- Optional hook for a future memory reader. Feed the client's live stamina
-- value once per frame and the bar will track it exactly.
function M.feed_live_hp(value)
    if type(value) ~= 'number' then return end
    bar.live_hp = value
    bar.live_at = os.clock()
end

-- Test harness used by the config "Test Bar" button: spins up a sample
-- fight so the bar can be positioned / previewed without fishing.
function M.test_bar()
    bar_begin({
        stamina = 900, regen = 128, move = 4, delay = 5,
        dmg = 165, heal = 40, time = 30,
        sense = 1, special = 12,
    })
end

------------------------------------------------------------
-- LIVE MEMORY READ (optional) -- resolves the client's current
-- fishing stamina so the bar tracks the in-game bar 1:1.
--
-- The mini-game runs client-side, so the only way to mirror the
-- in-game bar exactly (per-arrow) is to read the value the client
-- itself is drawing. We do that with Ashita's memory API. The
-- address differs per client build, so it is configured rather than
-- hard-coded; all reads go through ashita.memory.* which returns 0
-- on a bad read (never crashes).
--
-- The resolver uses the standard Cheat-Engine pointer model:
--   start = (static) get_base(module) + baseOffset
--           (sig)    ashita.memory.find(module, 0, AOB, sigOffset, 0)
--   no offsets  -> value is read directly at `start`
--   offsets o1..oN -> ptr = read_u32(start); for i in 1..N-1:
--                     ptr = read_u32(ptr + oi); value at ptr + oN
------------------------------------------------------------
local live = {
    start_addr = nil,   -- resolved start address (cached for the session)
    last_good  = nil,   -- last plausible value read
    status     = 'off', -- off | searching | locked | no-config | no-memory
}

function M.live_invalidate()
    live.start_addr = nil
    live.last_good  = nil
    live.status     = 'off'
end

local function mem_ok()
    return (rawget(_G, 'ashita') ~= nil) and (ashita.memory ~= nil)
end

-- Parse '0x10, 0x4 0x2C' -> { 16, 4, 44 } (hex or decimal tokens).
local function parse_offsets(s)
    local t = {}
    if type(s) ~= 'string' then return t end
    for tok in s:gmatch('[^%s,]+') do
        local v = tonumber(tok)
        if v then t[#t+1] = math.floor(v) end
    end
    return t
end

local function parse_hex(s)
    if type(s) ~= 'string' or s == '' then return nil end
    return tonumber(s)
end

local function resolve_start()
    if not mem_ok() then live.status = 'no-memory'; return nil end
    local mod = cfg.fish_bar_live_module
    if mod == nil or mod == '' then mod = 'FFXiMain.dll' end
    -- Static path only: [FFXiMain.dll + base] -> struct, then the offset chain.
    local off = parse_hex(cfg.fish_bar_live_base)
    if off == nil then live.status = 'no-config'; return nil end
    local base = 0
    pcall(function() base = ashita.memory.get_base(mod) end)
    if not base or base == 0 then live.status = 'searching'; return nil end
    return base + off
end

local function read_value(addr)
    local v = nil
    local bits32 = cfg.fish_bar_live_bits32
    local signed = cfg.fish_bar_live_signed
    pcall(function()
        if bits32 then
            v = signed and ashita.memory.read_int32(addr) or ashita.memory.read_uint32(addr)
        else
            v = signed and ashita.memory.read_int16(addr) or ashita.memory.read_uint16(addr)
        end
    end)
    return v
end

-- Walk the configured pointer chain and read the current stamina.
local function read_live_stamina()
    if not mem_ok() then live.status = 'no-memory'; return nil end
    if live.start_addr == nil then
        live.start_addr = resolve_start()
        if live.start_addr == nil then return nil end
    end
    local offs = parse_offsets(cfg.fish_bar_live_offsets)
    if #offs == 0 then
        return read_value(live.start_addr)
    end
    local read_u32 = ashita.memory.read_uint32
    local okp, ptr = pcall(read_u32, live.start_addr)
    if not okp or not ptr or ptr == 0 then return nil end
    for i = 1, #offs - 1 do
        local okn, nxt = pcall(read_u32, ptr + offs[i])
        if not okn or not nxt or nxt == 0 then return nil end
        ptr = nxt
    end
    return read_value(ptr + offs[#offs])
end

-- Poll once per frame while a fight is active; feeds the bar if the
-- value is plausible, otherwise leaves the packet bar in place.
local function poll_live_hp()
    if not cfg.fish_bar_live_enabled then return end
    local v = read_live_stamina()
    if v == nil then
        if live.status ~= 'no-config' and live.status ~= 'no-memory' then
            live.status = 'searching'
        end
        return
    end
    -- Ignore a 0 read in the first moment of a fight: the client may not
    -- have populated the struct yet, or it still holds the freed value
    -- from the previous catch. A real depletion to 0 can't happen that
    -- fast, and a genuine catch is finalized by the 0x0110 end packet.
    if v == 0 and bar.max > 0 and (os.clock() - bar.start) < 1.0 then
        return
    end
    -- Plausibility gate: 0 .. max (allow a little overshoot for regen).
    local hi = (bar.max > 0) and (bar.max * 1.05 + 8) or (v + 1)
    if v >= 0 and v <= hi then
        live.last_good = v
        live.status    = 'locked'
        M.feed_live_hp(v)
    else
        live.status = 'searching'
    end
end

-- Short status string for the config panel.
function M.live_status()
    if not cfg or not cfg.fish_bar_live_enabled then return 'off' end
    if not mem_ok() then return 'no memory API' end
    if live.status == 'no-config' then return 'enter base/AOB + offsets' end
    -- Only actively report searching/locked while a hooked minigame is running
    -- (i.e. one started from the 0x115 packet). The live read only polls during
    -- a fight, so outside of one show an idle state instead of a stale value.
    if not bar.active then return 'idle (waiting for hook)' end
    if live.status == 'locked' and live.last_good ~= nil then
        return string.format('locked  (reading %d)', live.last_good)
    end
    return live.status or 'searching'
end

------------------------------------------------------------
-- HOOK CLASSIFICATION  (fish / item / monster)
--
-- The server sends a TALKNUM (0x036) "what hooked" message just before the
-- 0x115 minigame start; its MesNum is (zone base + one of the offsets below,
-- FISHMESSAGEOFFSET in LSB). The zone base comes from the baked
-- Fishing_Data.txt `zonebase` table, or is learned this session from a
-- confirmed catch (0x027) shortly after a fight ends.
------------------------------------------------------------
local HK_SMALL   = 0x08   -- small fish
local HK_LARGE   = 0x32   -- large fish
local HK_ITEM    = 0x33   -- item (also chest)
local HK_MONSTER = 0x34   -- monster

-- Seconds after a fight ends during which a 0x027 catch packet is trusted
-- to belong to that fight (used for zone-base learning).
local AWAIT_SECS = 6.0

local hook = {
    zone_base      = {},    -- zone id -> learned fishing MessageOffset base
    hook_mesnum    = nil,   -- raw MesNum (& 0x7FFF) of this fight's hook message
    hook_seen      = false,
    fight_ended_at = nil,   -- os.clock() of the last 0x0110 mode-3 end
}

local function current_zone()
    local z = 0
    pcall(function()
        local p = AshitaCore:GetMemoryManager():GetParty()
        if p then z = p:GetMemberZone(0) or 0 end
    end)
    return z
end

-- Learn this zone's fishing MessageOffset base from a confirmed catch. The
-- caught id tells us the type (and a fish's size), hence which hook offset the
-- "what hooked" message used; base = (hook MesNum) - that offset.
local function hook_learn_base(caught_id)
    if not hook.hook_mesnum then return end
    local info = M.fish_info(caught_id)
    if not info then return end                  -- monster / unknown: can't learn
    local off
    if (info.is_item or 0) ~= 0 then off = HK_ITEM
    elseif (info.size or 0) >= 1 then off = HK_LARGE
    else off = HK_SMALL end
    hook.zone_base[current_zone()] = hook.hook_mesnum - off
end

-- Resolve a zone's fishing message base. A value LEARNED this session wins
-- (ground truth for this server); fall back to the baked premade table.
local function zone_base_for(zone)
    local learned = hook.zone_base[zone]
    if learned then return learned end
    if ZONEBASE_DB and ZONEBASE_DB[zone] then return ZONEBASE_DB[zone] end
    return nil
end

-- Classify the current hook: 'fish' | 'item' | 'monster', or nil if unknown.
-- The hook-type CHAT line is authoritative when present (it states the type in
-- plain text and needs no zone base); fall back to the message-offset math.
local function hook_kind()
    local ck = bar.chat_kind
    if ck == 'monster' then return 'monster' end
    if ck == 'item' then return 'item' end
    if ck == 'fish_small' or ck == 'fish_large' then return 'fish' end

    if not hook.hook_mesnum then return nil end
    local base = zone_base_for(current_zone())
    if not base then return nil end
    local off = hook.hook_mesnum - base
    if off == HK_ITEM then return 'item' end
    if off == HK_MONSTER then return 'monster' end
    if off == HK_SMALL or off == HK_LARGE then return 'fish' end
    return nil
end
M.hook_kind = function() return hook_kind() end

-- Toggle hook diagnostics: on each hook, print why same-size pool fish were
-- rejected (which gate failed) so a misclassified/Unknown fish can be traced.
function M.hook_debug()
    M._hook_debug = not M._hook_debug
    return M._hook_debug
end


------------------------------------------------------------
-- RESULT BANNER STYLING
------------------------------------------------------------
local RESULT_TEXT = {
    caught    = { 'Caught!',          0.40, 1.00, 0.55 },
    lowskill  = { 'Lost (Low Skill)', 1.00, 0.55, 0.35 },
    linebreak = { 'Line Snapped!',    1.00, 0.45, 0.45 },
    giveup    = { 'You Didn\'t Catch Anything', 0.80, 0.80, 0.55 },
    lost      = { 'Lost Your Catch',  1.00, 0.45, 0.45 },
    released  = { 'Released',         0.65, 0.72, 0.85 },
}

------------------------------------------------------------
-- HOOKED-FISH IDENTIFICATION (uses zone pool + packet stats)
------------------------------------------------------------
local ROD_ATTACKS = { 20, 50, 100 }  -- rod fishAttack tiers that make dmg > 0

-- Learned identities. When a catch is reeled in, the 0x027 packet tells us the
-- exact caught id. We record it against the hook's stat signature (zone + the
-- stamina-implied cap band + move + delay + size) so that next time the same
-- signature hooks, an otherwise-ambiguous match can be resolved to what it
-- actually turned out to be. Persisted in cfg.fish_learned across sessions.
local function hook_signature(zone)
    -- Bucket stamina by the implied cap (stamina/50 - 36, rounded) so small RNG
    -- wobble maps to the same key.
    local stam = bar.max or 0
    local capb = (stam > 0) and math.floor(stam / 50 + 0.5) or 0
    local size = (bar.sense and (bar.sense % 2 == 1)) and 1 or 0
    return string.format('%d:%d:%d:%d:%d', zone or 0, capb, bar.move or 0, bar.delay or 0, size)
end

local function learned_get(zone)
    if not cfg or type(cfg.fish_learned) ~= 'table' then return nil end
    return cfg.fish_learned[hook_signature(zone)]
end

local function learned_put(zone, caught_id)
    if not cfg then return end
    if type(cfg.fish_learned) ~= 'table' then cfg.fish_learned = {} end
    local sig = hook_signature(zone)
    if cfg.fish_learned[sig] ~= caught_id then
        cfg.fish_learned[sig] = caught_id
        save_soon()
    end
end

-- Record what the just-finished hook actually turned out to be. Called from
-- the 0x027 catch announcement on every catch. We only bother storing it when
-- the static match for this signature is ambiguous (2+ candidates) or empty,
-- since unique matches need no help; that keeps the saved table small and only
-- captures the cases that were showing "A / B" or "Unknown".
local function learn_catch_identity(caught_id)
    if not caught_id or caught_id == 0 then return end
    if (bar.max or 0) <= 0 then return end           -- no hook stats to key on
    local info = M.fish_info(caught_id)
    if not info then return end                       -- monster / not in DB
    local zone = 0
    pcall(function() zone = current_zone() end)
    if zone == 0 then return end
    learned_put(zone, caught_id)
end
M.learn_catch_identity = function(id) return learn_catch_identity(id) end

------------------------------------------------------------
-- CATCH LEARNING
-- Builds a true hook -> catch table from your own catches, so the bar can
-- name what is on the line for certain once it has seen enough.
--   * On every hook (0x115) a snapshot of the stat block plus zone, rod,
--     bait and skill is kept (learn.pending).
--   * The fight end (0x0110 mode 3) stamps the outcome. Only a 'caught'
--     result followed within AWAIT_SECS by the catch packet (0x027, caught
--     id) is recorded, so unrelated 0x027 messages can't teach it.
--   * Monsters send no catch packet (they spawn as a mob instead). The
--     chat line "<you> caught a monster!" opens a watch on that hook for
--     MOB_WATCH_SECS; the first chat line showing YOU damaging something
--     names the monster ("<you> hits the X for N points of damage", or a
--     "The X takes N points of damage" line right after your own action
--     line: spell, weapon skill, ability, critical hit, ranged attack).
--     It is recorded under kind M by that name. Party members are never
--     taken as the monster.
--   * Key = kind (F fish / I item / M monster) | zone | rod | size bit |
--     move | delay. Under each key, every caught id (monsters: name) keeps
--     n, smin, smax (starting stamina) and its name.
--   * Lookup: stamina = rand(95..105) * f(fish), so a fish seen at
--     smin..smax can only start between 0.905*smax and 1.105*smin. A hook
--     is CONFIRMED when exactly one recorded fish under its key fits that
--     window and it has been caught >= cfg.fish_learn_confirm times.
--   * Saved to data\fish_learned.lua (shared by all characters) and,
--     optionally, the first CATCH_LOG_MAX (3) catches of each fish, item or
--     monster appended to data\fish_catches.csv. Both are
--     written from M.render (never from a packet handler).
------------------------------------------------------------
local LEARN_FILE      = 'data\\fish_learned.lua'
local CATCH_LOG_FILE  = 'data\\fish_catches.csv'
local LEARN_SAVE_SECS = 2.0
local CATCH_LOG_HEADER = 'time,zone,rod,bait,kind,size,stamina,move,delay,regen,arrow_dmg,arrow_heal,time_s,sense,special,skill,caught_id,name'
-- The CSV keeps only the first CATCH_LOG_MAX catches of each fish, item or
-- monster (counted across the whole file, including rows already in it).
-- Learning itself (fish_learned.lua) keeps counting every catch.
local CATCH_LOG_MAX = 3

-- Identity a CSV row is counted under: kind + caught id, or M + name.
local function catch_log_ident(kind, caught_id, name)
    if kind == 'M' or (tonumber(caught_id) or 0) == 0 then return 'M|' .. tostring(name) end
    return kind .. '|' .. tostring(caught_id)
end

local learn = {
    db         = nil,    -- { version = 1, catches = n, sigs = { [key] = { [id] = {n,smin,smax,name} } } }
    loaded     = false,
    dirty      = false,
    last_write = -100,
    log_queue  = {},     -- { ident, line } waiting to be appended
    log_counts = nil,    -- ident -> rows already in the CSV (read once, lazily)
    pending    = nil,    -- snapshot of the current / last hook
}

local MOB_WATCH_SECS = 180.0   -- after "caught a monster!": time allowed to hit it
local MOB_ACTOR_SECS = 3.0     -- a "The X takes N damage" line counts if your action line came this recently

local function learn_on()
    return cfg and cfg.fish_learn_enabled ~= false
end

-- /fsh learndebug: print every catch-learning step to chat.
local function ldbg(fmt, ...)
    if M._learn_debug then print('[Codex] learn: ' .. string.format(fmt, ...)) end
end
function M.learn_debug()
    M._learn_debug = not M._learn_debug
    return M._learn_debug
end

local function learn_confirm_n()
    local n = cfg and tonumber(cfg.fish_learn_confirm) or 3
    if n < 1 then n = 1 end
    return math.floor(n)
end

-- Read a learned-data file (fish_learned.lua or the export). Returns the db
-- table (version 2) or nil if the file is missing or unreadable, and whether
-- it was migrated from version 1.
local function learn_read_file(rel)
    local path = ((addon and addon.path) or '') .. rel
    local f = io.open(path, 'rb')
    if not f then return nil end
    local src = f:read('*a')
    f:close()
    local chunk = src and (loadstring or load)(src, "@fish_learned")
    if not chunk then return nil end
    if setfenv then setfenv(chunk, {}) end          -- data only, no globals
    local ok, t = pcall(chunk)
    if ok and type(t) == 'table' and type(t.sigs) == 'table' then
        local db = { version = 2, catches = tonumber(t.catches) or 0, sigs = t.sigs }
        -- Version 1 files were written while the rod read returned the main-
        -- hand weapon, so their "rod" is meaningless: move those patterns to
        -- rod 0 ("any rod", used as a fallback by learn_lookup), merging.
        if (tonumber(t.version) or 1) < 2 then
            local moved = {}
            for k, sig in pairs(t.sigs) do
                local kind, zone, _, size, move, delay = k:match('^(%a)|(%-?%d+)|(%-?%d+)|(%-?%d+)|(%-?%d+)|(%-?%d+)$')
                local nk = kind and string.format('%s|%s|0|%s|%s|%s', kind, zone, size, move, delay) or k
                local dst = moved[nk]
                if not dst then dst = {}; moved[nk] = dst end
                for id, e in pairs(sig) do
                    local d = dst[id]
                    if not d then dst[id] = { n = e.n or 0, smin = e.smin or 0, smax = e.smax or 0, name = e.name }
                    else
                        d.n = d.n + (e.n or 0)
                        d.smin = math.min(d.smin, e.smin or d.smin)
                        d.smax = math.max(d.smax, e.smax or d.smax)
                    end
                end
            end
            db.sigs = moved
            return db, true
        end
        return db, false
    end
    return nil
end

local function learn_load()
    if learn.loaded then return end
    learn.loaded = true
    local db, migrated = learn_read_file(LEARN_FILE)
    learn.db = db or { version = 2, catches = 0, sigs = {} }
    if migrated then learn.dirty = true end
end

local function learn_serialize(db)
    local keys = {}
    for k in pairs(db.sigs) do keys[#keys + 1] = k end
    table.sort(keys)
    local out = {
        '-- data/fish_learned.lua -- written by Codex Fishing (catch learning).',
        '-- Key: kind|zone|rod|size|move|delay -> caught id (monsters: name) -> catches and starting-stamina range.',
        'return {',
        '    version = 2,',
        string.format('    catches = %d,', db.catches or 0),
        '    sigs = {',
    }
    for _, k in ipairs(keys) do
        out[#out + 1] = string.format('        [%q] = {', k)
        local ids = {}
        for id in pairs(db.sigs[k]) do ids[#ids + 1] = id end
        table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
        for _, id in ipairs(ids) do
            local e = db.sigs[k][id]
            local idtxt = (type(id) == 'number') and string.format('%d', id) or string.format('%q', tostring(id))
            out[#out + 1] = string.format('            [%s] = { n = %d, smin = %d, smax = %d, name = %q },',
                idtxt, e.n or 0, e.smin or 0, e.smax or 0, tostring(e.name or ''))
        end
        out[#out + 1] = '        },'
    end
    out[#out + 1] = '    },'
    out[#out + 1] = '}'
    return table.concat(out, '\n') .. '\n'
end

-- Disk writes for catch learning; called from M.render and M.unload.
local function learn_flush(force)
    if not learn.dirty and #learn.log_queue == 0 then return end
    local now = os.clock()
    if not force and (now - learn.last_write) < LEARN_SAVE_SECS then return end
    learn.last_write = now
    local base = (addon and addon.path) or ''
    if learn.dirty and learn.db then
        learn.dirty = false
        pcall(function()
            local f = io.open(base .. LEARN_FILE, 'w')
            if f then f:write(learn_serialize(learn.db)); f:close() end
        end)
    end
    if #learn.log_queue > 0 then
        local queued = learn.log_queue
        learn.log_queue = {}
        pcall(function()
            local path = base .. CATCH_LOG_FILE
            -- Count the rows already in the file once (first write this load).
            local exists = false
            if not learn.log_counts then
                learn.log_counts = {}
                local rf = io.open(path, 'r')
                if rf then
                    exists = true
                    for row in rf:lines() do
                        local fields = {}
                        for fld in (row .. ','):gmatch('([^,]*),') do fields[#fields + 1] = fld end
                        local kind, cid = fields[5], fields[17]
                        if kind and cid and kind ~= 'kind' then
                            local nm = (fields[18] or ''):gsub('^"', ''):gsub('"$', '')
                            local id = catch_log_ident(kind, cid, nm)
                            learn.log_counts[id] = (learn.log_counts[id] or 0) + 1
                        end
                    end
                    rf:close()
                end
            else
                local rf = io.open(path, 'r'); if rf then exists = true; rf:close() end
            end
            local lines = {}
            for _, q in ipairs(queued) do
                local c = learn.log_counts[q.ident] or 0
                if c < CATCH_LOG_MAX then
                    learn.log_counts[q.ident] = c + 1
                    lines[#lines + 1] = q.line
                end
            end
            if #lines == 0 then return end
            local f = io.open(path, 'a')
            if f then
                if not exists then f:write(CATCH_LOG_HEADER, '\n') end
                f:write(table.concat(lines, '\n'), '\n')
                f:close()
            end
        end)
    end
end

local function learn_key(kind, zone, rod, size, move, delay)
    return string.format('%s|%d|%d|%d|%d|%d', kind, zone or 0, rod or 0, size or 0, move or 0, delay or 0)
end

-- Stamina window a recorded fish can start at (see header).
local function learn_fits(e, stam)
    local lo = math.floor((e.smax or 0) * 0.95 / 1.05) - 2
    local hi = math.ceil((e.smin or 0) * 1.05 / 0.95) + 2
    return stam >= lo and stam <= hi
end

-- Snapshot the hook that just started (called right after bar_begin).
local function learn_snapshot()
    if not learn_on() then learn.pending = nil; return end
    local zone, rod, bait = 0, 0, 0
    pcall(function() zone = current_zone() end)
    rod  = equipped_rod_id() or 0
    bait = equipped_bait_id() or 0
    learn.pending = {
        zone = zone, rod = rod, bait = bait,
        size = (bar.sense and (bar.sense % 2 == 1)) and 1 or 0,
        stam = bar.max or 0, move = bar.move or 0, delay = bar.delay or 0,
        regen = bar.regen or 0, dmg = bar.dmg or 0, heal = bar.heal or 0,
        time = bar.time or 0, sense = bar.sense or 0, special = bar.special or 0,
        chat_kind = bar.chat_kind, skill = tonumber(cfg and cfg.fish_skill) or 0,
        outcome = nil, ended_at = nil,
        hook_kind = hook_kind(),
    }
    ldbg('hook: kind=%s chat=%s zone=%d rod=%d stam=%d move=%d delay=%d size=%d',
        tostring(learn.pending.hook_kind), tostring(bar.chat_kind), zone, rod, bar.max or 0,
        bar.move or 0, bar.delay or 0, learn.pending.size)
end

local function learn_on_fight_end(outcome)
    local p = learn.pending
    if p and not p.ended_at then
        p.outcome  = outcome
        p.ended_at = os.clock()
        ldbg('fight end: %s', tostring(outcome))
    end
end

local function item_name_from_resources(id)
    local name = nil
    pcall(function()
        local it = AshitaCore:GetResourceManager():GetItemById(id)
        if it and it.Name then name = it.Name[1] end
    end)
    return name
end

-- Display name of a caught item or bait, or nil.
function M.item_name(id)
    local info = M.fish_info(id)
    return (info and info.name) or item_name_from_resources(id)
end

local learn_record   -- defined below (shared by catch packets and monster spawns)

-- Verified catch: the caught id for the hook in learn.pending.
local function learn_on_catch(caught_id)
    local p = learn.pending
    if not learn_on() or not p or not caught_id or caught_id <= 0 then return end
    if p.outcome ~= 'caught' or not p.ended_at or (os.clock() - p.ended_at) > AWAIT_SECS then return end
    if p.zone == 0 or p.stam <= 0 then learn.pending = nil; return end
    learn.pending = nil                                  -- one catch per hook

    local info = M.fish_info(caught_id)
    local kind
    if info then kind = ((info.is_item or 0) ~= 0) and 'I' or 'F'
    else kind = (p.chat_kind == 'item') and 'I' or 'F' end
    local name = (info and info.name) or item_name_from_resources(caught_id) or ('#' .. caught_id)
    learn_record(p, kind, caught_id, name, caught_id)
    ldbg('recorded %s %s (id %d)', kind == 'I' and 'item' or 'fish', name, caught_id)
end

-- Monster watch (see header). Your name and your party's, lowercased.
local function learn_party_names()
    local me, set = '', {}
    pcall(function()
        local party = AshitaCore:GetMemoryManager():GetParty()
        for i = 0, 5 do
            local nm = tostring(party:GetMemberName(i) or ''):gsub('%z', '')
            if nm ~= '' then
                set[nm:lower()] = true
                if i == 0 then me = nm:lower() end
            end
        end
    end)
    return me, set
end

-- "<you> caught a monster!": the pending hook was a monster.
local function learn_on_monster_caught()
    if not learn_on() then return end
    local p = learn.pending
    if not p or (p.ended_at and (os.clock() - p.ended_at) > AWAIT_SECS) then
        ldbg('caught a monster, but no recent hook to attach it to (nothing recorded)')
        return
    end
    learn.pending = nil
    if p.zone == 0 or p.stam <= 0 then return end
    learn.mob_watch = { p = p, until_t = os.clock() + MOB_WATCH_SECS, actor_at = -100 }
    ldbg('caught a monster: watching chat for the first thing you damage (%ds)', MOB_WATCH_SECS)
end

-- Every chat line while a watch is open (raw text: keeps the mob's real
-- capitalisation and the line breaks inside "casts X. / The Y takes N").
local function learn_watch_chat(raw)
    local w = learn.mob_watch
    if not w then return end
    local now = os.clock()
    if now > w.until_t then
        learn.mob_watch = nil
        ldbg('monster watch ended: you damaged nothing in %ds (nothing recorded)', MOB_WATCH_SECS)
        return
    end
    local me, party = learn_party_names()
    if me == '' then return end
    local s = tostring(raw or ''):gsub('\x1e.', ''):gsub('\x1f.', ''):gsub('\x7f.', '')
    s = s:gsub('[\7\r]', '\n'):gsub('[%z\1-\9\11-\31]', '')
    for seg in s:gmatch('[^\n]+') do
        seg = seg:gsub('%[%d+:%d+:?%d*%]', ''):gsub('^%s+', ''):gsub('%s+$', '')
        local low = seg:lower()
        local target = nil
        if low:sub(1, #me + 1) == me .. ' ' or low:sub(1, #me + 2) == me .. "'s" then
            -- your own action line: melee / ranged hits name the target directly
            target = seg:match(' hits (.-) for %d+ points? of damage')
                  or seg:match('pummeling (.-) for %d+ points? of damage')
            w.actor_at = now
        end
        if not target and (now - w.actor_at) <= MOB_ACTOR_SECS then
            target = seg:match('^(.-) takes %d+ points? of damage')
        end
        if target then
            target = target:gsub('^[Tt]he ', '')
            if target ~= '' and not party[target:lower()] then
                learn.mob_watch = nil
                learn_record(w.p, 'M', target, target, 0)
                ldbg('recorded monster %s (you damaged it)', target)
                return
            end
        end
    end
end

-- From M.render: close an expired watch (for the debug message).
local function learn_mob_expire()
    local w = learn.mob_watch
    if w and os.clock() > w.until_t then
        learn.mob_watch = nil
        ldbg('monster watch ended: you damaged nothing in %ds (nothing recorded)', MOB_WATCH_SECS)
    end
end

-- Add one verified catch (fish/item by id, monster by name) to the table.
learn_record = function(p, kind, idkey, name, caught_id)
    learn_load()
    local key = learn_key(kind, p.zone, p.rod, p.size, p.move, p.delay)
    local sig = learn.db.sigs[key]
    if not sig then sig = {}; learn.db.sigs[key] = sig end
    local e = sig[idkey]
    if not e then e = { n = 0, smin = p.stam, smax = p.stam, name = name }; sig[idkey] = e end
    e.n = e.n + 1
    if p.stam < e.smin then e.smin = p.stam end
    if p.stam > e.smax then e.smax = p.stam end
    e.name = name
    learn.db.catches = (learn.db.catches or 0) + 1
    learn.dirty = true

    -- Tell the player the moment a hook pattern becomes certain.
    if e.n == learn_confirm_n() then
        local rivals = 0
        for id, o in pairs(sig) do
            if id ~= idkey and learn_fits(o, p.stam) then rivals = rivals + 1 end
        end
        if rivals == 0 then
            print(string.format('[Codex] Fishing: %s is now confirmed for this hook (%d catches).', name, e.n))
        end
    end

    if cfg and cfg.fish_learn_log ~= false then
        learn.log_queue[#learn.log_queue + 1] = { ident = catch_log_ident(kind, caught_id, name), line = string.format('%s,%d,%d,%d,%s,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%.1f,%d,"%s"',
            os.date('%Y-%m-%d %H:%M:%S'), p.zone, p.rod, p.bait, kind, p.size, p.stam, p.move, p.delay,
            p.regen, p.dmg, p.heal, p.time, p.sense, p.special, p.skill, caught_id, (tostring(name):gsub('"', "'"))) }
    end
end

-- Learned answer for the current hook. kind = 'F' or 'I'.
-- Returns status ('confirmed' | 'likely' | nil), id, name, catches.
local function learn_lookup(kind)
    if not learn_on() or not bar.active or (bar.max or 0) <= 0 then return nil end
    learn_load()
    local zone = 0
    pcall(function() zone = current_zone() end)
    local size = (bar.sense and (bar.sense % 2 == 1)) and 1 or 0
    local rod  = equipped_rod_id() or 0
    local sig  = learn.db.sigs[learn_key(kind, zone, rod, size, bar.move or 0, bar.delay or 0)]
    if not sig and rod ~= 0 then
        sig = learn.db.sigs[learn_key(kind, zone, 0, size, bar.move or 0, bar.delay or 0)]   -- older "any rod" data
    end
    if not sig then return nil end
    local hit, hit_id, fits = nil, nil, 0
    for id, e in pairs(sig) do
        if learn_fits(e, bar.max) then fits = fits + 1; hit, hit_id = e, id end
    end
    if fits ~= 1 then return nil end
    if hit.n >= learn_confirm_n() then return 'confirmed', hit_id, hit.name, hit.n end
    return 'likely', hit_id, hit.name, hit.n
end

-- For the config tab: total catches recorded, hook patterns, confirmed ones.
function M.learn_stats()
    learn_load()
    local sigs, confirmed = 0, 0
    local need = learn_confirm_n()
    local function window(e)
        return math.floor((e.smax or 0) * 0.95 / 1.05) - 2, math.ceil((e.smin or 0) * 1.05 / 0.95) + 2
    end
    for _, sig in pairs(learn.db.sigs) do
        sigs = sigs + 1
        for id, e in pairs(sig) do
            if e.n >= need then
                -- counts only if no other fish under this pattern can start
                -- at the same stamina (otherwise it can never be confirmed)
                local lo, hi = window(e)
                local clash = false
                for oid, o in pairs(sig) do
                    if oid ~= id then
                        local olo, ohi = window(o)
                        if lo <= ohi and olo <= hi then clash = true; break end
                    end
                end
                if not clash then confirmed = confirmed + 1 end
            end
        end
    end
    return learn.db.catches or 0, sigs, confirmed
end

-- Export / import of the learned data (config panel buttons). The export is
-- a copy of fish_learned.lua named LEARN_EXPORT_FILE in the same data folder;
-- import reads that file and MERGES it in: new patterns and fish are added,
-- and for one already known the stamina range is widened and the catch count
-- becomes the larger of the two (so importing your own export twice does not
-- inflate anything). Both return ok, message.
local LEARN_EXPORT_FILE = 'data\\fish_learned_export.lua'

function M.learn_export()
    learn_load()
    local path = ((addon and addon.path) or '') .. LEARN_EXPORT_FILE
    local f = io.open(path, 'w')
    if not f then return false, 'could not write ' .. LEARN_EXPORT_FILE end
    f:write(learn_serialize(learn.db))
    f:close()
    local n_sig = 0
    for _ in pairs(learn.db.sigs) do n_sig = n_sig + 1 end
    print(string.format('[Codex] Fishing: exported %d catches (%d patterns) to %s', learn.db.catches or 0, n_sig, LEARN_EXPORT_FILE))
    return true, string.format('exported %d catches', learn.db.catches or 0)
end

function M.learn_import()
    learn_load()
    local src = learn_read_file(LEARN_EXPORT_FILE)
    if not src then
        print('[Codex] Fishing: import failed, no readable ' .. LEARN_EXPORT_FILE .. ' found')
        return false, 'no readable export file in data'
    end
    local added, updated = 0, 0
    for k, isig in pairs(src.sigs) do
        if type(k) == 'string' and type(isig) == 'table' then
            local sig = learn.db.sigs[k]
            if not sig then sig = {}; learn.db.sigs[k] = sig end
            for id, e in pairs(isig) do
                if type(e) == 'table' then
                    local n, lo, hi = tonumber(e.n) or 0, tonumber(e.smin) or 0, tonumber(e.smax) or 0
                    local d = sig[id]
                    if not d then
                        sig[id] = { n = n, smin = lo, smax = hi, name = e.name or tostring(id) }
                        added = added + 1
                    else
                        local was = d.n .. '|' .. d.smin .. '|' .. d.smax
                        if n > d.n then d.n = n end
                        if lo > 0 and lo < d.smin then d.smin = lo end
                        if hi > d.smax then d.smax = hi end
                        if (d.n .. '|' .. d.smin .. '|' .. d.smax) ~= was then updated = updated + 1 end
                    end
                end
            end
        end
    end
    local total = 0
    for _, sig in pairs(learn.db.sigs) do for _, e in pairs(sig) do total = total + (e.n or 0) end end
    learn.db.catches = total
    learn.dirty = true
    print(string.format('[Codex] Fishing: imported %s: %d new, %d updated', LEARN_EXPORT_FILE, added, updated))
    return true, string.format('imported: %d new, %d updated', added, updated)
end

-- Identify the hooked fish from the current bar stats, restricted to `zone`.
-- Returns a de-duped candidate list { {id,name}, ... } and a label string.
local function identify_fish(zone, want_items)
    local zinfo = M.zone_pool(zone)
    if not zinfo or not zinfo.fish then return nil, nil end
    local db = load_fish_db()
    if not db then return nil, nil end

    local pkt_move  = bar.move or 0
    local pkt_delay = bar.delay or 0
    local pkt_dmg   = bar.dmg or 0
    local pkt_stam  = bar.max or 0   -- starting stamina (== fish max HP)
    -- Size: the hook-type chat line is authoritative (small vs large fish);
    -- fall back to the angler_sense low bit (0 -> small, 1 -> large).
    local pkt_size
    if bar.chat_kind == 'fish_large' then
        pkt_size = 1
    elseif bar.chat_kind == 'fish_small' then
        pkt_size = 0
    else
        pkt_size = (bar.sense and (bar.sense % 2 == 1)) and 1 or 0
    end

    -- Stamina is floor( rand(95..105) * ((floor(mult*cap)+36)//2) ) where cap
    -- is the FISH's level cap (not the player's) and mult = 1 + 0.1*(count-1).
    -- So stamina sits in a cap-specific band that separates fish of very
    -- different level even when move/delay collide (e.g. Black Sole vs
    -- Bluetail). Widening across many hook counts would re-merge those bands,
    -- so we match a SPECIFIC count: count 1 first (the overwhelmingly common
    -- case and the one that keeps bands disjoint), widening only if needed.
    --
    -- The effective cap saturates at STAM_CAP: real starting-stamina samples
    -- show fish above this (Gugrusaurus skill 140, Ryugu Titan 150, ...) all
    -- top out at the same band as ~132, so we clamp here. Fish at or below it
    -- are unaffected. Without this they'd land below their (too-high) predicted
    -- band and fall out of detection as "Unknown".
    local STAM_CAP = 132
    local function stam_band(cap, count)
        cap            = math.min(cap, STAM_CAP)
        local mult     = 1.0 + 0.1 * (count - 1)
        local modskill = math.floor(mult * cap)
        local inner    = math.floor((modskill + 36) / 2)
        return 95 * inner - 2, 105 * inner + 2     -- small slack for rounding
    end
    local function stam_ok(cap, count)
        if not cap or cap <= 0 then return true end       -- unknown cap: don't filter
        if not pkt_stam or pkt_stam <= 0 then return true end
        local lo, hi = stam_band(cap, count)
        return pkt_stam >= lo and pkt_stam <= hi
    end

    -- NOTE: difficulty is intentionally NOT used to match. Observed arrow
    -- damage does not follow difficulty = dmg*5/atk -- it varies with rod and
    -- skill, and even between hooks of the same fish -- so deriving a difficulty
    -- from it rejected correct fish (e.g. Titanictus deals 672 -> "168", which
    -- matches nothing) and produced false Unknowns. Size + move + delay +
    -- stamina already identify every fish in every zone uniquely, so the arrow
    -- damage is captured for diagnostics only, not used as a gate.

    -- Equipped bait gates which fish can be on the line: a fish only bites a
    -- bait the server has an affinity row for. If we can read the bait and it's
    -- in the table, restrict candidates to fish that bite it. If bait is
    -- unknown (no ammo, unreadable, or not a fishing bait), skip this filter.
    -- Bait affinity is fish-specific, so it is NOT applied when matching items.
    local bait_set = nil
    if not want_items then
        local baitdb = load_bait_affinity()
        local bid = equipped_bait_id()
        if baitdb and bid and baitdb[bid] then bait_set = baitdb[bid] end
    end

    -- Match tiers. `window` widens the move/delay tolerance (rod bonus / count
    -- inflation); `scount` is the hook count used for the stamina band.
    local function collect(window, scount)
        local out = {}
        for _, fid in ipairs(zinfo.fish) do
            local info = db[fid]
            local type_ok = info and (((info.is_item or 0) ~= 0) == (want_items == true))
            if info and type_ok and (bait_set == nil or bait_set[fid]) then
                local size_ok = ((info.size or 0) == pkt_size)
                local base_move  = math.min(15, info.move or 0)
                local base_delay = math.min(15, info.delay or 0)
                local move_ok  = (pkt_move  >= base_move)  and ((pkt_move  - base_move)  <= window or base_move  >= 15)
                local delay_ok = (pkt_delay >= base_delay) and ((pkt_delay - base_delay) <= window or base_delay >= 15)
                local sm_ok    = stam_ok(info.skill, scount)
                if size_ok and move_ok and delay_ok and sm_ok then
                    out[#out+1] = { id = fid, name = info.name }
                end
            end
        end
        return out
    end

    -- Tightest first: exact move/delay, stamina band at count 1. Then relax
    -- the move/delay window, then allow higher hook counts for the stamina
    -- band (multi-hook spots), so we never lose a match while keeping the
    -- common case maximally precise.
    local cands = collect(0, 1)
    if #cands == 0 then cands = collect(3, 1) end
    if #cands == 0 then
        for sc = 2, 10 do
            cands = collect(3, sc)
            if #cands > 0 then break end
        end
    end
    if #cands == 0 then
        -- Hook diagnostic (/fsh hookdebug): only on an actual "Unknown". Append
        -- a neatly-formatted block to data\Fish_debug.txt showing the raw packet
        -- stats and, for every same-size pool fish, which gate rejected it, so a
        -- mis-set value (the usual cause of an unexpected Unknown) is obvious.
        if M._hook_debug and not want_items then
            local function mark(b) return b and 'ok' or 'FAIL' end
            local zname = (zinfo and zinfo.name) or '?'
            local L = {}
            L[#L+1] = string.rep('=', 74)
            L[#L+1] = string.format('%s   UNKNOWN HOOK', os.date('%Y-%m-%d %H:%M:%S'))
            L[#L+1] = string.format('Zone %d (%s)', zone or 0, zname)
            L[#L+1] = string.format('Packet:  size=%d  move=%d  delay=%d  dmg=%d  stam=%d',
                pkt_size, pkt_move, pkt_delay, pkt_dmg, pkt_stam)
            L[#L+1] = string.rep('-', 74)
            L[#L+1] = string.format('%-20s %-6s %-6s %-6s %-15s',
                'Candidate', 'move', 'delay', 'stam', 'band(cnt1)')
            local shown = 0
            for _, fid in ipairs(zinfo.fish) do
                local info = db[fid]
                if info and (info.is_item or 0) == 0 and (info.size or 0) == pkt_size then
                    local bm = math.min(15, info.move or 0)
                    local bd = math.min(15, info.delay or 0)
                    local move_ok  = (pkt_move  >= bm) and ((pkt_move  - bm) <= 3 or bm >= 15)
                    local delay_ok = (pkt_delay >= bd) and ((pkt_delay - bd) <= 3 or bd >= 15)
                    local sm_ok    = stam_ok(info.skill, 1)
                    local lo, hi   = stam_band(info.skill, 1)
                    L[#L+1] = string.format('%-20s %-6s %-6s %-6s %-15s',
                        tostring(info.name):sub(1, 20), mark(move_ok), mark(delay_ok),
                        mark(sm_ok), string.format('%d-%d', lo, hi))
                    shown = shown + 1
                end
            end
            if shown == 0 then L[#L+1] = '(no same-size fish in this zone pool)' end
            L[#L+1] = ''
            local text = table.concat(L, '\n') .. '\n'
            local wrote = false
            pcall(function()
                local path = ((addon and addon.path) or '') .. 'data\\Fish_debug.txt'
                local exists = false
                local rf = io.open(path, 'r'); if rf then exists = true; rf:close() end
                local f = io.open(path, 'a')
                if f then
                    if not exists then
                        f:write('Codex Fishing -- Unknown-hook diagnostic log\n')
                        f:write('Each block lists the raw 0x115 packet stats for a hook that did not\n')
                        f:write('identify, then every same-size fish in the zone pool and which match\n')
                        f:write('gate rejected it. A fish identifies only when move, delay, and stam\n')
                        f:write('are all "ok"; "FAIL" marks the gate(s) that excluded it.\n\n')
                    end
                    f:write(text); f:close(); wrote = true
                end
            end)
            print(string.format('[Codex] Unknown hook %s data\\Fish_debug.txt (zone %d, stam %d).',
                wrote and 'logged to' or '(could not write)', zone or 0, pkt_stam))
        end
        return nil, nil
    end

    local seen, uniq = {}, {}
    for _, c in ipairs(cands) do
        if not seen[c.name] then seen[c.name] = true; uniq[#uniq+1] = c end
    end

    -- If we've learned what this exact signature turned out to be, and that id
    -- is one of the current candidates, collapse to it (resolves ties from
    -- experience). We never invent a name outside the matched candidate set.
    if #uniq > 1 then
        local lid = learned_get(zone)
        if lid then
            for _, c in ipairs(uniq) do
                if c.id == lid then
                    return { c }, c.name
                end
            end
        end
    end

    -- Soft rod tiebreaker: the equipped rod's known catch list (community data)
    -- can narrow a tie. It is INCOMPLETE, so we only use it to drop candidates
    -- when at least one survivor remains -- never to empty the set or exclude a
    -- fish outright. This safely sharpens ties without risking a wrong "Unknown".
    if #uniq > 1 and RODFISH_DB then
        local rid = equipped_rod_id()
        local rset = rid and RODFISH_DB[rid]
        if rset then
            local kept = {}
            for _, c in ipairs(uniq) do
                if rset[c.id] then kept[#kept+1] = c end
            end
            if #kept > 0 and #kept < #uniq then uniq = kept end
        end
    end

    local label
    if #uniq == 1 then
        label = uniq[1].name
    else
        -- Show every candidate name (the bar's font auto-shrinks to fit). We no
        -- longer collapse to "N possible" -- the player wants to see the actual
        -- tie list, however many there are.
        local names = {}
        for _, c in ipairs(uniq) do names[#names+1] = c.name end
        label = table.concat(names, ' / ')
    end
    return uniq, label
end

-- Identify for the current zone; cached per fight (recomputed each new hook).
-- `want_items` true matches the zone's item pool instead of its fish pool.
-- Static match, refined by catch learning: a CONFIRMED learned catch wins
-- outright; a 'likely' one (seen, but fewer catches than the confirm count)
-- only collapses a tie that contains it, or names the hook "Name?" when the
-- static data finds nothing. Returns label, confirmed.
local function identify_learned(zone, want_items)
    local st, lid, lname = learn_lookup(want_items and 'I' or 'F')
    if st == 'confirmed' then return lname, true end
    local uniq, label = identify_fish(zone, want_items)
    if st == 'likely' then
        if uniq and #uniq > 1 then
            for _, c in ipairs(uniq) do
                if c.id == lid then return c.name, false end
            end
        elseif not uniq then
            return lname .. '?', false
        end
    end
    return label, false
end

function M.identify_current(want_items)
    if not bar.active then return nil end
    if want_items then
        if bar.item_ident_done then return bar.item_ident_label, bar.item_ident_confirmed end
        bar.item_ident_done = true
        local zone = 0
        pcall(function() zone = current_zone() end)
        bar.item_ident_label, bar.item_ident_confirmed = identify_learned(zone, true)
        return bar.item_ident_label, bar.item_ident_confirmed
    end
    if bar.ident_done then return bar.ident_label, bar.ident_confirmed end
    bar.ident_done = true
    -- A keen angler's sense message names the exact fish with certainty.
    if M._keen_name then
        bar.ident_label = M._keen_name
        bar.ident_confirmed = true
        return bar.ident_label, true
    end
    local zone = 0
    pcall(function() zone = current_zone() end)
    bar.ident_label, bar.ident_confirmed = identify_learned(zone, false)
    return bar.ident_label, bar.ident_confirmed
end

-- Identify the hooked monster by matching the zone's fishable-monster list on
-- the same signals we use for fish: stamina band (monster stamina comes from
-- its level, level + 36 over 2 then x ~100), move, delay, and required bait if
-- known. Returns a label (single name / "A / B" / "N possible") or nil.
local identify_monster_static

function M.identify_monster()
    if not bar.active then return nil end
    if bar.mob_ident_done then return bar.mob_ident_label, bar.mob_ident_confirmed end
    bar.mob_ident_done = true
    bar.mob_ident_confirmed = false
    local st, lname = learn_lookup('M')
    if st == 'confirmed' then
        bar.mob_ident_label, bar.mob_ident_confirmed = lname, true
        return lname, true
    end
    local label, names = identify_monster_static()
    if st == 'likely' then
        if names and #names > 1 then
            for _, n in ipairs(names) do
                if n == lname then label = lname; break end
            end
        elseif not label then
            label = lname .. '?'
        end
    end
    bar.mob_ident_label = label
    return label, false
end

-- Built-in monster match (zone fishable-monster list). Returns label and the
-- de-duped name list.
identify_monster_static = function()
    local zone = 0
    pcall(function() zone = current_zone() end)
    local list = MOBS_DB and MOBS_DB[zone]
    if not list then return nil end

    local pkt_move  = bar.move or 0
    local pkt_delay = bar.delay or 0
    local stam      = bar.max or 0
    if stam <= 0 then return nil end

    -- Reverse the stamina formula to an implied level, then band it.
    local function level_band(level)
        local inner = math.floor((level + 36) / 2)
        return 95 * inner - 2, 105 * inner + 2
    end

    local bid = equipped_bait_id()
    local exact, loose = {}, {}
    for _, mob in ipairs(list) do
        local lo, hi = level_band(mob.level)
        if stam >= lo and stam <= hi then
            -- Bait gate: if the monster needs a specific bait and we can read
            -- the equipped bait, require a match. Skip the gate if bait unknown.
            local bait_ok = true
            if mob.bait and mob.bait ~= 0 and bid then bait_ok = (bid == mob.bait) end
            if bait_ok then
                if mob.move == pkt_move and mob.delay == pkt_delay then
                    exact[#exact+1] = mob.name
                elseif math.abs(mob.move - pkt_move) <= 3 and math.abs(mob.delay - pkt_delay) <= 3 then
                    loose[#loose+1] = mob.name
                end
            end
        end
    end
    local pick = (#exact > 0) and exact or loose
    -- de-dup names
    local seen, uniq = {}, {}
    for _, n in ipairs(pick) do if not seen[n] then seen[n] = true; uniq[#uniq+1] = n end end

    local label
    if #uniq == 1 then label = uniq[1]
    elseif #uniq >= 2 then label = table.concat(uniq, ' / ')   -- show all (font shrinks)
    else label = nil end
    return label, uniq
end

-- Base-independent monster heuristic, used only when the hook offset could NOT
-- classify the catch (unknown/wrong zone base, or a monster that sent no hook
-- message). A fishable monster is always reeled as LARGE, and its stats match
-- neither a fish nor an item in the zone pool. Requiring "large + matches
-- nothing in either pool" keeps this from misfiring on a normal unidentified
-- fish/item (those still resolve through the regular paths first). We also
-- require a non-trivial stamina so a half-populated fight can't trip it.
function M.looks_like_monster()
    if not bar.active or (bar.max or 0) < 200 then return false end
    -- Monsters hook large; size bit is the low bit of the sense byte.
    local is_large = bar.sense and (bar.sense % 2 == 1)
    if not is_large then return false end
    local zone = 0
    pcall(function() zone = current_zone() end)
    -- If it matches any fish OR any item in the zone, it is not a monster.
    if M.identify_current(false) then return false end
    if M.identify_current(true)  then return false end
    return true
end

-- Angler's "feeling" for the current hook. The server's true FISHINGSENSETYPE
-- (Good/Bad/Terrible) is never sent to the client, but it is driven by the
-- player's skill relative to the fish's level cap: the dominant risk term is
-- lowSkillChance = (maxSkill - (skill + 7)) * 0.8 when skill+7 < maxSkill. We
-- recover the fish's cap from the starting stamina:
--   stamina ~= rand(95..105) * ((cap + 36) // 2)  ->  cap ~= stamina/50 - 36.
-- Then mirror the server thresholds: comfortably skilled = Good, moderately
-- under = Bad, far under = Terrible. Returns label, r, g, b (or nil).
function M.feeling_current()
    if not bar.active or (bar.max or 0) <= 0 then return nil end
    local skill = tonumber(cfg.fish_skill) or 0
    if skill <= 0 then return nil end                 -- unknown skill: no guess
    -- Reverse the stamina formula for the implied cap (mid-range factor 100).
    local cap = bar.max / 50.0 - 36.0
    if cap < 1 then cap = 1 end
    -- Server's low-skill risk kicks in when skill + 7 < cap.
    local deficit = cap - (skill + 7)
    if deficit <= 0 then
        return 'Good', 0.45, 0.92, 0.50
    end
    local risk = deficit * 0.8                         -- ~ server lowSkillChance
    if risk < 25 then
        return 'Bad', 1.00, 0.62, 0.25
    end
    return 'Terrible', 0.95, 0.30, 0.30
end

------------------------------------------------------------
-- BAR RENDER  (separate window; independent of the info window)
------------------------------------------------------------
------------------------------------------------------------
-- Fishing bar text/color helpers, defined once instead of as new closures
-- every frame. render_bar sets bar_dt (draw list, font, size, ratio, bar
-- width) before using them. Buffers are reused, so nothing is allocated
-- per call.
------------------------------------------------------------
local bar_dt = { dl = nil, font = nil, fs = 0, fr = 1, width = 300 }
local bar_p, bar_c, bar_d = { 0, 0 }, { 0, 0, 0, 0 }, { 0, 0 }

local function bar_txt(s, r, g, b, a)
    local st = bar_dt
    local x, y = imgui.GetCursorScreenPos()
    bar_p[1] = x; bar_p[2] = y
    bar_c[1] = r; bar_c[2] = g; bar_c[3] = b; bar_c[4] = a or 1.0
    st.dl:AddText(st.font, st.fs, bar_p, imgui.GetColorU32(bar_c), s)
    local w = imgui.CalcTextSize(s)
    bar_d[1] = w * st.fr; bar_d[2] = st.fs
    imgui.Dummy(bar_d)
end

-- Draw text right-aligned within `box_w` pixels from the cursor's x.
local function bar_txt_right(s, box_w, r, g, b, a)
    local st = bar_dt
    local x, y = imgui.GetCursorScreenPos()
    local w = imgui.CalcTextSize(s) * st.fr
    bar_p[1] = x + math.max(0, box_w - w); bar_p[2] = y
    bar_c[1] = r; bar_c[2] = g; bar_c[3] = b; bar_c[4] = a or 1.0
    st.dl:AddText(st.font, st.fs, bar_p, imgui.GetColorU32(bar_c), s)
    bar_d[1] = box_w; bar_d[2] = st.fs
    imgui.Dummy(bar_d)
end

-- Draw text that never runs past `box_w` (defaults to the bar width).
-- A label that fits is drawn at the normal size; one that is too wide
-- (including a long multi-candidate tie list like "A / B / C / D") is
-- shrunk just enough to fit on a single line. The font scales down as
-- far as needed, so the text always stays inside the bar regardless of
-- how many candidates there are.
local MIN_LINE_H = 0.40  -- floor for the reserved row height only, so a
                         -- heavily shrunk line still gets clean spacing.
local function bar_txt_fit(s, r, g, b, box_w)
    local st = bar_dt
    local fs = st.fs
    box_w = box_w or st.width
    local x, y = imgui.GetCursorScreenPos()
    local w = imgui.CalcTextSize(s) * st.fr
    local sz = fs
    if w > box_w and w > 0 then
        -- Fit to a hair under the bar (2%, min 3px) so the final glyph
        -- clears the edge even when text measurement is a touch
        -- optimistic versus what actually renders.
        local target = box_w - math.max(3, box_w * 0.02)
        sz = fs * (target / w)
    end
    bar_p[1] = x; bar_p[2] = y
    bar_c[1] = r; bar_c[2] = g; bar_c[3] = b; bar_c[4] = 1.0
    st.dl:AddText(st.font, sz, bar_p, imgui.GetColorU32(bar_c), s)
    bar_d[1] = math.min(w, box_w); bar_d[2] = math.max(sz, fs * MIN_LINE_H)
    imgui.Dummy(bar_d)
end

-- Header name. A confirmed name (catch learning or keen sense) gets a small
-- check mark drawn at the right end of the line, and the text is fitted to
-- leave room for it.
local bar_ck_a, bar_ck_b, bar_ck_c = { 0, 0 }, { 0, 0 }, { 0, 0 }
local BAR_CHECK_COL = { 0.45, 1.00, 0.60, 1.0 }
local function bar_name(s, r, g, b, confirmed)
    local st = bar_dt
    if not confirmed then bar_txt_fit(s, r, g, b); return end
    local x, y = imgui.GetCursorScreenPos()
    local fs = st.fs
    local ck = fs * 0.9
    bar_txt_fit(s, r, g, b, st.width - ck - 4)
    local cx, cy = x + st.width - ck, y + fs * 0.15
    bar_ck_a[1], bar_ck_a[2] = cx,             cy + ck * 0.50
    bar_ck_b[1], bar_ck_b[2] = cx + ck * 0.35, cy + ck * 0.85
    bar_ck_c[1], bar_ck_c[2] = cx + ck * 0.95, cy + ck * 0.10
    local col = imgui.GetColorU32(BAR_CHECK_COL)
    st.dl:AddLine(bar_ck_a, bar_ck_b, col, 2.0)
    st.dl:AddLine(bar_ck_b, bar_ck_c, col, 2.0)
end

-- Smoothly map a 0..1 "fullness" to green (1.0) -> yellow -> red (0.0).
-- Used by both the stamina and timer bars so they share one look.
local function bar_grad(p)
    if p < 0 then p = 0 elseif p > 1 then p = 1 end
    local r, g
    if p > 0.5 then
        r = (1.0 - p) * 2.0   -- green -> yellow over [1.0 .. 0.5]
        g = 1.0
    else
        r = 1.0               -- yellow -> red over [0.5 .. 0.0]
        g = p * 2.0
    end
    return r * 0.95, g * 0.92, 0.30
end

-- Timer gradient: blue (full) -> yellow (mid) -> red (empty).
local function bar_grad_time(p)
    if p < 0 then p = 0 elseif p > 1 then p = 1 end
    if p > 0.5 then
        -- blue -> yellow over [1.0 .. 0.5]
        local t = (1.0 - p) * 2.0          -- 0 at full, 1 at mid
        local r = 0.40 + t * (0.95 - 0.40)
        local g = 0.65 + t * (0.92 - 0.65)
        local b = 1.00 + t * (0.30 - 1.00)
        return r, g, b
    else
        -- yellow -> red over [0.5 .. 0.0]
        local t = (0.5 - p) * 2.0          -- 0 at mid, 1 at empty
        local r = 0.95 + t * (1.00 - 0.95)
        local g = 0.92 + t * (0.35 - 0.92)
        local b = 0.30 + t * (0.32 - 0.30)
        return r, g, b
    end
end

local function render_bar()
    if not cfg or not cfg.fish_bar_enabled then return end

    -- Drop everything on a zone change.
    if vt.zoning then bar_reset(); return end

    -- Decide whether anything should be on screen right now.
    local hold = cfg.fish_bar_hold_secs or 4.0
    local showing_result = (bar.result ~= nil) and ((os.clock() - bar.result_at) < hold)
    if not bar.active and not showing_result then
        if bar.result ~= nil and (os.clock() - bar.result_at) >= hold then
            bar.result = nil
        end
        return
    end

    -- Backstop end-of-game: no fishing minigame outlasts its own time limit,
    -- so if the bar is still active a couple seconds past it, finish it. This
    -- also covers the Test preview (no real end packet) and a real fight whose
    -- end packet was missed while a live memory feed kept the bar "active"
    -- (otherwise it would freeze on the leftover stamina, e.g. ~9%).
    if bar.active and bar.time > 0 and (os.clock() - bar.start) > (bar.time + 2) then
        bar_end(0x80) -- treat as "you didn't catch anything"
    end

    -- Pull the client's live stamina (if configured) so the bar tracks 1:1.
    if bar.active then
        poll_live_hp()
    end

    local scale = cfg.fish_bar_scale or 1.0
    local width = (cfg.fish_bar_w or 300) * scale

    -- Position: first show -> use saved coords (or center-bottom if unset).
    if bar.first_draw then
        local x, y = cfg.fish_bar_x or 0, cfg.fish_bar_y or 0
        if (x == 0 and y == 0) then
            local ds = imgui.GetIO().DisplaySize
            local sw = (ds and (ds.x or ds[1])) or 1280
            local sh = (ds and (ds.y or ds[2])) or 720
            x = math.floor(sw / 2 - width / 2)
            y = math.floor(sh * 0.62)
        end
        imgui.SetNextWindowPos({ x, y }, ImGuiCond_Always)
        bar.first_draw = false
    end

    imgui.PushStyleColor(ImGuiCol_WindowBg, { cfg.fish_bg_color_r, cfg.fish_bg_color_g, cfg.fish_bg_color_b, cfg.fish_bg_color_a })
    imgui.PushStyleColor(ImGuiCol_Border,   _K[1])  -- match Codex window border
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,   6.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)
    imgui.PushStyleVar(ImGuiStyleVar_FrameRounding,    4.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,    _K[2])
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,      _K[3])

    local flags = bit.bor(
        ImGuiWindowFlags_NoScrollbar,
        ImGuiWindowFlags_NoTitleBar,
        ImGuiWindowFlags_NoResize,
        ImGuiWindowFlags_AlwaysAutoResize,
        ImGuiWindowFlags_NoFocusOnAppearing,
        ImGuiWindowFlags_NoNav,
        (cfg.fish_bar_lock and ImGuiWindowFlags_NoMove or 0)
    )

    if imgui.Begin('FishingBar###Fishing_bar_codex', { true }, flags) then
        local dl   = imgui.GetWindowDrawList()
        local font = imgui.GetFont()
        local base = imgui.GetTextLineHeight()
        local fs   = (cfg.fish_font_scale or 1.0) * base * scale
        local fr   = fs / base

        bar_dt.dl, bar_dt.font, bar_dt.fs, bar_dt.fr, bar_dt.width = dl, font, fs, fr, width
        local txt, txt_right, txt_fit = bar_txt, bar_txt_right, bar_txt_fit
        local grad, grad_time = bar_grad, bar_grad_time

        ----------------------------------------------------------------
        -- Resolve current HP for display.
        ----------------------------------------------------------------
        local cur = bar.hp
        if bar.active then
            -- Prefer a live memory feed if one was provided this frame.
            if bar.live_hp ~= nil and (os.clock() - bar.live_at) < 1.0 then
                cur = bar.live_hp
            end
            cur = math.max(0, math.min(cur, bar.max))
        elseif bar.result then
            -- Minigame is over (showing the result banner): drain the readout to
            -- 0 so the bar finishes clean, regardless of leftover stamina.
            cur = 0
        end

        local maxv = (bar.max > 0) and bar.max or 1
        local pct  = cur / maxv

        ----------------------------------------------------------------
        -- Header line.
        ----------------------------------------------------------------
        if bar.result then
            local rt = RESULT_TEXT[bar.result] or RESULT_TEXT.lost
            txt(rt[1], rt[2], rt[3], rt[4], 1.0)
        else
            local kind = nil
            if bar.active then kind = M.hook_kind() end
            if kind == 'item' then
                -- Try to name the specific item via HP/stamina + move/delay,
                -- restricted to the zone's item pool. Fall back to "Item".
                local iname, iconf = M.identify_current(true)
                bar_name(iname or 'Item', 1.00, 1.00, 1.00, iconf)
            elseif kind == 'monster' then
                local mname, mconf = M.identify_monster()
                bar_name(mname or 'Monster!', 0.95, 0.30, 0.30, mconf)
            else
                -- Fish (or undetermined): try to name the specific fish.
                local label, conf = nil, false
                if bar.active then label, conf = M.identify_current(false) end
                if label then
                    bar_name(label, 0.45, 0.92, 0.50, conf)
                elseif kind == 'fish' then
                    -- Classified as a fish but no pool match (incomplete data).
                    txt('Unknown', 0.70, 0.58, 0.95, 1.0)
                elseif kind == nil and M.looks_like_monster() then
                    -- Base/offset unknown (some monsters send no hook message),
                    -- and the stats don't fit any fish OR item in the zone -- a
                    -- fishable monster. Name it if the monster list matches.
                    local mname, mconf = M.identify_monster()
                    bar_name(mname or 'Monster!', 0.95, 0.30, 0.30, mconf)
                elseif kind == nil and M.identify_current(true) then
                    -- Zone type not yet known and no fish matched, but an item
                    -- in the pool fits the HP/stats -> it's probably that item.
                    local iname, iconf = M.identify_current(true)
                    bar_name(iname, 1.00, 1.00, 1.00, iconf)
                else
                    txt('Unknown', 0.70, 0.58, 0.95, 1.0)
                end
            end
        end

        ----------------------------------------------------------------
        -- Stamina bar (depletes toward the catch threshold). Color goes
        -- red (strong fish) -> yellow -> green (about to land).
        ----------------------------------------------------------------
        local bx, by = imgui.GetCursorScreenPos()
        local bw, bh = width, 18 * scale

        dl:AddRectFilled({ bx, by }, { bx + bw, by + bh }, imgui.GetColorU32(_K[4]), 4.0)

        local fr_, fg_, fb_ = grad(pct)
        local fillw = bw * pct
        if fillw > 0 then
            dl:AddRectFilled({ bx, by }, { bx + fillw, by + bh }, imgui.GetColorU32({ fr_, fg_, fb_, 1.0 }), 4.0)
        end

        -- catch threshold tick (where the fish becomes landable)
        local thx = bx + bw * (CATCH_THRESHOLD / maxv)
        dl:AddLine({ thx, by - 1 }, { thx, by + bh + 1 }, imgui.GetColorU32(_K[5]), 1.0)

        dl:AddRect({ bx, by }, { bx + bw, by + bh }, imgui.GetColorU32(_K[6]), 4.0, 0, 1.0)

        -- Current / max stamina (or %), centered inside the bar. A subtle dark
        -- shadow keeps it readable over the fill. Hidden entirely when "Show
        -- Fish Stamina" is off (the bar fill itself still shows).
        if cfg.fish_bar_show_stamina ~= false then
            local sstr
            if cfg.fish_bar_pct then
                local denom = (bar.max and bar.max > 0) and bar.max or 1
                local pc    = math.max(0, math.min(100, cur / denom * 100))
                sstr = string.format('%d%%', math.floor(pc + 0.5))
            else
                sstr = string.format('%d / %d', math.floor(cur + 0.5), bar.max)
            end
            local sw = imgui.CalcTextSize(sstr) * fr
            local sx = bx + math.max(0, (bw - sw) * 0.5)
            local sy = by + math.max(0, (bh - fs) * 0.5)
            dl:AddText(font, fs, { sx + 1, sy + 1 }, imgui.GetColorU32(_K[7]), sstr)
            dl:AddText(font, fs, { sx, sy },         imgui.GetColorU32(_K[8]), sstr)
        end

        imgui.Dummy({ bw, bh })

        ----------------------------------------------------------------
        -- Bottom line: timer (left) + feeling (right), or feeling alone.
        -- If the live read never produced data this fight (offsets wrong/missing)
        -- we replace the feeling with a red warning instead. Detection is free:
        -- we only read bar.live_hp / bar.live_at (already maintained by the feed)
        -- and the fight clock -- no extra memory reads. A 2s grace avoids
        -- flashing during the normal lock-in at the start of a fight.
        ----------------------------------------------------------------
        local feel, fcr, fcg, fcb = nil, 0, 0, 0
        if bar.active then
            if bar.feel_label and bar.feel_col then
                -- Authoritative: the feeling parsed from the chat message.
                feel = bar.feel_label
                fcr, fcg, fcb = bar.feel_col[1], bar.feel_col[2], bar.feel_col[3]
            else
                -- Fallback estimate from skill vs the stamina-implied cap.
                feel, fcr, fcg, fcb = M.feeling_current()
            end
        end
        -- Honor the "Feeling" toggle (defaults on; only suppresses when set off).
        if cfg.fish_bar_show_feeling == false then feel = nil end

        -- "Memory Offsets Missing": live read is on, but the bar has had no live
        -- feed for the whole grace window since the fight began. A working path
        -- locks within a frame or two, so this only fires on a genuinely
        -- wrong/missing offset, never during the normal settle.
        local OFFSET_WARN_GRACE = 2.0
        local offsets_missing = false
        if bar.active and cfg.fish_bar_live_enabled then
            local recent_feed = bar.live_hp ~= nil and (os.clock() - (bar.live_at or 0)) < 1.0
            if not recent_feed and (os.clock() - bar.start) >= OFFSET_WARN_GRACE then
                offsets_missing = true
            end
        end
        local WARN_TXT = 'Memory Offsets Missing'

        if cfg.fish_bar_show_timer and bar.time > 0 then
            local elapsed = bar.active and (os.clock() - bar.start) or bar.time
            local remain  = math.max(0, bar.time - elapsed)
            local tpct    = remain / bar.time

            local tx, ty = imgui.GetCursorScreenPos()
            local tw, th = width, 6 * scale
            dl:AddRectFilled({ tx, ty }, { tx + tw, ty + th }, imgui.GetColorU32(_K[4]), 3.0)
            local tr, tg, tb = grad_time(tpct)
            if tpct > 0 then
                dl:AddRectFilled({ tx, ty }, { tx + tw * tpct, ty + th }, imgui.GetColorU32({ tr, tg, tb, 1.0 }), 3.0)
            end
            imgui.Dummy({ tw, th })

            -- Timer text on the left; warning/feeling right-aligned, same line.
            -- When offsets are missing we hide the "Time:" text too, so the line
            -- shows only the red warning.
            local lx, ly = imgui.GetCursorScreenPos()
            if not offsets_missing then
                dl:AddText(font, fs, { lx, ly }, imgui.GetColorU32(_K[9]),
                           string.format('Time: %0.1fs', remain))
            end
            if offsets_missing then
                local ww = imgui.CalcTextSize(WARN_TXT) * fr
                dl:AddText(font, fs, { lx + math.max(0, (width - ww) / 2), ly },
                           imgui.GetColorU32(_K[10]), WARN_TXT)
            elseif feel then
                -- "Feeling: " in white, then the type word in its own color.
                local pre = 'Feeling: '
                local pw  = imgui.CalcTextSize(pre)  * fr
                local vw  = imgui.CalcTextSize(feel) * fr
                local fx  = lx + math.max(0, width - (pw + vw))
                dl:AddText(font, fs, { fx, ly },      imgui.GetColorU32(_K[9]), pre)
                dl:AddText(font, fs, { fx + pw, ly }, imgui.GetColorU32({ fcr, fcg, fcb, 1.0 }), feel)
            end
            imgui.Dummy({ width, fs })
        elseif offsets_missing then
            -- No timer line: show the warning, centered.
            local lx, ly = imgui.GetCursorScreenPos()
            local ww = imgui.CalcTextSize(WARN_TXT) * fr
            dl:AddText(font, fs, { lx + math.max(0, (width - ww) / 2), ly },
                       imgui.GetColorU32(_K[10]), WARN_TXT)
            imgui.Dummy({ width, fs })
        elseif feel then
            -- No timer line: still show the feeling, right-aligned.
            local lx, ly = imgui.GetCursorScreenPos()
            local pre = 'Feeling: '
            local pw  = imgui.CalcTextSize(pre)  * fr
            local vw  = imgui.CalcTextSize(feel) * fr
            local fx  = lx + math.max(0, width - (pw + vw))
            dl:AddText(font, fs, { fx, ly },      imgui.GetColorU32(_K[9]), pre)
            dl:AddText(font, fs, { fx + pw, ly }, imgui.GetColorU32({ fcr, fcg, fcb, 1.0 }), feel)
            imgui.Dummy({ width, fs })
        end

        -- Persist position when unlocked.
        local px, py = imgui.GetWindowPos()
        if not cfg.fish_bar_lock then
            if math.abs(px - (cfg.fish_bar_x or 0)) > 0.5 or math.abs(py - (cfg.fish_bar_y or 0)) > 0.5 then
                cfg.fish_bar_x = px
                cfg.fish_bar_y = py
                save_soon()
            end
        end
    end
    imgui.End()

    imgui.PopStyleVar(5)
    imgui.PopStyleColor(2)
end

------------------------------------------------------------
-- HIDE AFTER MOVING (cfg.fish_hide_on_move)
-- Each fishing action (cast, reel-in end, release) records where you stood
-- (`move_anchor`). The info window shows while you stay put and hides once
-- you walk more than MOVE_HIDE_YALMS from that spot; the next cast brings it
-- back. Cleared in M.init (load and every zone-in), so after zoning the
-- window waits for a cast. When on, the idle options are ignored.
------------------------------------------------------------
local MOVE_HIDE_YALMS = 2.0
local move_anchor = nil     -- { x, y, z } of the last fishing action, or nil

local function self_xyz()
    local mm  = AshitaCore:GetMemoryManager()
    local idx = mm:GetParty():GetMemberTargetIndex(0)
    if not idx or idx == 0 then return nil end
    local ent = mm:GetEntity()
    local x = ent:GetLocalPositionX(idx)
    local y = ent:GetLocalPositionY(idx)
    local z = ent:GetLocalPositionZ(idx)
    if not x or (x == 0 and y == 0 and z == 0) then return nil end
    return x, y, z
end

-- Called from the packet handlers on every fishing action (memory reads
-- only, no I/O). Drives both auto-hide modes.
local function stamp_activity()
    vt.fish_last_activity = os.clock()
    local ok, x, y, z = pcall(self_xyz)
    if ok and x then move_anchor = { x, y, z } end
end

-- true when the window should stay hidden because you walked away.
local function moved_away()
    if not move_anchor then return true end      -- no cast since load / zoning
    local ok, x, y, z = pcall(self_xyz)
    if not ok or not x then return false end     -- position unreadable: keep state
    local dx, dy, dz = x - move_anchor[1], y - move_anchor[2], z - move_anchor[3]
    if dx * dx + dy * dy + dz * dz > MOVE_HIDE_YALMS * MOVE_HIDE_YALMS then
        move_anchor = nil                        -- stays hidden until the next cast
        return true
    end
    return false
end

------------------------------------------------------------
-- M.render -- fishing info window (+ mini-game bar)
------------------------------------------------------------
-- Main-inventory count for the Inventory row (no closure per frame), and
-- its "cur/max" text, rebuilt only when the numbers change.
local function fish_inv_counts()
    local inv = AshitaCore:GetMemoryManager():GetInventory()
    return inv:GetContainerCount(0), inv:GetContainerCountMax(0)
end
local _inv_cur, _inv_max, _inv_txt = nil, nil, '?/?'
local function fish_inv_text(cur, max)
    if cur ~= _inv_cur or max ~= _inv_max then
        _inv_cur, _inv_max = cur, max
        _inv_txt = string.format('%d/%d', cur, max or 0)
    end
    return _inv_txt
end

-- Window text helper, defined once instead of as a new closure every frame.
-- M.render sets fish_dt (draw list, font, size, scale ratio) before use.
local fish_dt = { dl = nil, font = nil, fs = 0, ratio = 1 }
local fish_dt_p, fish_dt_c, fish_dt_d = { 0, 0 }, { 0, 0, 0, 0 }, { 0, 0 }
local function fish_draw_text(text, cr, cg, cb, ca)
    local st = fish_dt
    local tx, ty = imgui.GetCursorScreenPos()
    fish_dt_p[1] = tx; fish_dt_p[2] = ty
    fish_dt_c[1] = cr; fish_dt_c[2] = cg; fish_dt_c[3] = cb; fish_dt_c[4] = ca
    st.dl:AddText(st.font, st.fs, fish_dt_p, imgui.GetColorU32(fish_dt_c), text)
    local tw = imgui.CalcTextSize(text)
    fish_dt_d[1] = tw * st.ratio; fish_dt_d[2] = st.fs
    imgui.Dummy(fish_dt_d)
end

-- Info tab: skill, inventory, restock, tickets.
local function draw_info_tab(scale)
    local draw_fish_text = fish_draw_text

    local labels = {}
    if cfg.show_fish_skill     then labels[#labels+1] = 'Skill Level:' end
    if cfg.show_fish_restock   then labels[#labels+1] = 'Restock At:'  end
    if cfg.show_fish_inventory then labels[#labels+1] = 'Inventory:'   end
    if cfg.show_fish_clipper   then labels[#labels+1] = 'Tickets:'     end
    local max_label_w = 0
    for _, lbl in ipairs(labels) do
        local w, _ = imgui.CalcTextSize(lbl)
        if w > max_label_w then max_label_w = w end
    end
    local label_col = math.floor(max_label_w * cfg.fish_font_scale * scale + 18 * scale)

    imgui.BeginGroup()

    if cfg.show_fish_skill then
        local skill_str = string.format('%.1f', vt.fish_skill[1])
        draw_fish_text('Skill Level:', 0.65, 0.78, 0.92, 1.0)
        imgui.SameLine(label_col, 0)
        draw_fish_text(skill_str, 1.0, 1.0, 1.0, 1.0)
    end

    if cfg.show_fish_inventory then
        local inv_ok, inv_cur, inv_max = pcall(fish_inv_counts)
        local inv_str = (inv_ok and inv_cur ~= nil)
            and fish_inv_text(inv_cur, inv_max)
            or '?/?'
        local inv_r, inv_g, inv_b = 0.75, 0.95, 0.70
        if inv_ok and inv_max and inv_max > 0 then
            local pct = inv_cur / inv_max
            if pct >= 0.9 then
                inv_r, inv_g, inv_b = 1.00, 0.35, 0.35
            elseif pct >= 0.75 then
                inv_r, inv_g, inv_b = 1.00, 0.78, 0.35
            end
        end
        draw_fish_text('Inventory:', 0.65, 0.78, 0.92, 1.0)
        imgui.SameLine(label_col, 0)
        draw_fish_text(inv_str, inv_r, inv_g, inv_b, 1.0)
    end

    if cfg.show_fish_restock then
        local restock_hour = POOL_RESETS[vt.hh] or 0
        local restock_str  = string.format('%02d:00', restock_hour)
        local cur_vt_sec   = (vt.hh * 3600) + (vt.mm * 60) + (vt.ss or 0)
        local rest_vt_sec  = restock_hour * 3600
        local diff_vt_sec  = (rest_vt_sec - cur_vt_sec) % 86400
        local diff_earth   = diff_vt_sec / 25.0
        local rr, rg, rb
        if     diff_earth < 120 then rr,rg,rb = 1.0, 0.35, 0.35
        elseif diff_earth < 300 then rr,rg,rb = 1.0, 0.80, 0.25
        elseif diff_earth < 600 then rr,rg,rb = 0.65, 0.90, 0.35
        else                         rr,rg,rb = 0.35, 1.0,  0.55
        end
        draw_fish_text('Restock At:', 0.65, 0.78, 0.92, 1.0)
        imgui.SameLine(label_col, 0)
        draw_fish_text(restock_str, 1.0, 1.0, 1.0, 1.0)
        imgui.SameLine(0, math.floor(6 * scale))
        draw_fish_text('(' .. fmt_et(diff_earth) .. ')', rr, rg, rb, 1.0)
    end

    if cfg.show_fish_clipper then
        local n = clipper_clamp(cfg.fish_clipper_tickets or 0)
        local cr, cg, cb
        if     n == 0 then cr,cg,cb = 0.55, 0.58, 0.65   -- dim grey
        elseif n <= 2 then cr,cg,cb = 1.00, 0.35, 0.35   -- red
        elseif n <= 5 then cr,cg,cb = 1.00, 0.80, 0.25   -- yellow
        else               cr,cg,cb = 0.45, 0.95, 0.45   -- green
        end
        draw_fish_text('Tickets:', 0.65, 0.78, 0.92, 1.0)
        imgui.SameLine(label_col, 0)
        draw_fish_text(string.format('%d / %d', n, CLIPPER_MAX), cr, cg, cb, 1.0)
    end

    imgui.EndGroup()
end

-- Session and Catches tabs: rows from FishingStats.lua. Rows without a label
-- start at the left edge; clicking a zone row folds or unfolds it.
local function draw_stat_rows(rows, n, scale)
    local max_label_w = 0
    for i = 1, n do
        if rows[i].label then
            local w = imgui.CalcTextSize(rows[i].label)
            if w > max_label_w then max_label_w = w end
        end
    end
    local label_col = math.floor(max_label_w * cfg.fish_font_scale * scale + 18 * scale)

    imgui.BeginGroup()
    for i = 1, n do
        local r = rows[i]
        if r.label then
            local c = r.lcol
            if c then fish_draw_text(r.label, c[1], c[2], c[3], 1.0)
            else fish_draw_text(r.label, 0.65, 0.78, 0.92, 1.0) end
            if r.zone and imgui.IsItemClicked() then Stats.toggle_zone(r.zone) end
            imgui.SameLine(label_col, 0)
        end
        fish_draw_text(r.text, r.col[1], r.col[2], r.col[3], 1.0)
    end
    imgui.EndGroup()
end

function M.render()
    if not cfg then return end

    -- Catch learning: write learned data / catch log (throttled, never from
    -- a packet handler).
    learn_flush(false)
    learn_mob_expire()
    Stats.tick()

    -- The bar is independent of the info window's show state.
    render_bar()

    if not cfg.show_fishing then return end
    if cfg.fish_hide_on_menu and helpers.is_menu_open() then return end
    if cfg.fish_hide_on_move then
        -- Replaces the idle timer entirely while it's on.
        if moved_away() then return end
    else
        if cfg.fish_auto_hide and vt.fish_last_activity ~= nil then
            if (os.clock() - vt.fish_last_activity) > (cfg.fish_auto_hide_mins * 60) then
                return
            end
        end
        if cfg.fish_auto_hide and vt.fish_last_activity == nil then return end
    end

    if vt.fish_first_draw then
        imgui.SetNextWindowPos({ cfg.fish_win_x, cfg.fish_win_y }, ImGuiCond_Always)
        vt.fish_first_draw = false
    end

    local scale   = 1.0  -- UI scale removed; fish_font_scale handles all sizing now
    local padding = { 10.0 * scale, 8.0 * scale }
    local spacing = { 6.0 * scale, 4.0 * scale }

    imgui.PushStyleColor(ImGuiCol_WindowBg,  { cfg.fish_bg_color_r, cfg.fish_bg_color_g, cfg.fish_bg_color_b, cfg.fish_bg_color_a })
    imgui.PushStyleColor(ImGuiCol_Border,    _K[1])  -- match Codex window border
    imgui.PushStyleColor(ImGuiCol_TitleBg,          _K[11])
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    _K[11])
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, _K[11])
    -- Button colors (also style the X close button's hover circle).
    imgui.PushStyleColor(ImGuiCol_Button,           _K[12])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,    _K[13])
    imgui.PushStyleColor(ImGuiCol_ButtonActive,     _K[14])
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,   6.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,    padding)
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,      spacing)

    local flags = bit.bor(
        ImGuiWindowFlags_NoScrollbar,
        ImGuiWindowFlags_AlwaysAutoResize,
        ImGuiWindowFlags_NoFocusOnAppearing,
        cfg.fish_lock_ui and ImGuiWindowFlags_NoMove or 0
    )

    local visible = imgui.Begin('Fishing###Fishing_codex', vt.fish_open, flags)

    -- Sync X click into cfg.show_fishing. Outside the visible branch so
    -- X-clicks on a collapsed window still take effect.
    if not vt.zoning and not vt.fish_open[1] and cfg.show_fishing then
        cfg.show_fishing = false
        settings.save()
    end

    -- Gear runs outside the visible branch so it stays drawn and
    -- clickable on the title bar when the window is collapsed.
    helpers.draw_titlebar_gear('fish', scale, function()
        vt.config_open[1] = not vt.config_open[1]
        vt.cfg_tab = 4
    end)

    if visible then
        local dl   = imgui.GetWindowDrawList()
        local font = imgui.GetFont()
        local base_font = imgui.GetTextLineHeight()
        local fs        = cfg.fish_font_scale * base_font * scale
        local fs_ratio  = fs / base_font

        fish_dt.dl, fish_dt.font, fish_dt.fs, fish_dt.ratio = dl, font, fs, fs_ratio
        -- Tabs only while session stats are on; otherwise the plain info window.
        local ui = helpers.ui
        if not cfg.fish_stats_on then
            draw_info_tab(scale)
        elseif ui.tab_bar_begin('##fish_win_tabs') then
            if ui.tab_item('##fish_win_tabs', 'Info') then
                draw_info_tab(scale)
                imgui.EndTabItem()
            end
            if ui.tab_item('##fish_win_tabs', 'Session') then
                local rows, n = Stats.rows()
                draw_stat_rows(rows, n, scale)
                imgui.EndTabItem()
            end
            if ui.tab_item('##fish_win_tabs', 'Catches') then
                local rows, n = Stats.catch_rows()
                draw_stat_rows(rows, n, scale)
                imgui.EndTabItem()
            end
            ui.tab_bar_end()
        end

        local px, py = imgui.GetWindowPos()
        if not cfg.fish_lock_ui then
            if math.abs(px - cfg.fish_win_x) > 0.5 or math.abs(py - cfg.fish_win_y) > 0.5 then
                cfg.fish_win_x = px
                cfg.fish_win_y = py
                save_soon()
            end
        end
    end

    imgui.End()
    imgui.PopStyleVar(4)
    imgui.PopStyleColor(8)
end

------------------------------------------------------------
-- M.text_in -- chat parsing for "Your fishing skill rises..."
------------------------------------------------------------
function M.text_in(e)
    -- Catch learning: a fished monster is named by the first thing you damage.
    if learn.mob_watch then learn_watch_chat(e.message_modified or e.message) end
    local msg = e.message_modified or ''
    if helpers and helpers.chat_lower then
        msg = helpers.chat_lower(msg)          -- cleaned + lowercased once by the host
    else
        msg = msg:gsub('\x1e.', ''):gsub('\x1f.', ''):gsub('\x7f.', '')
        msg = msg:lower()
    end

    Stats.on_chat(msg)

    if msg:find('caught a monster!', 1, true) then
        local me = learn_party_names()
        if me ~= '' and msg:find(me .. ' caught a monster!', 1, true) then learn_on_monster_caught() end
        return
    end

    local inc_dec = msg:match('fishing skill rises (%d+%.%d+) points')
    if inc_dec then
        local increment = tonumber(inc_dec)
        if increment then
            Stats.on_skill(increment)
            vt.fish_skill[1] = math.floor((vt.fish_skill[1] + increment) * 10 + 0.5) / 10
            cfg.fish_skill   = vt.fish_skill[1]
            save_soon()
        end
        return
    end

    local inc_whole = msg:match('fishing skill rises (%d+) points')
    if inc_whole then
        local increment = tonumber(inc_whole)
        if increment then
            Stats.on_skill(increment)
            vt.fish_skill[1] = math.floor((vt.fish_skill[1] + increment) * 10 + 0.5) / 10
            cfg.fish_skill   = vt.fish_skill[1]
            save_soon()
        end
        return
    end

    -- Manaclipper multi-ticket purchase.
    if msg:find('obtained key item: manaclipper multi-ticket', 1, true) then
        cfg.fish_clipper_tickets = CLIPPER_MAX
        save_soon()
        return
    end

    ------------------------------------------------------------
    -- Hook-type chat line (AUTHORITATIVE catch-type classification). The game
    -- prints one of these the moment something bites, and the exact English
    -- text tells us the type directly -- far more reliable than the per-zone
    -- message-offset math, which needs the right zone base. We stash it with a
    -- timestamp; bar_begin (the 0x115 packet) fires right after, and hook_kind
    -- adopts a recent stash. Order matters: the large-fish line ("...hook!!!")
    -- contains the small-fish line ("...hook!") as a prefix, so test "!!!" first.
    --   Small fish: "Something caught the hook!"
    --   Large fish: "Something caught the hook!!!"
    --   Item:       "You feel something pulling at your line."
    --   Monster:    "Something clamps onto your line ferociously!"
    ------------------------------------------------------------
    do
        local hk = nil
        if msg:find('clamps onto your line', 1, true) then
            hk = 'monster'
        elseif msg:find('pulling at your line', 1, true) then
            hk = 'item'
        elseif msg:find('caught the hook', 1, true) then
            hk = msg:find('hook!!!', 1, true) and 'fish_large' or 'fish_small'
        end
        if hk then
            M._hook_chat = hk
            M._hook_chat_at = os.clock()
            -- If a fight is already up (packet beat the text), apply now too.
            if bar.active then bar.chat_kind = hk end
            return
        end
    end

    ------------------------------------------------------------
    -- Angler's "feeling" message (the true server sense; not in the
    -- 0x115 packet). Sent at hook time, so attach it to the active bar.
    --   good feeling      -> Good      (green)
    --   bad feeling       -> Bad       (orange)
    --   terrible feeling  -> Terrible  (red)
    --   epic catch        -> Epic      (gold)
    --   keen angler's senses ("pull of <fish>") -> Good (positive sense; it
    --       also names the exact fish, so we lock that as the identity)
    --   "...enough skill to reel this one in" -> Terrible (no-skill warn)
    ------------------------------------------------------------
    if msg:find('feeling about this one', 1, true)
       or msg:find('epic catch', 1, true)
       or msg:find('keen angler', 1, true)
       or msg:find('pull of', 1, true)
       or msg:find('enough skill to reel', 1, true) then
        local lbl, r, g, b
        if msg:find('epic catch', 1, true) then
            lbl, r, g, b = 'Epic', 1.00, 0.84, 0.30          -- gold
        elseif msg:find('keen angler', 1, true) or msg:find('pull of', 1, true) then
            -- Keen angler's sense: a successful, positive read of the catch.
            lbl, r, g, b = 'Good', 0.45, 0.92, 0.50          -- green
            -- The message names the exact fish ("...the pull of a black sole!").
            -- Capture it so the header shows that name with certainty.
            local who = msg:match('pull of an? ([%a%s%-\']+)')
            if who then
                who = who:gsub('%s*[!%.]*%s*$', '')
                if #who > 0 then M._keen_name = who; M._keen_at = os.clock() end
            end
        elseif msg:find('good feeling', 1, true) then
            lbl, r, g, b = 'Good', 0.45, 0.92, 0.50          -- green
        elseif msg:find('terrible feeling', 1, true) then
            lbl, r, g, b = 'Terrible', 0.95, 0.30, 0.30      -- red
        elseif msg:find('bad feeling', 1, true) then
            lbl, r, g, b = 'Bad', 1.00, 0.62, 0.25           -- orange
        elseif msg:find('enough skill to reel', 1, true) then
            lbl, r, g, b = 'Terrible', 0.95, 0.30, 0.30      -- no-skill warning
        end
        if lbl then
            -- The feeling message is sent just BEFORE the 0x115 hook packet,
            -- so the bar may not be active yet. Record it as pending with a
            -- timestamp; bar_begin adopts a recent pending feeling.
            if bar.active then
                bar.feel_label = lbl
                bar.feel_col   = { r, g, b }
            else
                M._pending_feel = { lbl, { r, g, b }, os.clock() }
            end
        end
        return
    end

    -- Manaclipper multi-ticket consumption (N trips remaining).
    local trips = msg:match('manaclipper multi%-ticket.-%((%d+)%s+trips?%s+remaining%)')
    if trips then
        cfg.fish_clipper_tickets = clipper_clamp(tonumber(trips) or 0)
        save_soon()
        return
    end

    -- Final-use line ("use up your manaclipper multi-ticket.").
    if msg:find('use up your manaclipper multi-ticket', 1, true) then
        cfg.fish_clipper_tickets = 0
        save_soon()
        return
    end
end

------------------------------------------------------------
-- M.packet_in -- 0x029 (skill-up backup) and 0x115 (fish hooked)
------------------------------------------------------------
function M.packet_in(e)
    ------------------------------------------------------------
    -- 0x115 GP_SERV_COMMAND_FISH: a fish is hooked. Capture the
    -- full stat block and open the mini-game bar.
    -- Payload begins after the 4-byte FFXI packet header, so all
    -- offsets below are +4 from the PacketData struct.
    ------------------------------------------------------------
    if e.id == 0x115 then
        local data = e.data_modified or e.data
        local ok, stamina, delay, regen, move_freq, arrow_dmg, arrow_regen, time_s, sense, intuition = pcall(function()
            local struct = require('struct')
            return
                struct.unpack('<H', data, 0x04 + 1),  -- stamina (fish max HP)
                struct.unpack('<H', data, 0x06 + 1),  -- arrow_delay (fish base_delay)
                struct.unpack('<H', data, 0x08 + 1),  -- regen
                struct.unpack('<H', data, 0x0A + 1),  -- move_frequency
                struct.unpack('<H', data, 0x0C + 1),  -- arrow_damage
                struct.unpack('<H', data, 0x0E + 1),  -- arrow_regen (heal on miss)
                struct.unpack('<H', data, 0x10 + 1),  -- time (seconds)
                struct.unpack('<B', data, 0x12 + 1),  -- angler_sense
                struct.unpack('<I', data, 0x14 + 1)   -- intuition / special %
        end)
        if ok and stamina then
            bar_begin({
                stamina = stamina,
                delay   = delay or 0,
                regen   = regen or 0,
                move    = move_freq or 0,
                dmg     = arrow_dmg or 0,
                heal    = arrow_regen or 0,
                time    = time_s or 0,
                sense   = sense or 0,
                special = intuition or 0,
            })
            stamp_activity()
            Stats.on_hook()
            learn_snapshot()          -- catch learning: remember this hook's stats
            -- Optional: print the exact starting stamina so it can be
            -- located with a memory scanner (Cheat Engine) for live read.
            if cfg.fish_bar_live_debug then
                print(string.format('[Codex] Fish hooked -- stamina = %d  (scan for this exact value; time %ds, dmg %d)',
                    stamina, time_s or 0, arrow_dmg or 0))
            end
        end
        return
    end

    ------------------------------------------------------------
    -- 0x036 GP_SERV_COMMAND_TALKNUM: many messages use this, but the
    -- "what hooked" message is sent immediately before each 0x115. We
    -- capture the first one after a cast; combined with a confirmed
    -- catch it teaches us the zone's message base so future item/monster
    -- hooks can be skipped without scanning. MesNum is u16 @ raw 0x0A,
    -- with bit 0x8000 set for the local player.
    ------------------------------------------------------------
    if e.id == 0x036 then
        -- Capture the most recent "what hooked" message. It always arrives just
        -- before the 0x115 that starts the minigame, so we record every TALKNUM
        -- up until the bar is active (then stop, so unrelated mid-fight messages
        -- don't overwrite it). This is robust even if the cast-reset was missed.
        if not bar.active then
            local data = e.data_modified or e.data
            local ok, mesnum = pcall(function()
                local struct = require('struct')
                return struct.unpack('<H', data, 0x0A + 1)
            end)
            if ok and mesnum then
                hook.hook_mesnum = mesnum % 0x8000   -- strip the 0x8000 flag
                hook.hook_seen   = true
            end
        end
        return
    end

    ------------------------------------------------------------
    -- 0x027 GP_SERV_COMMAND_TALKNUMWORK2: the server's catch
    -- announcement. Num1[0] (raw offset 0x10) carries the caught
    -- fish/item id. Monsters never reach this packet -- they spawn
    -- as a mob.
    ------------------------------------------------------------
    if e.id == 0x027 then
        -- Decode the caught id shortly after a fight ends: use it to (1) learn
        -- the catch identity for the hook signature so future ambiguous
        -- matches resolve to what they really were, and (2) learn this zone's
        -- hook message base.
        local data = e.data_modified or e.data
        local ok, caught_id, count, who, me = pcall(function()
            local struct = require('struct')
            return struct.unpack('<I', data, 0x10 + 1),  -- Num1[0]: caught id
                   struct.unpack('<I', data, 0x14 + 1),  -- Num1[1]: how many
                   struct.unpack('<I', data, 0x04 + 1),  -- UniqueNo: who caught it
                   AshitaCore:GetMemoryManager():GetParty():GetMemberServerId(0)
        end)
        -- Everyone in range gets this packet: skip other players' catches.
        if ok and me and me ~= 0 and who ~= me then return end
        if ok and caught_id then
            Stats.on_catch(caught_id, count)
            -- Only trust a catch packet that arrives shortly after a fight
            -- ended, so it belongs to that hook (0x027 carries many other
            -- messages too).
            if hook.fight_ended_at and (os.clock() - hook.fight_ended_at) <= AWAIT_SECS then
                pcall(hook_learn_base, caught_id)
                if bar.result == 'caught' then
                    pcall(learn_catch_identity, caught_id)
                    pcall(learn_on_catch, caught_id)   -- catch learning (checks its own snapshot)
                end
            end
        end
        return
    end

    ------------------------------------------------------------
    -- 0x029: secondary skill-up detection (unchanged).
    ------------------------------------------------------------
    if e.id ~= 0x029 then return end

    local ok, msg_lo, msg_hi, param, val_b0, val_b1, val_b2, val_b3 = pcall(function()
        return
            e.data_modified:byte(0x1D), e.data_modified:byte(0x1E),
            e.data_modified:byte(0x11),
            e.data_modified:byte(0x19), e.data_modified:byte(0x1A),
            e.data_modified:byte(0x1B), e.data_modified:byte(0x1C)
    end)
    if not ok then return end

    local message = (msg_lo or 0) + (msg_hi or 0) * 256
    local value   = (val_b0 or 0) + (val_b1 or 0) * 256
                  + (val_b2 or 0) * 65536 + (val_b3 or 0) * 16777216

    if message == 38 and (param or 0) == 48 then
        local increment = value / 10.0
        Stats.on_skill(increment)
        vt.fish_skill[1] = math.floor((vt.fish_skill[1] + increment) * 10 + 0.5) / 10
        cfg.fish_skill   = vt.fish_skill[1]
        save_soon()
    end
end

------------------------------------------------------------
-- M.packet_out -- 0x0110: cast/release (auto-hide) + mini-game end
------------------------------------------------------------
function M.packet_out(e)
    if e.id ~= 0x0110 then return end

    local struct = require('struct')
    -- GP_CLI_COMMAND_FISHING_2 layout (after the 4-byte header):
    --   UniqueNo u32 @0x04, para i32 @0x08, ActIndex u16 @0x0C,
    --   mode i8 @0x0E, unknown00 u8 @0x0F, para2 i32 @0x10
    local ok, mode, para = pcall(function()
        return
            struct.unpack('b',  e.data, 0x0E + 1),   -- mode
            struct.unpack('<i', e.data, 0x08 + 1)    -- para (signed int32)
    end)
    if not ok then return end

    -- Activity stamp drives the info-window auto-hide (modes 2/3/4): the
    -- idle timer and the hide-after-moving anchor.
    if mode == 2 or mode == 3 or mode == 4 then
        stamp_activity()
    end

    -- A new cast (RequestCheckHook) begins a fresh hook: reset the captured
    -- "what hooked" message so the next 0x036 is this fight's hook message.
    if mode == 2 then
        Stats.on_cast()
        hook.hook_mesnum = nil
        hook.hook_seen   = false
    end

    -- Mini-game bar transitions.
    if mode == 3 then
        -- RequestEndMiniGame: para = remaining stamina -> outcome.
        bar_end(para or 0)
        Stats.on_end(outcome_from_stamina(math.max(0, para or 0)))
        -- Stamp the fight end so a following 0x027 can teach the zone base
        -- and (when it was a catch) be recorded by catch learning.
        hook.fight_ended_at = os.clock()
        learn_on_fight_end(bar.result)
    elseif mode == 4 then
        -- RequestRelease: player let the catch go.
        learn_on_fight_end('released')
        Stats.on_end('released')
        if bar.active then
            bar.result    = 'released'
            bar.result_at = os.clock()
            bar.active    = false
        end
    end
end

function M.command(e) return false end
function M.unload()
    learn_flush(true)
end

function M.init(host)
    cfg      = host.cfg
    vt       = host.vt
    helpers  = host.helpers
    settings = host.settings

    -- Reset transient bar state on (re)load; preload reference data.
    bar_reset()
    bar.first_draw = true
    move_anchor = nil   -- hide-after-moving: wait for a cast after load / zoning
    M.live_invalidate()
    load_data()
    Stats.init(host, { item_name = M.item_name, fish_db = load_fish_db })
end

return M
