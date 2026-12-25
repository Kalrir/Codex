--[[
* Limbus - Limbus zone-stay timer + Omega pod ejection timer, plus a
* manual Payout table shown in the Codex config window's Limbus tab.
*
* Module loaded by Codex. Timer state ("limbusTimer" and "podTimer") is
* in-memory only (rebuilt from chat parsing). The HUD render reads
* cfg.show_limbus / cfg.limbus_* / vt.limbus_* from the host and is
* UNCHANGED -- the floating timer window stays a plain readout.
*
* The Payout feature lives in the config UI, not the HUD popup:
* Codex's Limbus config tab calls M.render_payout() inside a "Payout"
* sub-tab. Payout rows persist through the host's shared cfg table --
* the module self-provisions and normalizes cfg.limbus_payout in M.init
* (exactly PAYOUT_ROWS well-formed rows), so no default_config edit is
* required; keys added to the live cfg are written by settings.save().
*
* Note: Codex's `is_open[1]` field for this window is `vt.limbus_open`
* (a 1-element bool array, set to track close-button clicks). The
* config-driven gate is `cfg.show_limbus`.
--]]

local imgui = require 'imgui'

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { 0.75, 0.78, 0.90, 1.0 },  -- 1
    { 6.0, 3.0 },  -- 2
    { 0.55, 0.20, 0.20, 1.0 },  -- 3
    { 0.70, 0.28, 0.28, 1.0 },  -- 4
    { 0.60, 0.10, 0.10, 1.0 },  -- 5
    { 0.72, 0.16, 0.16, 1.0 },  -- 6
    { 0.80, 0.20, 0.20, 1.0 },  -- 7
    { 0, 2 },  -- 8
    { 0.0, 0.0, 0.0, 0.0 },  -- 9
    { 0.30, 0.30, 0.42, 1.0 },  -- 10
    { 0, 6 },  -- 11
    { 0.20, 0.18, 0.28, 1.0 },  -- 12
    { 0.30, 0.28, 0.42, 1.0 },  -- 13
    { 110, 0 },  -- 14
    { 0.45, 0.47, 0.55, 1.0 },  -- 15
    { 0.60, 0.62, 0.72, 1.0 },  -- 16
    { 0.08, 0.09, 0.12, 0.96 },  -- 17
    { 0.18, 0.16, 0.24, 1.00 },  -- 18
    { 0.28, 0.26, 0.38, 0.90 },  -- 19
    { 0.14, 0.15, 0.20, 1.00 },  -- 20
    { 0.18, 0.20, 0.28, 1.00 },  -- 21
    { 0.40, 0.70, 1.00, 1.00 },  -- 22
    { 8.0, 8.0 },  -- 23
    { 300, 320 },  -- 24
    { 0.22, 0.20, 0.28, 0.85 },  -- 25
    { 0.16, 0.18, 0.26, 1.00 },  -- 26
    { 0.24, 0.28, 0.42, 1.00 },  -- 27
    { 0.32, 0.38, 0.58, 1.00 },  -- 28
    { 0.20, 0.20, 0.28, 1.0 },  -- 29
    { 0.0, 0.0 },  -- 30
    { 0.62, 0.48, 0.08, 1.0 },  -- 31 (checklist row of the unpaid trade partner)
}

local M = {}

------------------------------------------------------------
-- LIMBUS / POD TIMERS  (private to module, in-memory only)
------------------------------------------------------------
local limbusTimer = { active=false, last_seen_epoch=0, last_seen_remaining=0 }
local podTimer    = { active=false, last_seen_epoch=0, last_seen_remaining=0 }
local POD_SECONDS = 5 * 60

------------------------------------------------------------
-- PAYOUT TABLE  (persisted via host cfg.limbus_payout)
------------------------------------------------------------
local PAYOUT_ROWS       = 18             -- max rows shown / stored
local PAYOUT_PLAYER_MAX = 16             -- FFXI names cap at 15 chars
local PAYOUT_NUM_MAX    = 16             -- Coin Total (free-form number)
local PAYOUT_RAND_MAX   = 4              -- Random: 3 digits (0-999) + null

local function limbus_clamp(n, lo, hi)
    if n < lo then return lo end
    if n > hi then return hi end
    return n
end

local function limbus_format(seconds)
    seconds = limbus_clamp(math.floor(seconds), 0, 86400)
    local h = math.floor(seconds / 3600)
    local m = math.floor((seconds % 3600) / 60)
    local s = seconds % 60
    if h > 0 then return string.format('%d:%02d:%02d', h, m, s) end
    return string.format('%02d:%02d', m, s)
end

local function timer_remaining(t)
    if not t.active then return 0 end
    local remain = t.last_seen_remaining - (os.time() - t.last_seen_epoch)
    return remain > 0 and remain or 0
end

local function timer_set(t, seconds)
    t.active = true
    t.last_seen_epoch = os.time()
    t.last_seen_remaining = limbus_clamp(seconds, 0, 86400)
end

local function timer_add(t, seconds)
    timer_set(t, timer_remaining(t) + seconds)
end

local function timer_clear(t)
    t.active = false
    t.last_seen_epoch = 0
    t.last_seen_remaining = 0
end

local function limbus_sanitize(line)
    if not line then return '' end
    return line:gsub('%c', ''):gsub('^%s+', ''):gsub('%s+$', '')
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
-- VORTEX BANNER
-- "A vortex materializes" in chat -> center-screen banner, built like
-- World Time's weather-change banner (draw-list text, hold then fade) but
-- with no sound. Toggle: cfg.limbus_vortex_msg (read as ~= false, default
-- on). Sits below the weather (-220) and day (-300) banners.
------------------------------------------------------------
local VX_TRIGGER    = 'a vortex materializes'   -- matched lowercase, unanchored
local VX_TEXT       = 'A Vortex Materializes'
local VX_COLOR      = { 0.55, 0.85, 1.00 }      -- light cyan
local VX_HOLD_SECS  = 4.0
local VX_FADE_SECS  = 1.0
local VX_TEXT_SCALE = 2.2
local VX_OFFSET_Y   = 140                       -- px above screen center

local _vx_active = false
local _vx_start  = 0
local _vx_text   = VX_TEXT
local _vx_dummy  = { 0, 0 }

local _scaling_ok, _scaling = pcall(require, 'scaling')
if not _scaling_ok then _scaling = nil end

local function vortex_trigger(text)
    _vx_text   = text or VX_TEXT
    _vx_start  = os.clock()
    _vx_active = true
end

------------------------------------------------------------
-- PAYOUT helpers
------------------------------------------------------------
-- New shape (persisted on cfg.limbus_payout):
--   { run1 = { total='', rows={ [i]={player='',random=''} } },
--     run2 = { total='', rows={ ... } } }
-- run1 = First Run (Highest Roll), run2 = Second Run (Lowest Roll).
-- The Coins column is COMPUTED from Coin Total + the /randoms, so it is
-- not stored. Defensive normalization migrates any legacy flat array
-- (old Player/Random/Coins rows) into run1 so old settings don't break.
local function make_run()
    local r = { total = '', sales = '', rows = {} }
    for i = 1, PAYOUT_ROWS do r.rows[i] = { player = '', random = '' } end
    return r
end

local function normalize_run(run)
    if type(run) ~= 'table' then run = {} end
    if type(run.total) ~= 'string' then run.total = tostring(run.total or '') end
    if type(run.sales) ~= 'string' then run.sales = tostring(run.sales or '') end
    if type(run.rows) ~= 'table' then run.rows = {} end
    for i = 1, PAYOUT_ROWS do
        local row = run.rows[i]
        if type(row) ~= 'table' then row = {}; run.rows[i] = row end
        if type(row.player) ~= 'string' then row.player = '' end
        if type(row.random) ~= 'string' then row.random = '' end
        row.coins = nil  -- computed now; drop any stored value
    end
    for i = #run.rows, PAYOUT_ROWS + 1, -1 do run.rows[i] = nil end
    return run
end

local function ensure_payout()
    if not cfg then return end
    local p = cfg.limbus_payout
    if type(p) ~= 'table' then p = {}; cfg.limbus_payout = p end

    -- Migrate legacy flat array ({ [1]={player,random,coins}, ... }) into run1.
    if p.run1 == nil and type(p[1]) == 'table' then
        local legacy = make_run()
        for i = 1, PAYOUT_ROWS do
            local old = p[i]
            if type(old) == 'table' then
                legacy.rows[i].player = type(old.player) == 'string' and old.player or ''
                legacy.rows[i].random = type(old.random) == 'string' and old.random or ''
            end
            p[i] = nil
        end
        p.run1 = legacy
    end

    p.run1 = normalize_run(p.run1 or make_run())
    p.run2 = normalize_run(p.run2 or make_run())
    -- Checklist Paid flags, kept per run (paid1 = First Run, paid2 = Second
    -- Run) so the checklist can be split by run. Older settings had one map
    -- (paid) for both runs; it is copied into both run maps once.
    if type(p.paid1) ~= 'table' or type(p.paid2) ~= 'table' then
        local old = p.paid
        p.paid1, p.paid2 = {}, {}
        if type(old) == 'table' then
            for k, v in pairs(old) do
                local c, s = false, false
                if type(v) == 'boolean' then
                    c, s = v, v
                elseif type(v) == 'table' then
                    c, s = v.c == true, v.s == true
                end
                p.paid1[k] = { c = c, s = s }
                p.paid2[k] = { c = c, s = s }
            end
        end
    end
    p.paid = nil

    -- Auto-tick-on-trade setting (self-provisioned on the live cfg, like the
    -- payout table itself, so no default_config edit is required). The coin
    -- currency is locked to Ancient Beastcoin (item id 1875).
    if type(cfg.limbus_auto_paid_trade) ~= 'boolean' then
        cfg.limbus_auto_paid_trade = true
    end
    -- Skim (Checklist tab): sales gil rounded down per player, leftover kept.
    if type(cfg.limbus_payout_skim) ~= 'boolean' then
        cfg.limbus_payout_skim = false
    end
    -- Split by Run (Checklist tab): one list per run instead of one merged list.
    if type(cfg.limbus_checklist_split) ~= 'boolean' then
        cfg.limbus_checklist_split = false
    end
end

local function payout_clear()
    if not cfg or type(cfg.limbus_payout) ~= 'table' then return end
    for _, key in ipairs({ 'run1', 'run2' }) do
        local run = cfg.limbus_payout[key]
        if type(run) == 'table' then
            run.total = ''
            run.sales = ''
            if type(run.rows) == 'table' then
                for i = 1, PAYOUT_ROWS do
                    local row = run.rows[i]
                    if type(row) == 'table' then row.player, row.random = '', '' end
                end
            end
        end
    end
    cfg.limbus_payout.paid1 = {}   -- reset checklist Paid flags too
    cfg.limbus_payout.paid2 = {}
    settings.save()
end

------------------------------------------------------------
-- Auto Fill / Record helpers
------------------------------------------------------------
-- Normalize a Random roll to digits only, 0-999 (max 3 chars). Empty /
-- non-numeric input becomes '' (treated as "no roll").
local function sanitize_roll(s)
    s = tostring(s or ''):gsub('%s', '')
    local low = s:lower()
    -- Exclusion marker "N/A": accept partial input while typing so the
    -- letters aren't stripped keystroke-by-keystroke.
    if low == 'n' or low == 'n/' then return s:upper() end
    if low == 'na' or low == 'n/a' then return 'N/A' end
    -- Otherwise digits only, 0-999.
    s = s:gsub('%D', '')
    if s == '' then return '' end
    if #s > 3 then s = s:sub(1, 3) end
    local n = tonumber(s)
    if n and n > 999 then s = '999' end
    return s
end

-- A Random of "N/A" removes the player from the payout entirely: they get
-- no base and no extra, so their share is spread across everyone else.
local function payout_is_na(v)
    return tostring(v or ''):upper() == 'N/A'
end

-- Parse a "/random" chat line into its name and number, tolerating server
-- wording differences. The reliable signature is "<name> rolls <n> out of
-- <m>"; we also accept a "Dice roll!" line without the "out of" tail. The
-- "out of" / "Dice roll" guard keeps ordinary chat ("Bob rolls a die") out.
local function parse_roll_line(line)
    if not line then return nil end
    local name, num = line:match('(%a+)%s+rolls%s+(%d+)%s+out of%s+%d+')
    if name and num then return name, num end
    if line:find('Dice roll', 1, true) then
        return line:match('(%a+)%s+rolls%s+(%d+)')
    end
    return nil
end

-- Recent /random rolls (only roll lines are kept), so the Record button can
-- back-fill rolls that were posted BEFORE it was switched on. In-memory,
-- oldest first. Each entry: { line, lname, num, t (os.time), used }.
-- "used" marks a roll that has already been placed into a cell, so First Run
-- and Second Run never take the same roll.
--   * Back-fill only uses rolls from the last BACKFILL_SECS (10 minutes).
--   * The log holds two runs' worth (ROLL_LOG_MAX = 2 x a full alliance),
--     so First Run's rolls are still there after Second Run's are posted.
-- See ROLL ASSIGNMENT below for which run a roll goes to.
local ROLL_LOG_MAX  = 36
local BACKFILL_SECS = 10 * 60
local roll_log = {}

-- Add a roll to the log: drops entries past the back-fill window, then the
-- oldest if over capacity. Returns the new entry.
local function roll_log_add(line, name, num)
    local now = os.time()
    while roll_log[1] and (now - roll_log[1].t) > BACKFILL_SECS do table.remove(roll_log, 1) end
    local ent = { line = line, lname = tostring(name):lower(), num = num, t = now, used = false }
    roll_log[#roll_log + 1] = ent
    while #roll_log > ROLL_LOG_MAX do table.remove(roll_log, 1) end
    return ent
end

-- Per-run chat-recording toggle, keyed by run id ('lp_run1'/'lp_run2').
-- In-memory only: recording is a transient capture mode, not a saved
-- setting. text_in keeps recording even while the config window is
-- closed, since it runs off the global chat event.
local payout_recording = {}
-- Standalone mini checklist window visibility (in-memory toggle).
local mini_open = { false }

-- Sort a run's rows A-Z by player name (case-insensitive). Each row moves as
-- a whole, so a player's Random stays with them; empty-name rows go to the
-- bottom in their current order. Returns true if the order changed.
local function payout_sort_rows(run)
    local list = {}
    for i = 1, PAYOUT_ROWS do list[i] = { row = run.rows[i], idx = i } end
    table.sort(list, function(x, y)
        local xn, yn = x.row.player, y.row.player
        local xe, ye = (xn == ''), (yn == '')
        if xe ~= ye then return ye end              -- named rows first
        if not xe then
            local xl, yl = xn:lower(), yn:lower()
            if xl ~= yl then return xl < yl end
        end
        return x.idx < y.idx                        -- stable otherwise
    end)
    local moved = false
    for i = 1, PAYOUT_ROWS do
        if list[i].idx ~= i then moved = true end
        run.rows[i] = list[i].row
    end
    return moved
end

-- Auto Fill: merge the current party + alliance roster into the table, then
-- sort the whole list alphabetically. Existing names (and their rolls) are
-- kept; any current member not already listed is added. Nothing is cleared,
-- so you can Auto Fill again as people join and it keeps building on what's
-- there.
local function payout_autofill(run)
    if type(run) ~= 'table' or type(run.rows) ~= 'table' then return end

    local names = {}
    pcall(function()
        local party = AshitaCore:GetMemoryManager():GetParty()
        if not party then return end
        for i = 0, 17 do
            if party:GetMemberIsActive(i) == 1 then
                local name = (party:GetMemberName(i) or ''):gsub('\0', '')
                if name ~= '' then names[#names + 1] = name end
            end
        end
    end)

    -- Names already present (case-insensitive) so we don't duplicate.
    local have = {}
    for i = 1, PAYOUT_ROWS do
        local pn = run.rows[i].player
        if pn ~= '' then have[pn:lower()] = true end
    end

    local changed = false
    for _, name in ipairs(names) do
        if not have[name:lower()] then
            for i = 1, PAYOUT_ROWS do
                if run.rows[i].player == '' then
                    run.rows[i].player = name
                    have[name:lower()] = true
                    changed = true
                    break
                end
            end
        end
    end
    if payout_sort_rows(run) then changed = true end
    if changed then settings.save() end
end

------------------------------------------------------------
-- ROLL ASSIGNMENT
-- A roll is only ever written to ONE run:
--   Live (Record on): if both runs are recording, a player's roll goes to
--     First Run while their First Run Random is empty, otherwise to Second
--     Run. So pressing Record on both runs before anyone rolls still sorts
--     each player's first roll into First Run and their next into Second.
--   Back-fill (Record pressed): only unused rolls from the last 10 minutes.
--     First Run takes each player's oldest one. Second Run takes the
--     oldest too, unless the player's First Run Random is still empty: then
--     that oldest roll is left for First Run and Second Run takes the next
--     one (or nothing yet). A roll whose number equals the value already in
--     the other run for that player (e.g. typed by hand) counts as that
--     run's roll and is skipped.
-- Only players already listed in a run are ever filled.
------------------------------------------------------------
local function payout_find_row(run, lname)
    if type(run) ~= 'table' or type(run.rows) ~= 'table' then return nil end
    for i = 1, PAYOUT_ROWS do
        local row = run.rows[i]
        if row and row.player ~= '' and row.player:lower() == lname then return row end
    end
    return nil
end

-- Live: a /random line while Record is on. Returns true if a cell was filled.
local function payout_record_roll(name, num)
    if not cfg or type(cfg.limbus_payout) ~= 'table' then return false end
    local lname = tostring(name):lower()
    local row1 = payout_recording.lp_run1 and payout_find_row(cfg.limbus_payout.run1, lname)
    local row2 = payout_recording.lp_run2 and payout_find_row(cfg.limbus_payout.run2, lname)
    -- Only an empty cell is filled: the first captured roll sticks until the
    -- Random is cleared.
    local target = nil
    if row1 and row1.random == '' then target = row1
    elseif row2 and row2.random == '' then target = row2 end
    if not target then return false end
    target.random = sanitize_roll(num)
    save_soon()
    return true
end

-- Back-fill one run's empty Random cells from the recent roll log (see ROLL
-- ASSIGNMENT). rid = 'lp_run1' / 'lp_run2'. Returns cells filled, and how
-- many players' rolls were left for First Run (Second Run only).
local function payout_fill_from_log(run, rid)
    if type(run) ~= 'table' or type(run.rows) ~= 'table' or not cfg then return 0, 0 end
    local is_second = (rid == 'lp_run2')
    local p     = cfg.limbus_payout or {}
    local other = is_second and p.run1 or p.run2
    local now   = os.time()
    local filled, kept = 0, 0
    for i = 1, PAYOUT_ROWS do
        local row = run.rows[i]
        if row and row.player ~= '' and row.random == '' then
            local lname = row.player:lower()
            -- this player's unused rolls in the window, oldest first
            local U = {}
            for _, ent in ipairs(roll_log) do
                if not ent.used and ent.lname == lname and (now - ent.t) <= BACKFILL_SECS then
                    U[#U + 1] = ent
                end
            end
            -- a roll matching the other run's value belongs to that run
            local orow = payout_find_row(other, lname)
            local ov   = orow and tonumber(orow.random)
            if ov then
                for k = 1, #U do
                    if tonumber(sanitize_roll(U[k].num)) == ov then table.remove(U, k); break end
                end
            end
            local pick
            if is_second and orow and orow.random == '' then
                pick = U[2]                       -- U[1] is First Run's
                if U[1] and not U[2] then kept = kept + 1 end
            else
                pick = U[1]
            end
            if pick then
                row.random = sanitize_roll(pick.num)
                pick.used = true
                filled = filled + 1
            end
        end
    end
    if filled > 0 then save_soon() end
    return filled, kept
end

-- Given a run's Coin Total (T) and its active players (rows with a
-- non-empty Player name, N of them):
--   base = floor(T / N)          -- everyone gets this
--   rem  = T - base*N            -- leftover that didn't divide evenly
-- The `rem` leftover coins go one-each to the top `rem` rollers when
-- highest==true (First Run) or the bottom `rem` rollers when
-- highest==false (Second Run), ranked by /random. A tie that straddles the
-- cutoff (only some of the tied players would get an extra) is NOT broken:
-- every tied player gets the same amount and the contested extras are held
-- back (`held`) until the tie is resolved, e.g. by a re-roll. Returns
-- coins[rowIndex] for every row (0 when inactive).
-- compute_split distributes an arbitrary pool `amount` (coins or sales)
-- across the run's players using identical rules; compute_coins is the
-- Coin Total case. With floor_only (sales gil when Skim is on) everyone
-- just gets the base and the leftover stays undistributed (given = 0).
------------------------------------------------------------
local function compute_split(run, highest, amount, floor_only)
    local coins = {}
    for i = 1, PAYOUT_ROWS do coins[i] = 0 end

    local total = math.floor(tonumber(amount) or 0)
    local active = 0        -- count of paying players (all get the base)
    local rolled = {}       -- paying players WITH a roll (eligible for extra)
    for i = 1, PAYOUT_ROWS do
        local row = run.rows[i]
        if row and row.player ~= '' and not payout_is_na(row.random) then
            active = active + 1
            local rnum = tonumber(row.random)
            if rnum ~= nil then
                rolled[#rolled + 1] = { idx = i, roll = rnum, order = i }
            end
        end
    end

    local n = active
    if n == 0 or total <= 0 then return coins, n, total, 0, 0, {}, 0 end

    local base = math.floor(total / n)
    local rem  = total - base * n
    for i = 1, PAYOUT_ROWS do
        local row = run.rows[i]
        if row and row.player ~= '' and not payout_is_na(row.random) then
            coins[i] = base
        end
    end

    -- Extra (leftover) coins go one-each to the top/bottom rollers first.
    -- No-roll players are lowest priority, but if the leftovers outnumber
    -- the rollers, a no-roll player takes the remaining coin rather than it
    -- going unassigned -- they're the last one who could get it. N/A players
    -- are never recipients.
    local given = 0
    -- cut[rowIndex] = true for rollers in a tie that straddles the extra-coin
    -- cutoff: same roll, but there aren't enough extras for all of them.
    -- They all get the base and the extras they'd fight over are `held`.
    -- Ties wholly above or below the cutoff change nothing.
    local cut = {}
    local held = 0
    if rem > 0 and not floor_only then
        table.sort(rolled, function(x, y)
            if x.roll ~= y.roll then
                if highest then return x.roll > y.roll else return x.roll < y.roll end
            end
            return x.order < y.order
        end)
        local recipients = {}
        for _, a in ipairs(rolled) do recipients[#recipients + 1] = a.idx end
        for i = 1, PAYOUT_ROWS do
            local row = run.rows[i]
            if row and row.player ~= '' and not payout_is_na(row.random)
               and tonumber(row.random) == nil then
                recipients[#recipients + 1] = i
            end
        end
        given = math.min(rem, #recipients)

        -- Rollers sort ahead of no-roll players, so only a cutoff that falls
        -- between two rollers with the same roll can split a tie. If it
        -- does, stop handing out extras at the first tied player: positions
        -- first_tied..given would have been decided by row order alone.
        if given >= 1 and given < #rolled
           and rolled[given].roll == rolled[given + 1].roll then
            local tie_roll = rolled[given].roll
            local first_tied = given
            while first_tied > 1 and rolled[first_tied - 1].roll == tie_roll do
                first_tied = first_tied - 1
            end
            for _, a in ipairs(rolled) do
                if a.roll == tie_roll then cut[a.idx] = true end
            end
            held  = given - first_tied + 1
            given = first_tied - 1
        end

        for k = 1, given do coins[recipients[k]] = coins[recipients[k]] + 1 end
    end

    return coins, n, total, rem, given, cut, held
end

-- Coin Total distribution (used for the Coins column + tooltip).
local function compute_coins(run, highest)
    return compute_split(run, highest, run.total)
end

------------------------------------------------------------
-- Layout constants (compact; each run lives in its own child
-- window so its width is bounded and it renders independently).
------------------------------------------------------------
local PAYOUT_RAND_W    = 60.0   -- Random column (fixed width; header fits)
local PAYOUT_COIN_W    = 52.0   -- Coins  column (fixed width; header fits)
local PAYOUT_TOTAL_W   = 92.0   -- Coin Total column (small, fixed)
local PAYOUT_TOTAL_OUTER = PAYOUT_TOTAL_W + 4.0
local RUN_GAP          = 14.0   -- gap between the two runs
local PAYOUT_CHILD_MIN = 176.0  -- per-run child width clamp (uses spare width)
local PAYOUT_CHILD_MAX = 340.0

------------------------------------------------------------
-- Render one run's contents (title + main table + Coin Total table).
-- Called inside a child window by render_payout.
------------------------------------------------------------
local function render_run(id, title, run, highest)
    local coins, n, total, rem, given, coin_cut, coin_held = compute_coins(run, highest)
    -- Sales gil is split by the same roll order unless Skim is on, so a tie
    -- can also hold back extra gil.
    local _, _, _, _, _, gil_cut, gil_held = compute_split(run, highest, run.sales,
                                                           cfg.limbus_payout_skim == true)

    imgui.PushStyleColor(ImGuiCol_Text, _K[1])
    imgui.Text(title)
    imgui.PopStyleColor(1)

    -- >= 5px of horizontal padding inside every cell.
    imgui.PushStyleVar(ImGuiStyleVar_CellPadding, _K[2])

    -- Button row: Auto Fill over the Player column, Record over Random.
    local avail = imgui.GetContentRegionAvail()           -- child content width
    local player_w = avail - PAYOUT_RAND_W - PAYOUT_COIN_W - 8.0
    if player_w < 60.0 then player_w = 60.0 end
    if imgui.Button('Auto Fill##' .. id, { player_w, 0 }) then
        payout_autofill(run)
    end
    if imgui.IsItemHovered() then
        imgui.SetTooltip('Add current party/alliance members to the list and sort it A-Z (keeps existing names and rolls).')
    end
    imgui.SameLine(0, 4)
    local rec = payout_recording[id]
    if rec then
        imgui.PushStyleColor(ImGuiCol_Button,        _K[3])
        imgui.PushStyleColor(ImGuiCol_ButtonHovered, _K[4])
    end
    if imgui.Button((rec and 'Recording' or 'Record') .. '##rec_' .. id,
                    { PAYOUT_RAND_W + PAYOUT_COIN_W, 0 }) then
        payout_recording[id] = not rec
        if not rec then
            -- Just switched ON: back-fill any rolls that were posted in chat
            -- before Record was pressed, then keep recording live.
            local nrecent = 0
            local tnow = os.time()
            for _, ent in ipairs(roll_log) do
                if (tnow - ent.t) <= BACKFILL_SECS then nrecent = nrecent + 1 end
            end
            local nfilled, nkept = payout_fill_from_log(run, id)
            local kept_txt = (nkept > 0)
                and (' %d left for First Run (its Random is still empty).'):format(nkept) or ''
            if nfilled > 0 then
                print(('[Codex] Limbus: filled %d roll%s from the last 10 minutes of chat.%s'):format(
                    nfilled, nfilled == 1 and '' or 's', kept_txt))
            else
                -- Nothing filled: show why (no recent rolls vs. names not on
                -- the list / already used) so it can be diagnosed at a glance.
                print(('[Codex] Limbus: back-fill found nothing to fill '
                    .. '(%d roll%s in the last 10 minutes).%s '
                    .. 'Rolls must appear in chat while the addon is loaded, and names must match the list.')
                    :format(nrecent, nrecent == 1 and '' or 's', kept_txt))
            end
        end
    end
    if rec then imgui.PopStyleColor(2) end
    if imgui.IsItemHovered() then
        imgui.SetTooltip(rec
            and 'Recording /random rolls for listed players. Click to stop.'
            or  'Record /random rolls into Random (listed players only). Also back-fills rolls\nfrom the last 10 minutes of chat. Each roll goes to one run only: a player\'s\nearlier roll is First Run\'s, the next one Second Run\'s.')
    end

    -- Main table: stretch columns fill the (bounded) child width, so the
    -- Coins column can never be clipped and the table never spills across
    -- the whole window.
    -- Player stretches to use the spare width; Random/Coins are fixed so
    -- their headers are never truncated.
    local main_flags = bit.bor(
        (ImGuiTableFlags_Borders or 0),
        (ImGuiTableFlags_RowBg   or 0)
    )
    local col_stretch = (ImGuiTableColumnFlags_WidthStretch or 0)
    local col_fixed   = (ImGuiTableColumnFlags_WidthFixed   or 0)

    if imgui.BeginTable('##' .. id .. '_tbl', 3, main_flags) then
        imgui.TableSetupColumn('Player', col_stretch, 1.0)
        imgui.TableSetupColumn('Random', col_fixed,   PAYOUT_RAND_W)
        imgui.TableSetupColumn('Coins',  col_fixed,   PAYOUT_COIN_W)

        -- Center-aligned header labels.
        imgui.TableNextRow()
        local headers = { 'Player', 'Random', 'Coins' }
        for c = 1, 3 do
            imgui.TableSetColumnIndex(c - 1)
            local htw = imgui.CalcTextSize(headers[c])
            local cw  = imgui.GetContentRegionAvail()
            if cw > htw then imgui.SetCursorPosX(imgui.GetCursorPosX() + (cw - htw) * 0.5) end
            imgui.TableHeader(headers[c])
        end

        -- Ties that matter: rollers whose shared roll straddles the extra
        -- coin (or extra gil) cutoff, from compute_split. Ties that don't
        -- change anyone's payout are not marked. Each cut holds at most one
        -- roll group. compute_split gives tied players the same payout and
        -- holds the contested extras (coin_held / gil_held) until resolved.
        local coin_names, gil_names = {}, {}
        for i = 1, PAYOUT_ROWS do
            if coin_cut[i] then coin_names[#coin_names + 1] = run.rows[i].player end
            if gil_cut[i]  then gil_names[#gil_names + 1]   = run.rows[i].player end
        end
        local tie_bg = imgui.GetColorU32(_K[5])
        local tie_target = ImGuiTableBgTarget_RowBg1 or 2

        for i = 1, PAYOUT_ROWS do
            local row = run.rows[i]
            imgui.TableNextRow()

            local tied = (coin_cut[i] or gil_cut[i]) and true or false
            if tied then
                -- Whole row in opaque red: row background (covers the Coins
                -- cell and padding) plus the Player and Random input frames.
                pcall(imgui.TableSetBgColor, tie_target, tie_bg)
                imgui.PushStyleColor(ImGuiCol_FrameBg,        _K[5])
                imgui.PushStyleColor(ImGuiCol_FrameBgHovered, _K[6])
                if ImGuiCol_FrameBgActive ~= nil then
                    imgui.PushStyleColor(ImGuiCol_FrameBgActive, _K[7])
                    tied = 3
                else
                    tied = 2
                end
            end

            -- Player (manual)
            imgui.TableSetColumnIndex(0)
            imgui.PushItemWidth(-1)
            local pbuf = { row.player }
            if imgui.InputText('##' .. id .. '_player_' .. i, pbuf, PAYOUT_PLAYER_MAX) then
                row.player = pbuf[1]; save_soon()
            end
            imgui.PopItemWidth()

            -- Random (manual)
            imgui.TableSetColumnIndex(1)
            imgui.PushItemWidth(-1)
            local rbuf = { row.random }
            if imgui.InputText('##' .. id .. '_random_' .. i, rbuf, PAYOUT_RAND_MAX) then
                row.random = sanitize_roll(rbuf[1]); save_soon()
            end
            imgui.PopItemWidth()

            if tied then
                imgui.PopStyleColor(tied)   -- tied = number of colors pushed
                if imgui.IsItemHovered() then
                    local lines = { 'Tie needs to be resolved (re-roll).' }
                    if coin_cut[i] then
                        lines[#lines + 1] = ('Tied for %d extra coin%s: %s'):format(
                            coin_held, coin_held == 1 and '' or 's', table.concat(coin_names, ', '))
                    end
                    if gil_cut[i] then
                        lines[#lines + 1] = ('Tied for %d extra gil: %s'):format(
                            gil_held, table.concat(gil_names, ', '))
                    end
                    lines[#lines + 1] = 'Until then they all get the same payout and the extra is held back.'
                    imgui.SetTooltip(table.concat(lines, '\n'))
                end
            end

            -- Coins (computed, centered, read-only)
            imgui.TableSetColumnIndex(2)
            local ctxt = (row.player ~= '') and tostring(coins[i]) or ''
            if ctxt ~= '' then
                local ctw = imgui.CalcTextSize(ctxt)
                local cw  = imgui.GetContentRegionAvail()
                if cw > ctw then imgui.SetCursorPosX(imgui.GetCursorPosX() + (cw - ctw) * 0.5) end
                imgui.AlignTextToFramePadding()
                imgui.Text(ctxt)
            end
        end

        imgui.EndTable()
    end

    -- Secondary table linked to the one above: Coin Total + Sales Total
    -- (2 columns, 1 input row) filling the run width. Sales is split the
    -- same way as coins and shown per-player on the Checklist tab.
    imgui.Dummy(_K[8])
    local total_flags = bit.bor(
        (ImGuiTableFlags_Borders or 0),
        (ImGuiTableFlags_RowBg   or 0)
    )
    local tcol = (ImGuiTableColumnFlags_WidthStretch or 0)
    if imgui.BeginTable('##' .. id .. '_total_tbl', 2, total_flags) then
        imgui.TableSetupColumn('Coin Total',  tcol, 1.0)
        imgui.TableSetupColumn('Sales Total', tcol, 1.0)

        imgui.TableNextRow()
        local th = { 'Coin Total', 'Sales Total' }
        for c = 1, 2 do
            imgui.TableSetColumnIndex(c - 1)
            local htw = imgui.CalcTextSize(th[c])
            local cw  = imgui.GetContentRegionAvail()
            if cw > htw then imgui.SetCursorPosX(imgui.GetCursorPosX() + (cw - htw) * 0.5) end
            imgui.TableHeader(th[c])
        end

        imgui.TableNextRow()

        imgui.TableSetColumnIndex(0)
        imgui.PushItemWidth(-1)
        local tbuf = { run.total }
        if imgui.InputText('##' .. id .. '_total', tbuf, PAYOUT_NUM_MAX) then
            run.total = tbuf[1]; save_soon()
        end
        imgui.PopItemWidth()
        if imgui.IsItemHovered() then
            if n > 0 and total > 0 then
                local tip = string.format(
                    '%d coins split among %d players: %d each, %d extra to the %s roll%s.',
                    total, n, math.floor(total / n), given,
                    highest and 'highest' or 'lowest', given == 1 and 'er' or 'ers')
                if coin_held > 0 then
                    tip = tip .. string.format(
                        '\n%d extra coin%s held: tie needs to be resolved (rows in red).',
                        coin_held, coin_held == 1 and '' or 's')
                end
                imgui.SetTooltip(tip)
            else
                imgui.SetTooltip('Total coins to split evenly among players with a name entered.')
            end
        end

        imgui.TableSetColumnIndex(1)
        imgui.PushItemWidth(-1)
        local sbuf = { run.sales }
        if imgui.InputText('##' .. id .. '_sales', sbuf, PAYOUT_NUM_MAX) then
            run.sales = sbuf[1]; save_soon()
        end
        imgui.PopItemWidth()
        if imgui.IsItemHovered() then
            if cfg.limbus_payout_skim then
                imgui.SetTooltip('Total sales (gil) split evenly, rounded down (Skim is on); per-player totals show on the Checklist tab.')
            elseif gil_held > 0 then
                imgui.SetTooltip(string.format(
                    'Total sales (gil) split the same way as coins; per-player totals show on the Checklist tab.'
                    .. '\n%d extra gil held: tie needs to be resolved (rows in red).', gil_held))
            else
                imgui.SetTooltip('Total sales (gil) split the same way as coins; per-player totals show on the Checklist tab.')
            end
        end

        imgui.EndTable()
    end

    imgui.PopStyleVar(1)  -- CellPadding
end

------------------------------------------------------------
-- M.render_payout -- both runs side by side (each in its own child
-- window), drawn in the Codex config window's Limbus > Payout sub-tab.
------------------------------------------------------------
function M.render_payout()
    if not cfg then return end
    ensure_payout()
    local p = cfg.limbus_payout

    -- Height that comfortably fits title + 18-row table + Coin Total.
    local frame = imgui.GetFrameHeight()
    local line  = imgui.GetTextLineHeight()
    local rowh  = frame + 6
    local child_h = (line + 6) + (frame + 8)                     -- title + button row
                    + (frame + PAYOUT_ROWS * rowh + 6) + 8       -- main table
                    + (frame + rowh + 6) + 30                    -- Coin Total + slack

    imgui.Indent(5)

    -- Use the available width: split the spare space between the two runs
    -- (clamped), so the Player column expands on a wider window.
    local avail = imgui.GetContentRegionAvail()
    local child_w = (avail - RUN_GAP - 8.0) * 0.5
    if child_w < PAYOUT_CHILD_MIN then child_w = PAYOUT_CHILD_MIN end
    if child_w > PAYOUT_CHILD_MAX then child_w = PAYOUT_CHILD_MAX end

    local ox, oy = imgui.GetCursorScreenPos()

    -- Transparent child background so the tables sit on the dark window
    -- background (the darker look from before the child windows).
    imgui.PushStyleColor(ImGuiCol_ChildBg, _K[9])

    imgui.BeginChild('##lp_child1', { child_w, child_h })
    render_run('lp_run1', 'First Run (Highest Roll)', p.run1, true)
    imgui.EndChild()

    imgui.SameLine(0, RUN_GAP)

    imgui.BeginChild('##lp_child2', { child_w, child_h })
    render_run('lp_run2', 'Second Run (Lowest Roll)', p.run2, false)
    imgui.EndChild()

    imgui.PopStyleColor(1)

    -- Vertical separator drawn in the gap between the two runs.
    do
        local dl   = imgui.GetWindowDrawList()
        local sepx = ox + child_w + RUN_GAP * 0.5
        dl:AddLine({ sepx, oy }, { sepx, oy + child_h },
                   imgui.GetColorU32(_K[10]), 1.0)
    end

    imgui.Unindent(5)

    imgui.Dummy(_K[11])
    imgui.PushStyleColor(ImGuiCol_Button,        _K[12])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered, _K[13])
    if imgui.Button('Clear Payout##limbus_payout_clear', _K[14]) then
        payout_clear()
    end
    imgui.PopStyleColor(2)
    if imgui.IsItemHovered() then
        imgui.SetTooltip('Empty both runs (players, randoms, and coin totals).')
    end
end

------------------------------------------------------------
-- M.render_checklist -- pay list for both runs.
-- Default: one row per unique player (case-insensitive), Coins = the sum of
-- what they earned in each run they were in, plus persistent Paid boxes.
-- Players in only one run still appear, with just that run's coins.
-- Split by Run (cfg.limbus_checklist_split): one list per run instead, each
-- with that run's amounts and its own Paid boxes.
------------------------------------------------------------
-- Build the pay lists. Every entry is
--   { name, key, coins, sales, cr = {run1, run2}, sr = {run1, run2} }
-- where coins/sales are the shown totals and cr/sr say how much of them each
-- run owes (a per-run entry has 0 for the other run). Returns the merged list
-- and { run1 list, run2 list }, all A-Z. Used by the Checklist tab, the mini
-- window and trade auto-pay.
local function payout_aggregate_cmp(a, b) return a.key < b.key end

local function agg_entry(list, index, name, key)
    local e = index[key]
    if not e then
        e = { name = name, key = key, coins = 0, sales = 0, cr = { 0, 0 }, sr = { 0, 0 } }
        index[key] = e
        list[#list + 1] = e
    end
    return e
end

local function agg_add(e, r, c, s)
    e.coins = e.coins + c
    e.sales = e.sales + s
    e.cr[r] = e.cr[r] + c
    e.sr[r] = e.sr[r] + s
end

local function payout_aggregate()
    ensure_payout()
    local p = cfg.limbus_payout
    local coins1 = compute_coins(p.run1, true)
    local coins2 = compute_coins(p.run2, false)
    local skim = cfg.limbus_payout_skim == true
    local sales1 = compute_split(p.run1, true,  p.run1.sales, skim)
    local sales2 = compute_split(p.run2, false, p.run2.sales, skim)

    local order, index = {}, {}
    local runs, rindex = { {}, {} }, { {}, {} }
    for r = 1, 2 do
        local rows, coins, sales = p.run1.rows, coins1, sales1
        if r == 2 then rows, coins, sales = p.run2.rows, coins2, sales2 end
        for i = 1, PAYOUT_ROWS do
            local row = rows[i]
            if row and row.player ~= '' then
                local key = row.player:lower()
                local c, s = coins[i] or 0, sales[i] or 0
                agg_add(agg_entry(order, index, row.player, key), r, c, s)
                agg_add(agg_entry(runs[r], rindex[r], row.player, key), r, c, s)
            end
        end
    end
    table.sort(order, payout_aggregate_cmp)   -- A-Z, case-insensitive
    table.sort(runs[1], payout_aggregate_cmp)
    table.sort(runs[2], payout_aggregate_cmp)
    return order, runs
end

------------------------------------------------------------
-- Paid flags are tracked per run (cfg.limbus_payout.paid1 / paid2) and per
-- category: coins (C) and sales (S), stored as paid[key] = { c = bool,
-- s = bool }. Older settings stored a single boolean meaning "fully paid";
-- that is read as both ticked.
--
-- A checklist entry's box for a category is ticked when every run that owes
-- something in that category is ticked, and ticking it sets each of those
-- runs. So a merged row covers both runs and a split row only its own, and
-- switching Split by Run keeps what was paid.
------------------------------------------------------------
local PAID_KEYS = { 'paid1', 'paid2' }

local function paid_get(paid, key)
    local v = paid[key]
    if type(v) == 'boolean' then
        return v, v                 -- legacy: one flag meant fully paid
    elseif type(v) == 'table' then
        return v.c == true, v.s == true
    end
    return false, false
end

local function paid_set(paid, key, c, s)
    paid[key] = { c = c and true or false, s = s and true or false }
end

-- Is category `which` ('c' or 's') ticked for `key` in run r?
local function run_paid(r, key, which)
    local c, s = paid_get(cfg.limbus_payout[PAID_KEYS[r]], key)
    if which == 'c' then return c end
    return s
end

local function run_paid_set(r, key, which, val)
    local m = cfg.limbus_payout[PAID_KEYS[r]]
    local c, s = paid_get(m, key)
    if which == 'c' then c = val else s = val end
    paid_set(m, key, c, s)
end

-- Per-run amounts an entry owes in a category.
local function entry_amounts(e, which)
    if which == 'c' then return e.cr end
    return e.sr
end

local function entry_paid(e, which)
    local amt = entry_amounts(e, which)
    local any = false
    for r = 1, 2 do
        if amt[r] > 0 then
            if not run_paid(r, e.key, which) then return false end
            any = true
        end
    end
    return any
end

local function entry_set_paid(e, which, val)
    local amt = entry_amounts(e, which)
    for r = 1, 2 do
        if amt[r] > 0 then run_paid_set(r, e.key, which, val) end
    end
end

-- Render a centered Paid checkbox for one category ('c' or 's'), or a muted
-- dash when that category is blank (nothing owed, so it is ignored).
local function render_paid_cell(e, id, which)
    local avail = imgui.GetContentRegionAvail()
    local owed = e.sales
    if which == 'c' then owed = e.coins end
    if owed <= 0 then
        local dash = '-'
        local dw   = imgui.CalcTextSize(dash)
        if avail > dw then imgui.SetCursorPosX(imgui.GetCursorPosX() + (avail - dw) * 0.5) end
        imgui.AlignTextToFramePadding()
        imgui.PushStyleColor(ImGuiCol_Text, _K[15])
        imgui.Text(dash)
        imgui.PopStyleColor(1)
        return
    end
    local box = { entry_paid(e, which) }
    if avail > 22 then imgui.SetCursorPosX(imgui.GetCursorPosX() + (avail - 22) * 0.5) end
    if imgui.Checkbox(id, box) then
        entry_set_paid(e, which, box[1])
        settings.save()
    end
end

------------------------------------------------------------
-- TRADE WATCH -- auto-tick "Paid" when the coins are handed out.
--
-- Adapted from Xyrel's 'tradelog' addon. We track only what WE place
-- in the trade window (outgoing packet 0x034) plus the trade partner's
-- name, and on a SUCCESSFUL trade (incoming 0x022, type 9) we tick that
-- player's Paid box -- provided the coins they were owed (and any owed
-- Sales gil) were actually placed in the window.
--
-- The "coins" currency is Ancient Beastcoin ("Anct. Beastcoin"), item id
-- 1875 (see COIN_ITEM_ID below).
------------------------------------------------------------

-- Little-endian byte readers (offset is 0-based; Lua strings are 1-based).
local function u8(data, off)
    return data:byte(off + 1)
end
local function u16(data, off)
    local a, b = data:byte(off + 1, off + 2)
    return a + (b * 0x100)
end
local function u32(data, off)
    local a, b, c, d = data:byte(off + 1, off + 4)
    return a + (b * 0x100) + (c * 0x10000) + (d * 0x1000000)
end

-- Gil in the OUTGOING 0x034 (Trade Item) packet: per Windower's packet
-- reference, gil sits at Inventory Index 0, and its Item id is 0xFFFF
-- (some sources say 0). Treat any of those as gil to be safe.
local function is_gil_entry(item, inv_index)
    return inv_index == 0 or item == 0xFFFF or item == 0
end

-- Current trade session (in-memory only).
local tradew = {
    active       = false,
    partner_id   = 0,
    partner_name = nil,
    mine         = {},   -- [inventory_index] = { item = id, count = n }
}

-- The "coins" currency is locked to Ancient Beastcoin ("Anct. Beastcoin"),
-- item id 1875.
local COIN_ITEM_ID = 1875

-- Session lifecycle -------------------------------------------------------
local function trade_reset()
    tradew.active       = false
    tradew.partner_id   = 0
    tradew.partner_name = nil
    tradew.mine         = {}
end

local function trade_begin()
    trade_reset()
    tradew.active = true
end

local function trade_ensure()
    if not tradew.active then trade_begin() end
end

local function trade_local_server_id()
    local sid = 0
    pcall(function()
        local party = AshitaCore:GetMemoryManager():GetParty()
        if party then sid = party:GetMemberServerId(0) or 0 end
    end)
    return sid
end

-- Turn a trade partner's server id into a name by scanning the entity table.
local function trade_name_by_server_id(sid)
    if not sid or sid == 0 then return nil end
    local name
    pcall(function()
        local ent = AshitaCore:GetMemoryManager():GetEntity()
        if not ent then return end
        for i = 0, 2303 do
            if ent:GetServerId(i) == sid then
                local n = ent:GetName(i)
                if n and #n > 0 then name = n; return end
            end
        end
    end)
    if name then
        name = name:gsub('%z', ''):gsub('%s+$', '')
    end
    return name
end

-- Trade packets sometimes carry OUR id in the "player" field; ignore that.
local function trade_set_partner(sid)
    if not sid or sid == 0 then return end
    if sid == trade_local_server_id() then return end
    if tradew.partner_id == sid and tradew.partner_name then return end
    tradew.partner_id = sid
    local name = trade_name_by_server_id(sid)
    if name then tradew.partner_name = name end
end

-- Sum what we placed in the window: Beastcoin count and gil.
local function trade_totals()
    local coins, gil, placed_any = 0, 0, false
    for _, entry in pairs(tradew.mine) do
        if entry and entry.count and entry.count > 0 then
            placed_any = true
            if entry.gil then
                gil = gil + entry.count
            elseif entry.item == COIN_ITEM_ID then
                coins = coins + entry.count
            end
        end
    end
    return coins, gil, placed_any
end

-- Tick category `which` ('c' coins, 's' sales) for the runs a trade paid.
-- `given` is what was handed over (Beastcoins or gil). When it covers
-- everything still unpaid in that category, every unpaid run is ticked.
-- With Split by Run on, runs are otherwise ticked one at a time in order
-- (First Run, then Second Run) while `given` still covers that run, so
-- paying after each run works. Ticked runs are marked in `ticked`.
-- Returns true when anything was newly ticked.
local function autopay_category(e, which, given, split, ticked)
    local amt = entry_amounts(e, which)
    local unpaid = 0
    for r = 1, 2 do
        if amt[r] > 0 and not run_paid(r, e.key, which) then unpaid = unpaid + amt[r] end
    end
    if unpaid <= 0 or given <= 0 then return false end
    local left, any = given, false
    for r = 1, 2 do
        if amt[r] > 0 and not run_paid(r, e.key, which) then
            -- ">=" so handing over extra still counts.
            if given >= unpaid or (split and left >= amt[r]) then
                run_paid_set(r, e.key, which, true)
                left = left - amt[r]
                ticked[r] = true
                any = true
            end
        end
    end
    return any
end

-- On a successful trade, tick the partner's Paid boxes. The coins (C) and
-- sales (S) categories are checked INDEPENDENTLY and remembered: whichever
-- one this trade fulfilled gets ticked and stays ticked, so a later trade
-- can settle the other. A category with 0 owed is blank and ignored.
local function trade_try_autopay()
    if not cfg or not cfg.limbus_auto_paid_trade then return end
    local pname = tradew.partner_name
    if not pname or pname == '' then return end
    local key = pname:lower()

    local order = payout_aggregate()
    local entry
    for _, e in ipairs(order) do
        if e.key == key then entry = e; break end
    end
    if not entry then return end          -- partner isn't on the pay list

    local coins_given, gil_given, placed_any = trade_totals()
    if not placed_any then return end     -- we only received; nothing handed out

    local split  = cfg.limbus_checklist_split == true
    local ticked = { false, false }
    local got_c  = autopay_category(entry, 'c', coins_given, split, ticked)
    local got_s  = autopay_category(entry, 's', gil_given,   split, ticked)
    if not got_c and not got_s then return end   -- nothing newly met
    save_soon()

    local parts = {}
    if got_c then
        parts[#parts + 1] = tostring(coins_given) .. ' coin' .. (coins_given == 1 and '' or 's')
    end
    if got_s then
        parts[#parts + 1] = tostring(gil_given) .. ' gil'
    end
    local where = ''
    if split and ticked[1] ~= ticked[2] then
        if ticked[1] then where = ', First Run' else where = ', Second Run' end
    end
    print(('[Codex] Limbus: marked %s Paid (%s%s).'):format(entry.name, table.concat(parts, ' + '), where))
end

-- Checklist row highlight: while a trade window is open with a listed
-- player who still has an owed category (C or S) unticked, their whole row
-- is tinted (_K[31]). It clears when the trade ends (success or cancel).
-- In a split list only that run's amounts count.
local function trade_row_highlighted(e)
    if not tradew.active or not tradew.partner_name then return false end
    if tradew.partner_name:lower() ~= e.key then return false end
    if e.coins > 0 and not entry_paid(e, 'c') then return true end
    return e.sales > 0 and not entry_paid(e, 's')
end

------------------------------------------------------------
-- Checklist tables (shared by the Checklist tab and the mini window).
-- `L` is the layout below; `v` is 0 for the merged list, or the run (1/2)
-- of a split list, which picks the table and checkbox ids.
------------------------------------------------------------
local CL_RUN_TITLES = { 'First Run (Highest Roll)', 'Second Run (Lowest Roll)' }

local CL_TAB = {
    widths  = { 120.0, 48.0, 66.0, 64.0, 64.0 },
    outer   = { 120.0 + 48.0 + 66.0 + 64.0 + 64.0 + 8.0, 0.0 },
    headers = { 'Player', 'Coins', 'Sales', 'Paid (C)', 'Paid (S)' },
    tbl     = { [0] = '##limbus_checklist_tbl', '##limbus_checklist_tbl1', '##limbus_checklist_tbl2' },
    ids     = { [0] = { '##paidc_', '##paids_' }, { '##paidc1_', '##paids1_' }, { '##paidc2_', '##paids2_' } },
}

local CL_MINI = {
    widths  = { 0.0, 42.0, 54.0, 46.0, 46.0 },   -- Player stretches
    outer   = nil,
    headers = { 'Player', 'Coins', 'Sales', 'P(C)', 'P(S)' },
    tbl     = { [0] = '##limbus_mini_tbl', '##limbus_mini_tbl1', '##limbus_mini_tbl2' },
    ids     = { [0] = { '##mini_paidc_', '##mini_paids_' }, { '##mini_paidc1_', '##mini_paids1_' }, { '##mini_paidc2_', '##mini_paids2_' } },
}

local function cl_centered_text(txt)
    local tw = imgui.CalcTextSize(txt)
    local cw = imgui.GetContentRegionAvail()
    if cw > tw then imgui.SetCursorPosX(imgui.GetCursorPosX() + (cw - tw) * 0.5) end
    imgui.AlignTextToFramePadding()
    imgui.Text(txt)
end

local function draw_checklist_table(L, list, v)
    local tbl_flags = bit.bor(
        (ImGuiTableFlags_Borders or 0),
        (ImGuiTableFlags_RowBg   or 0)
    )
    local col_stretch = (ImGuiTableColumnFlags_WidthStretch or 0)
    local col_fixed   = (ImGuiTableColumnFlags_WidthFixed   or 0)

    -- Player stretches; the rest stay fixed so headers ("Paid (C)" etc.)
    -- are never squeezed. Paid (C) tracks coins, Paid (S) tracks sales.
    local open
    if L.outer then
        open = imgui.BeginTable(L.tbl[v], 5, tbl_flags, L.outer)
    else
        open = imgui.BeginTable(L.tbl[v], 5, tbl_flags)
    end
    if not open then return end

    local headers = L.headers
    imgui.TableSetupColumn(headers[1], col_stretch, 1.0)
    for c = 2, 5 do
        imgui.TableSetupColumn(headers[c], col_fixed, L.widths[c])
    end

    imgui.TableNextRow()
    for c = 1, 5 do
        imgui.TableSetColumnIndex(c - 1)
        local htw = imgui.CalcTextSize(headers[c])
        local cw  = imgui.GetContentRegionAvail()
        if cw > htw then imgui.SetCursorPosX(imgui.GetCursorPosX() + (cw - htw) * 0.5) end
        imgui.TableHeader(headers[c])
    end

    local ids = L.ids[v]
    for _, e in ipairs(list) do
        imgui.TableNextRow()
        if trade_row_highlighted(e) then
            pcall(imgui.TableSetBgColor, ImGuiTableBgTarget_RowBg1 or 2, imgui.GetColorU32(_K[31]))
        end

        imgui.TableSetColumnIndex(0)
        imgui.AlignTextToFramePadding()
        imgui.Text(e.name)

        imgui.TableSetColumnIndex(1)
        cl_centered_text(tostring(e.coins))

        imgui.TableSetColumnIndex(2)
        cl_centered_text(tostring(e.sales))

        imgui.TableSetColumnIndex(3)
        render_paid_cell(e, ids[1] .. e.key, 'c')

        imgui.TableSetColumnIndex(4)
        render_paid_cell(e, ids[2] .. e.key, 's')
    end

    imgui.EndTable()
end

-- The merged list, or with Split by Run on, a titled list per run.
local function draw_checklist_lists(L, order, runs)
    if cfg.limbus_checklist_split ~= true then
        draw_checklist_table(L, order, 0)
        return
    end
    for r = 1, 2 do
        if r == 2 then imgui.Dummy(_K[11]) end
        imgui.PushStyleColor(ImGuiCol_Text, _K[1])
        imgui.Text(CL_RUN_TITLES[r])
        imgui.PopStyleColor(1)
        if #runs[r] == 0 then
            imgui.PushStyleColor(ImGuiCol_Text, _K[16])
            imgui.Text('No players in this run.')
            imgui.PopStyleColor(1)
        else
            draw_checklist_table(L, runs[r], r)
        end
    end
end

function M.render_checklist()
    if not cfg then return end
    local order, runs = payout_aggregate()

    imgui.Indent(5)

    -- ---- Auto-tick-on-trade control ----------------------------------
    local auto_var = { cfg.limbus_auto_paid_trade == true }
    if imgui.Checkbox('Auto-Tick Paid When Traded##limbus_autopaid', auto_var) then
        cfg.limbus_auto_paid_trade = auto_var[1]
        settings.save()
    end
    if imgui.IsItemHovered() then
        imgui.SetTooltip('When you complete a trade with a listed player, tick their Paid boxes automatically.\n'
            .. 'Paid (C) = Ancient Beastcoins, Paid (S) = sales gil. Each is checked on its own and\n'
            .. 'remembered, so you can pay coins and gil in separate trades; a 0-owed category is ignored.\n'
            .. 'With Split by Run on, a trade that covers only one run ticks that run.')
    end

    -- ---- Skim: round sales gil down --------------------------------------
    imgui.SameLine(0, 16)
    local skim_var = { cfg.limbus_payout_skim == true }
    if imgui.Checkbox('Skim##limbus_skim', skim_var) then
        cfg.limbus_payout_skim = skim_var[1]
        settings.save()
    end
    if imgui.IsItemHovered() then
        imgui.SetTooltip('Round each player\'s sales gil down.')
    end

    -- ---- Split by Run -----------------------------------------------------
    imgui.SameLine(0, 16)
    local split_var = { cfg.limbus_checklist_split == true }
    if imgui.Checkbox('Split by Run##limbus_cl_split', split_var) then
        cfg.limbus_checklist_split = split_var[1]
        settings.save()
    end
    if imgui.IsItemHovered() then
        imgui.SetTooltip('Show a separate list for each run, with that run\'s coins and sales and its own\n'
            .. 'Paid boxes, so you can pay out after each run. The mini checklist follows this too.\n'
            .. 'Paid ticks carry over when you switch: a merged row is ticked once both runs are.')
    end

    imgui.Separator()

    if #order == 0 then
        imgui.PushStyleColor(ImGuiCol_Text, _K[16])
        imgui.Text('No players yet. Fill in the Payout tab first.')
        imgui.PopStyleColor(1)
        imgui.Unindent(5)
        return
    end

    imgui.PushStyleVar(ImGuiStyleVar_CellPadding, _K[2])
    imgui.PushStyleColor(ImGuiCol_ChildBg, _K[9])
    draw_checklist_lists(CL_TAB, order, runs)
    imgui.PopStyleColor(1)   -- ChildBg
    imgui.PopStyleVar(1)     -- CellPadding

    imgui.Dummy(_K[11])
    imgui.PushStyleColor(ImGuiCol_Button,        _K[12])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered, _K[13])
    if imgui.Button((mini_open[1] and 'Hide Mini Checklist' or 'Open Mini Checklist')
                    .. '##limbus_mini_toggle', { 170, 0 }) then
        mini_open[1] = not mini_open[1]
    end
    imgui.PopStyleColor(2)
    if imgui.IsItemHovered() then
        imgui.SetTooltip('Pop out a small movable checklist window. Paid checks there update this list too.')
    end

    imgui.Unindent(5)
end

------------------------------------------------------------
-- M.render_mini_checklist -- small standalone, movable checklist window.
-- Shares the same paid flags as the Checklist tab, so ticking Paid here
-- updates the tab (and vice-versa), and follows its Split by Run setting.
-- Rendered every frame by Codex; gates its own visibility via mini_open.
------------------------------------------------------------
function M.render_mini_checklist()
    if not cfg then return end
    if not mini_open[1] then return end

    local order, runs = payout_aggregate()

    imgui.PushStyleColor(ImGuiCol_WindowBg,         _K[17])
    imgui.PushStyleColor(ImGuiCol_TitleBg,          _K[18])
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    _K[18])
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, _K[18])
    imgui.PushStyleColor(ImGuiCol_Border,           _K[19])
    imgui.PushStyleColor(ImGuiCol_FrameBg,          _K[20])
    imgui.PushStyleColor(ImGuiCol_FrameBgHovered,   _K[21])
    imgui.PushStyleColor(ImGuiCol_CheckMark,        _K[22])
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding, 6.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,  _K[23])
    imgui.PushStyleVar(ImGuiStyleVar_FrameRounding,  4.0)

    imgui.SetNextWindowSize(_K[24], ImGuiCond_FirstUseEver)
    local flags = (ImGuiWindowFlags_NoFocusOnAppearing or 0)
    local visible = imgui.Begin('Limbus Checklist###limbus_mini_checklist', mini_open, flags)

    if visible then
        if #order == 0 then
            imgui.PushStyleColor(ImGuiCol_Text, _K[16])
            imgui.Text('No players yet.')
            imgui.PopStyleColor(1)
        else
            imgui.PushStyleVar(ImGuiStyleVar_CellPadding, _K[2])
            draw_checklist_lists(CL_MINI, order, runs)
            imgui.PopStyleVar(1)  -- CellPadding
        end
    end

    imgui.End()
    imgui.PopStyleVar(3)
    imgui.PopStyleColor(8)
end

------------------------------------------------------------
-- M.render -- limbus timer HUD window (UNCHANGED readout popup)
------------------------------------------------------------
-- Window text helper, defined once instead of as a new closure every frame.
-- M.render sets limbus_dt (draw list, font, size, scale ratio) before use.
local limbus_dt = { dl = nil, font = nil, fs = 0, ratio = 1 }
local limbus_dt_p, limbus_dt_c, limbus_dt_d = { 0, 0 }, { 0, 0, 0, 0 }, { 0, 0 }
local function limbus_draw_text(text, cr, cg, cb, ca)
    local st = limbus_dt
    local tx, ty = imgui.GetCursorScreenPos()
    limbus_dt_p[1] = tx; limbus_dt_p[2] = ty
    limbus_dt_c[1] = cr; limbus_dt_c[2] = cg; limbus_dt_c[3] = cb; limbus_dt_c[4] = ca
    st.dl:AddText(st.font, st.fs, limbus_dt_p, imgui.GetColorU32(limbus_dt_c), text)
    local tw = imgui.CalcTextSize(text)
    limbus_dt_d[1] = tw * st.ratio; limbus_dt_d[2] = st.fs
    imgui.Dummy(limbus_dt_d)
end

function M.render()
    if not cfg then return end
    if not cfg.show_limbus then return end
    if cfg.limbus_hide_on_menu and helpers.is_menu_open() then return end
    if cfg.limbus_only_in_zone and not limbusTimer.active and not podTimer.active then
        return
    end

    if vt.limbus_first_draw then
        imgui.SetNextWindowPos({ cfg.limbus_win_x, cfg.limbus_win_y }, ImGuiCond_Always)
        vt.limbus_first_draw = false
    end

    local scale   = 1.0  -- UI scale removed; limbus_font_scale handles all sizing now
    local padding = { 10.0 * scale, 8.0 * scale }
    local spacing = { 6.0 * scale, 4.0 * scale }

    imgui.PushStyleColor(ImGuiCol_WindowBg,  { cfg.limbus_bg_color_r, cfg.limbus_bg_color_g, cfg.limbus_bg_color_b, cfg.limbus_bg_color_a })
    imgui.PushStyleColor(ImGuiCol_Border,    _K[25])
    imgui.PushStyleColor(ImGuiCol_TitleBg,          _K[18])
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    _K[18])
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, _K[18])
    -- Button colors (also style the X close button's hover circle).
    imgui.PushStyleColor(ImGuiCol_Button,           _K[26])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,    _K[27])
    imgui.PushStyleColor(ImGuiCol_ButtonActive,     _K[28])
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,   5.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,    padding)
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,      spacing)

    local flags = bit.bor(
        ImGuiWindowFlags_NoScrollbar,
        ImGuiWindowFlags_AlwaysAutoResize,
        ImGuiWindowFlags_NoFocusOnAppearing,
        cfg.limbus_lock_ui and ImGuiWindowFlags_NoMove or 0
    )

    local visible = imgui.Begin('Limbus###Limbus_codex', vt.limbus_open, flags)

    -- ImGui's native X close button writes vt.limbus_open[1] = false.
    -- Sync that into cfg.show_limbus so the choice persists across
    -- zone-ins (which otherwise re-bootstrap the window from cfg).
    -- Runs OUTSIDE the visible branch so X-clicks on a collapsed window
    -- still take effect.
    if not vt.zoning and not vt.limbus_open[1] and cfg.show_limbus then
        cfg.show_limbus = false
        settings.save()
    end

    -- Title-bar gear icon: drawn AFTER Begin and OUTSIDE the visible
    -- branch so it remains visible and clickable when the window is
    -- collapsed. The helper only uses GetWindowPos/Size, GetFrameHeight,
    -- GetMousePos, and the window draw list -- all valid for collapsed
    -- windows.
    helpers.draw_titlebar_gear('limbus', scale, function()
        vt.config_open[1] = not vt.config_open[1]
        vt.cfg_tab = 2
    end)

    if visible then
        local dl        = imgui.GetWindowDrawList()
        local font      = imgui.GetFont()
        local base_font = imgui.GetTextLineHeight()
        local fs        = cfg.limbus_font_scale * base_font * scale
        local fs_ratio  = fs / base_font

        limbus_dt.dl, limbus_dt.font, limbus_dt.fs, limbus_dt.ratio = dl, font, fs, fs_ratio
        local draw_limbus_text = limbus_draw_text

        local label_col = math.floor(imgui.CalcTextSize('Omega Pods:') * fs_ratio + 18 * scale)

        imgui.BeginGroup()

        if cfg.show_limbus_timer then
            local remain = timer_remaining(limbusTimer)
            local lstr   = limbusTimer.active and limbus_format(remain) or '--:--'
            local lr, lg, lb = 0.55, 0.90, 0.55
            if limbusTimer.active then
                if remain < 300 then lr,lg,lb = 1.0, 0.35, 0.35
                elseif remain < 600 then lr,lg,lb = 1.0, 0.80, 0.25 end
            end
            draw_limbus_text('Zone Timer:', 0.65, 0.78, 0.92, 1.0)
            imgui.SameLine(label_col, 0)
            draw_limbus_text(lstr, lr, lg, lb, 1.0)
        end

        if cfg.show_pod_timer then
            local premain = timer_remaining(podTimer)
            local pstr    = podTimer.active and limbus_format(premain) or '--:--'
            local pr, pg, pb = 0.55, 0.90, 0.55
            if podTimer.active then
                if premain < 60 then pr,pg,pb = 1.0, 0.35, 0.35
                elseif premain < 120 then pr,pg,pb = 1.0, 0.80, 0.25 end
            end
            draw_limbus_text('Omega Pods:', 0.65, 0.78, 0.92, 1.0)
            imgui.SameLine(label_col, 0)
            draw_limbus_text(pstr, pr, pg, pb, 1.0)
        end

        imgui.EndGroup()

        if limbusTimer.active and timer_remaining(limbusTimer) == 0 then
            imgui.PushStyleColor(ImGuiCol_Separator, _K[29])
            imgui.Separator()
            imgui.PopStyleColor(1)
            draw_limbus_text('LIMBUS TIME UP', 1.0, 0.20, 0.20, 1.0)
        end
        if podTimer.active and timer_remaining(podTimer) == 0 then
            imgui.PushStyleColor(ImGuiCol_Separator, _K[29])
            imgui.Separator()
            imgui.PopStyleColor(1)
            draw_limbus_text('PODS READY', 0.35, 1.0, 0.55, 1.0)
        end

        local px, py = imgui.GetWindowPos()
        if not cfg.limbus_lock_ui then
            if math.abs(px - cfg.limbus_win_x) > 0.5 or math.abs(py - cfg.limbus_win_y) > 0.5 then
                cfg.limbus_win_x = px
                cfg.limbus_win_y = py
                save_soon()
            end
        end
    end

    imgui.End()
    imgui.PopStyleVar(4)
    imgui.PopStyleColor(8)
end

------------------------------------------------------------
-- M.text_in -- parse limbus chat lines for timer state
------------------------------------------------------------
function M.text_in(e)
    local raw  = e.message_modified or e.message or ''
    -- Cleaned once per line by the host and shared with the other modules
    -- (falls back to the local sanitizer if the helper is missing).
    local line = (helpers and helpers.chat_clean) and helpers.chat_clean(raw) or limbus_sanitize(raw)
    if line == '' then return end

    -- /random capture ("Dice roll! <name> rolls <n>!"). Only roll lines go
    -- into the back-fill log. Recorded live into any run whose Record toggle
    -- is on; payout_record_roll ignores names not already in that table. If
    -- it fills a cell, mark this log entry used so the same roll isn't
    -- re-applied by a later back-fill.
    local dn, dr = parse_roll_line(line)
    if dn and dr then
        local ent = roll_log_add(line, dn, dr)
        if payout_record_roll(dn, dr) then ent.used = true end
        return
    end

    -- Vortex: only flags the banner here; drawing happens in
    -- M.render_vortex_popup (no I/O in text_in).
    local lower = (helpers and helpers.chat_lower) and helpers.chat_lower(raw) or line:lower()
    if cfg and cfg.limbus_vortex_msg ~= false
        and lower:find(VX_TRIGGER, 1, true) then
        vortex_trigger(VX_TEXT)
        return
    end

    -- Leaving Limbus: the ambient hum stops. Clear both timers so the
    -- window resets even if no zone-change event fires (the run is over).
    if line:find('You can no longer hear a faint hum', 1, true) then
        timer_clear(limbusTimer)
        timer_clear(podTimer)
        return
    end

    if line:find('Pod Ejection', 1, true) then
        timer_set(podTimer, POD_SECONDS)
        return
    end

    local entry_min = line:match('You may stay in Limbus for%s+(%d+)%s+minute')
    if entry_min then
        timer_set(limbusTimer, tonumber(entry_min) * 60)
        return
    end

    local ext_min = line:match('extended%s+(%d+)%s+minute')
    if ext_min then
        timer_add(limbusTimer, tonumber(ext_min) * 60)
        return
    end

    local resync_min = line:match('You have%s+(%d+)%s+minute.*left in Limbus')
    if resync_min then
        timer_set(limbusTimer, tonumber(resync_min) * 60)
        return
    end
end

------------------------------------------------------------
-- M.zone_reset -- called by Codex on zone-out so the timers
-- are cleared along with the rest of the zone-scoped state.
-- M.clear_zone_timer / M.clear_pod_timer -- called by the config
-- menu's Clear buttons in the Limbus tab.
--
-- Note: the Payout table is user-entered data, NOT zone-scoped, so it is
-- intentionally left untouched on zone changes.
------------------------------------------------------------
function M.zone_reset()
    timer_clear(limbusTimer)
    timer_clear(podTimer)
    trade_reset()   -- zoning closes any trade window
end

function M.clear_zone_timer() timer_clear(limbusTimer) end
function M.clear_pod_timer()  timer_clear(podTimer) end

-- Stubs for fan-out symmetry
function M.command(e)   return false end
function M.unload()     end

------------------------------------------------------------
-- Trade packet handlers (drive the Checklist auto-tick).
-- packet_out watches items WE place; packet_in watches trade state.
------------------------------------------------------------
function M.packet_out(e)
    if cfg and cfg.limbus_disabled then return end
    if e.id == 0x034 then                 -- Trade Item (ours)
        if e.size < 0x0C then return end
        trade_ensure()
        local count     = u32(e.data, 0x04)
        local item      = u16(e.data, 0x08)
        local inv_index = u8(e.data, 0x0A)
        if count == 0 then
            tradew.mine[inv_index] = nil          -- item pulled back out
        else
            tradew.mine[inv_index] = {
                item  = item,
                count = count,
                gil   = is_gil_entry(item, inv_index),
            }
        end
    end
end

function M.packet_in(e)
    if cfg and cfg.limbus_disabled then return end
    if e.id == 0x021 then                 -- Trade requested by the other party
        if e.size < 0x08 then return end
        trade_set_partner(u32(e.data, 0x04))
    elseif e.id == 0x022 then             -- Trade action (state change)
        if e.size < 0x0C then return end
        local player = u32(e.data, 0x04)
        local ttype  = u32(e.data, 0x08)
        if ttype == 0 then                -- started
            -- Keep the partner learned from 0x021 in case this packet
            -- carries our own id (needed for the Checklist row highlight).
            local pid, pname = tradew.partner_id, tradew.partner_name
            trade_begin()
            trade_set_partner(player)
            if not tradew.partner_name and pname then
                tradew.partner_id, tradew.partner_name = pid, pname
            end
        elseif ttype == 2 then            -- accepted by other party
            trade_set_partner(player)
        elseif ttype == 9 then            -- SUCCESSFUL
            trade_set_partner(player)
            if tradew.active then
                pcall(trade_try_autopay)
            end
            trade_reset()
        elseif ttype == 1 then            -- canceled
            trade_reset()
        end
    end
end

------------------------------------------------------------
-- M.render_vortex_popup -- draws the vortex banner while it is active.
-- Called every frame by the host (independent of the Limbus window, so
-- it shows even when that window is closed or hidden out of zone).
------------------------------------------------------------
function M.render_vortex_popup()
    if not _vx_active or not cfg then return end
    -- Always shown, even while an in-game menu is open ("Hide in game
    -- menus" only applies to the Limbus window itself).

    local elapsed = os.clock() - _vx_start
    if elapsed >= VX_HOLD_SECS + VX_FADE_SECS then
        _vx_active = false
        return
    end
    local alpha = 1.0
    if elapsed > VX_HOLD_SECS then
        alpha = 1.0 - (elapsed - VX_HOLD_SECS) / VX_FADE_SECS
        if alpha < 0.0 then alpha = 0.0 end
    end

    local font = imgui.GetFont()
    local fs   = imgui.GetTextLineHeight() * VX_TEXT_SCALE
    local tw   = imgui.CalcTextSize(_vx_text)
    local pad_x = math.ceil(fs * 0.6)
    local sfw  = tw * VX_TEXT_SCALE + pad_x * 2
    local sfh  = math.ceil(fs * 1.2)

    local sw = (_scaling and _scaling.window and _scaling.window.w) or 1920
    local sh = (_scaling and _scaling.window and _scaling.window.h) or 1080
    imgui.SetNextWindowPos({ (sw * 0.5) - (sfw * 0.5), (sh * 0.5) - VX_OFFSET_Y - (sfh * 0.5) }, ImGuiCond_Always)
    imgui.SetNextWindowBgAlpha(0.0)

    local flags = bit.bor(
        ImGuiWindowFlags_NoTitleBar,
        ImGuiWindowFlags_NoResize,
        ImGuiWindowFlags_NoMove,
        ImGuiWindowFlags_NoScrollbar,
        ImGuiWindowFlags_AlwaysAutoResize,
        ImGuiWindowFlags_NoFocusOnAppearing,
        ImGuiWindowFlags_NoNav
    )

    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding, _K[30])
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 0.0)
    if imgui.Begin('##codex_limbus_vortex_popup', true, flags) then
        local dl = imgui.GetWindowDrawList()
        local ox, oy = imgui.GetCursorScreenPos()
        local col = imgui.GetColorU32({ VX_COLOR[1], VX_COLOR[2], VX_COLOR[3], alpha })
        dl:AddText(font, fs, { ox + pad_x, oy }, col, _vx_text)
        _vx_dummy[1] = sfw; _vx_dummy[2] = sfh
        imgui.Dummy(_vx_dummy)
    end
    imgui.End()
    imgui.PopStyleVar(2)
end

-- Preview for the config tab's Test button (works with the option off).
function M.test_vortex_popup()
    vortex_trigger('[TEST] ' .. VX_TEXT)
end

function M.init(host)
    cfg      = host.cfg
    vt       = host.vt
    helpers  = host.helpers
    settings = host.settings
    -- Self-provision + normalize persisted payout rows on the live cfg.
    ensure_payout()
end

------------------------------------------------------------
-- LIMBUS AREAS  (config sub-tab "Areas", static reference)
-- Every Limbus area, the chip(s) needed to enter and the chip it
-- rewards; hover an area name for its Al'Taieu entrance and key item.
-- Static data: nothing saved, no packets, no chat.
-- Source: horizonffxi.wiki/Category:Limbus entry table (Oct 2026).
------------------------------------------------------------

-- All constants for this section in one table (one upvalue, never mutated).
local LA = {
    head = { 0.80, 0.72, 1.00, 1.0 },
    name = { 0.92, 0.92, 0.95, 1.0 },
    dim  = { 0.55, 0.55, 0.62, 1.0 },
    boss = { 1.00, 0.80, 0.40, 1.0 },
    chip = {
        ['Magenta Chip']  = { 0.95, 0.45, 0.85, 1.0 },
        ['Charcoal Chip'] = { 0.62, 0.62, 0.66, 1.0 },
        ['Smoky Chip']    = { 0.78, 0.74, 0.68, 1.0 },
        ['Smalt Chip']    = { 0.45, 0.60, 1.00, 1.0 },
        ['Emerald Chip']  = { 0.35, 0.90, 0.55, 1.0 },
        ['Ivory Chip']    = { 1.00, 0.97, 0.85, 1.0 },
        ['Scarlet Chip']  = { 1.00, 0.40, 0.35, 1.0 },
        ['Orchid Chip']   = { 0.85, 0.55, 0.95, 1.0 },
        ['Cerulean Chip'] = { 0.40, 0.80, 1.00, 1.0 },
        ['Silver Chip']   = { 0.85, 0.88, 0.95, 1.0 },
        ['Metal Chip']    = { 0.70, 0.75, 0.80, 1.0 },
    },
    -- Boss rows (Central Apollyon, Central 4th Floor): row tint, and the
    -- multi-chip cell drawn with no gap between lines.
    boss_bg = { 0.32, 0.24, 0.10, 0.45 },   -- muted amber, matches boss text
    tight   = { 8, 0 },                      -- ItemSpacing inside chip lists
    boss_u32 = nil,                          -- boss_bg as U32, set on first draw
    sea_gap  = 1.5,                          -- seconds between /sea clicks
    check    = { 0.35, 0.90, 0.40, 1.0 },    -- on-hand chip checkmark (green)
    check_u32 = nil,                         -- check as U32, set on first draw
    ck1 = { 0, 0 }, ck2 = { 0, 0 }, ck3 = { 0, 0 },  -- checkmark points (reused)
    ck_size = { 0, 0 },                      -- Dummy that reserves the mark's space
    sea_next = 0,
    flags   = nil,  -- table flags, resolved on first draw (guarded constants)
    stretch = nil,
}

-- Teleport (crag) that reaches each Limbus entrance in Al'Taieu.
local TELE_DEM   = 'Dem'
local TELE_MEA   = 'Mea'
local TELE_BOTH  = 'Dem / Mea'
local TELE_HOLLA = 'Holla'
local NONE          = {}
local METAL_NOTE    = 'Metal Chip: 75 Ancient Beastcoins from Sagheera (Port Jeuno)'

local LIMBUS_AREAS = {
    {
        id = '##limbus_areas_apollyon', panel = 'limbus_areas_apollyon', title = 'Apollyon',
        sea = '/sea "Apollyon"',
        areas = {
            { name = 'NW Apollyon', need = NONE, reward = { 'Magenta Chip' },
              card = 'Red Card', tele = TELE_DEM },
            { name = 'SW Apollyon', need = NONE, reward = { 'Charcoal Chip' },
              card = 'Red Card', tele = TELE_DEM },
            { name = 'NE Apollyon', need = NONE, reward = { 'Smoky Chip' },
              card = 'Black Card', tele = TELE_MEA },
            { name = 'SE Apollyon', need = NONE, reward = { 'Smalt Chip' },
              card = 'Black Card', tele = TELE_MEA },
            { name = 'CS Apollyon', need = { 'Metal Chip' }, reward = NONE,
              card = 'Red Card or Black Card', tele = TELE_BOTH, note = METAL_NOTE },
            { name = 'Central Apollyon', boss = 'Proto-Omega',
              need = { 'Magenta Chip', 'Charcoal Chip', 'Smoky Chip', 'Smalt Chip' },
              reward = NONE, card = 'Red Card or Black Card', tele = TELE_BOTH },
        },
    },
    {
        id = '##limbus_areas_temenos', panel = 'limbus_areas_temenos', title = 'Temenos',
        sea = '/sea "Temenos"',
        areas = {
            { name = 'Western Tower', need = NONE, reward = { 'Emerald Chip' },
              card = 'White Card', tele = TELE_HOLLA },
            { name = 'Northern Tower', need = NONE, reward = { 'Ivory Chip' },
              card = 'White Card', tele = TELE_HOLLA },
            { name = 'Eastern Tower', need = NONE, reward = { 'Scarlet Chip' },
              card = 'White Card', tele = TELE_HOLLA },
            { name = 'Central 1st Floor', need = { 'Emerald Chip' }, reward = { 'Orchid Chip' },
              card = 'White Card', tele = TELE_HOLLA },
            { name = 'Central 2nd Floor', need = { 'Scarlet Chip' }, reward = { 'Cerulean Chip' },
              card = 'White Card', tele = TELE_HOLLA },
            { name = 'Central 3rd Floor', need = { 'Ivory Chip' }, reward = { 'Silver Chip' },
              card = 'White Card', tele = TELE_HOLLA },
            { name = 'Central Basement 1', need = { 'Metal Chip' }, reward = NONE,
              card = 'White Card', tele = TELE_HOLLA, note = METAL_NOTE },
            { name = 'Central 4th Floor', boss = 'Proto-Ultima',
              need = { 'Orchid Chip', 'Cerulean Chip', 'Silver Chip' },
              reward = NONE, card = 'White Card', tele = TELE_HOLLA },
        },
    },
}

-- Chip colors and tooltips built once at load (no per-frame strings).
-- No '%' anywhere (§9).
local function area_chip_colors(list)
    local cols = {}
    for i = 1, #list do cols[i] = LA.chip[list[i]] or LA.name end
    return cols
end

for g = 1, #LIMBUS_AREAS do
    local grp = LIMBUS_AREAS[g]
    for i = 1, #grp.areas do
        local a = grp.areas[i]
        a.need_c   = area_chip_colors(a.need)
        a.reward_c = area_chip_colors(a.reward)
        local t = 'Key items: ' .. a.card .. ' + Cosmo-Cleanse'
        if a.note then t = t .. '\n' .. a.note end
        a.tip = t .. '\nClick to search ' .. grp.title .. ' (who is in the zone).'
        a.sel_id = a.name .. '##limbus_area_' .. g .. '_' .. i
    end
end

-- Small green checkmark after the last item, drawn with lines (the game
-- font has no check glyph), with a Dummy reserving its space.
local function area_draw_check()
    imgui.SameLine(0, 5)
    local x, y = imgui.GetCursorScreenPos()
    local h = imgui.GetTextLineHeight()
    if LA.check_u32 == nil then
        local ok, u = pcall(imgui.GetColorU32, LA.check)
        LA.check_u32 = ok and u or false
    end
    if LA.check_u32 then
        local dl = imgui.GetWindowDrawList()
        local c1, c2, c3 = LA.ck1, LA.ck2, LA.ck3
        c1[1], c1[2] = x + h * 0.10, y + h * 0.55
        c2[1], c2[2] = x + h * 0.38, y + h * 0.82
        c3[1], c3[2] = x + h * 0.90, y + h * 0.22
        dl:AddLine(c1, c2, LA.check_u32, 2.0)
        dl:AddLine(c2, c3, LA.check_u32, 2.0)
    end
    LA.ck_size[1], LA.ck_size[2] = h, h
    imgui.Dummy(LA.ck_size)
end

-- One cell: each chip on its own line in its color (no gap between lines
-- when there are several), or a dim "None". `have` (optional) is a set of
-- chip names to mark with a green checkmark.
local function area_chip_cell(names, cols, have)
    local n = #names
    if n == 0 then
        imgui.TextColored(LA.dim, 'None')
        return
    end
    if n > 1 then imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing, LA.tight) end
    for i = 1, n do
        imgui.TextColored(cols[i], names[i])
        if have and have[names[i]] then area_draw_check() end
    end
    if n > 1 then imgui.PopStyleVar(1) end
end

-- ---- Inventory card: which chips this character has, and where --------
-- Read from the client's item memory (every container is loaded at login,
-- so storage shows anywhere) at most every LINV.every seconds while the
-- Areas tab is drawn. The result is cached per character in
-- cfg.limbus_chip_cache (self-provisioned, like limbus_payout) and saved
-- only when it changes, so the card still shows the last known chips
-- while the item data isn't readable (zoning, not logged in).
local LINV = {
    every = 2.0,        -- seconds between memory scans
    next_at = 0,        -- os.clock() of the next scan
    names = {},         -- item id -> name (resolved once per id)
    rank  = {},         -- chip name -> sort position
    onhand = {},        -- chip name -> true when in Inventory or Mog Satchel
    onhand_where = { ['Inventory'] = true, ['Mog Satchel'] = true },
    containers = {      -- id, name (3 = Temporary, skipped)
        { 0, 'Inventory' }, { 1, 'Mog Safe' }, { 2, 'Storage' }, { 4, 'Mog Locker' },
        { 5, 'Mog Satchel' }, { 6, 'Mog Sack' }, { 7, 'Mog Case' }, { 8, 'Mog Wardrobe' },
        { 9, 'Mog Safe 2' }, { 10, 'Mog Wardrobe 2' }, { 11, 'Mog Wardrobe 3' },
        { 12, 'Mog Wardrobe 4' }, { 13, 'Mog Wardrobe 5' }, { 14, 'Mog Wardrobe 6' },
        { 15, 'Mog Wardrobe 7' }, { 16, 'Mog Wardrobe 8' },
    },
}
do
    local order = { 'Magenta Chip', 'Charcoal Chip', 'Smoky Chip', 'Smalt Chip',
        'Emerald Chip', 'Ivory Chip', 'Scarlet Chip', 'Orchid Chip',
        'Cerulean Chip', 'Silver Chip', 'Metal Chip' }
    for i = 1, #order do LINV.rank[order[i]] = i end
end

local function linv_item_name(id)
    local n = LINV.names[id]
    if n == nil then
        n = false
        local ok, it = pcall(function() return AshitaCore:GetResourceManager():GetItemById(id) end)
        if ok and it and it.Name then n = it.Name[1] or false end
        LINV.names[id] = n
    end
    return n
end

-- One pass over every container. Returns the sorted rows, or nil when the
-- item data can't be read right now (keep the cache).
local function linv_scan()
    local ok, inv = pcall(function() return AshitaCore:GetMemoryManager():GetInventory() end)
    if not ok or not inv then return nil end
    local okm, max0 = pcall(inv.GetContainerCountMax, inv, 0)
    if not okm or not max0 or max0 <= 0 then return nil end

    local counts = {}   -- key "rank|slot" -> row
    local rows = {}
    local cons = LINV.containers
    for ci = 1, #cons do
        local cid = cons[ci][1]
        local okc, max = pcall(inv.GetContainerCountMax, inv, cid)
        if okc and max and max > 0 then
            for idx = 0, max do
                local oki, item = pcall(inv.GetContainerItem, inv, cid, idx)
                local id = oki and item and item.Id or 0
                if id > 0 and id ~= 0xFFFF then
                    local name = linv_item_name(id)
                    if name and LINV.rank[name] then
                        local key = name .. '|' .. ci
                        local row = counts[key]
                        if not row then
                            row = { name = name, where = cons[ci][2], slot = ci, count = 0 }
                            counts[key] = row
                            rows[#rows + 1] = row
                        end
                        row.count = row.count + (item.Count or 1)
                    end
                end
            end
        end
    end
    table.sort(rows, function(a, b)
        local ra, rb = LINV.rank[a.name], LINV.rank[b.name]
        if ra ~= rb then return ra < rb end
        return a.slot < b.slot
    end)
    return rows
end

-- Rows to draw: rescans when due, updates the cache on change.
local function linv_rows()
    if not cfg then return nil end
    local now = os.clock()
    if now >= LINV.next_at and not (vt and vt.zoning) then
        LINV.next_at = now + LINV.every
        local rows = linv_scan()
        if rows then
            local parts = {}
            for i = 1, #rows do
                local r = rows[i]
                parts[i] = r.name .. '|' .. r.where .. '|' .. r.count
            end
            local sig = table.concat(parts, ';')
            local cache = cfg.limbus_chip_cache
            if type(cache) ~= 'table' or cache.sig ~= sig then
                local saved = {}
                for i = 1, #rows do
                    local r = rows[i]
                    saved[i] = { name = r.name, where = r.where, count = r.count }
                end
                cfg.limbus_chip_cache = { sig = sig, rows = saved }
                LINV.view = nil
                save_soon()
            end
        end
    end
    -- Display rows (colors + count text) built once per cache change.
    local cache = cfg.limbus_chip_cache
    if type(cache) ~= 'table' or type(cache.rows) ~= 'table' then return nil end
    if LINV.view == nil or LINV.view_src ~= cache then
        local view, onhand = {}, {}
        for i = 1, #cache.rows do
            local r = cache.rows[i]
            if type(r) == 'table' and type(r.name) == 'string' then
                view[#view + 1] = { name = r.name, where = tostring(r.where or '?'),
                    count = tostring(r.count or 0), col = LA.chip[r.name] or LA.name }
                if LINV.onhand_where[r.where] then onhand[r.name] = true end
            end
        end
        LINV.view, LINV.view_src, LINV.onhand = view, cache, onhand
    end
    return LINV.view
end

local function linv_draw(ui, pw)
    if ui then
        ui.section_begin('limbus_areas_inv', 'Inventory', pw or ui.panel_width())
    else
        imgui.TextColored(LA.head, 'Inventory')
    end

    local view = linv_rows()
    if view == nil then
        imgui.TextColored(LA.dim, 'Chips not read yet.')
    elseif #view == 0 then
        imgui.TextColored(LA.dim, 'No chips found.')
    else
        local blk = true
        if ui then blk = ui.block_begin('##limbus_areas_inv_blk') end
        if blk and imgui.BeginTable('##limbus_areas_inv', 3, LA.flags) then
            imgui.TableSetupColumn('Chip', LA.stretch, 1.5)
            imgui.TableSetupColumn('Location', LA.stretch, 1.2)
            imgui.TableSetupColumn('Count', LA.stretch, 1.0)
            imgui.TableHeadersRow()
            for i = 1, #view do
                local r = view[i]
                imgui.TableNextRow()
                imgui.TableNextColumn()
                imgui.TextColored(r.col, r.name)
                imgui.TableNextColumn()
                imgui.TextColored(LA.name, r.where)
                imgui.TableNextColumn()
                imgui.TextColored(LA.name, r.count)
            end
            imgui.EndTable()
        end
        if ui and blk then ui.block_end() end
    end

    if ui then ui.section_end() end
end

-- Area name click: the game's /sea for the whole zone (Apollyon or
-- Temenos; the sub-areas are all inside one zone). Same sequence as
-- DynaSea: close any game menu first, then search. Clicks closer than
-- LA.sea_gap seconds are ignored.
local function area_search(cmd)
    local now = os.clock()
    if now < (LA.sea_next or 0) then return end
    LA.sea_next = now + LA.sea_gap
    pcall(function()
        AshitaCore:GetChatManager():ExecuteScriptString(
            '/sendkey esc down;/sendkey esc up;/releasekeys;/wait 0.2;' .. cmd, '', true)
    end)
end

-- Drawn inside the config tab (Codex.lua, '##limbus_cfg_tabs' > Areas),
-- one UI-kit panel (card) per group with the table inside. pw = panel
-- width from the host's pane_begin. Falls back to plain headings if the
-- kit is missing.
function M.render_areas(pw)
    local ui = helpers and helpers.ui
    if LA.flags == nil then
        LA.flags = bit.bor(
            ImGuiTableFlags_RowBg or 0,
            ImGuiTableFlags_BordersInnerH or 0,
            ImGuiTableFlags_BordersOuter or 0,
            ImGuiTableFlags_SizingStretchProp or 0)
        LA.stretch = ImGuiTableColumnFlags_WidthStretch or 0
        local ok, u = pcall(imgui.GetColorU32, LA.boss_bg)
        LA.boss_u32 = ok and u or false
    end

    -- Refresh the chip scan first so the Chip required checkmarks (chips in
    -- Inventory or Mog Satchel only) are current; the Inventory card below
    -- reuses it (scans are throttled by LINV.every).
    linv_rows()
    local have = LINV.onhand

    for g = 1, #LIMBUS_AREAS do
        local grp = LIMBUS_AREAS[g]
        local blk = true
        if ui then
            ui.section_begin(grp.panel, grp.title, pw or ui.panel_width())
            blk = ui.block_begin(grp.id .. '_blk')
        else
            imgui.TextColored(LA.head, grp.title)
        end

        if blk and imgui.BeginTable(grp.id, 4, LA.flags) then
            imgui.TableSetupColumn('Area', LA.stretch, 1.5)
            imgui.TableSetupColumn('Teleport', LA.stretch, 0.8)
            imgui.TableSetupColumn('Chip Required', LA.stretch, 1.2)
            imgui.TableSetupColumn('Chip Reward', LA.stretch, 1.0)
            imgui.TableHeadersRow()

            local list = grp.areas
            for i = 1, #list do
                local a = list[i]
                imgui.TableNextRow()
                if a.boss and LA.boss_u32 then
                    pcall(imgui.TableSetBgColor, ImGuiTableBgTarget_RowBg1 or 2, LA.boss_u32)
                end

                imgui.TableNextColumn()
                imgui.PushStyleColor(ImGuiCol_Text, a.boss and LA.boss or LA.name)
                local clicked = imgui.Selectable(a.sel_id, false)
                imgui.PopStyleColor(1)
                if imgui.IsItemHovered() then imgui.SetTooltip(a.tip) end
                if clicked then area_search(grp.sea) end
                if a.boss then imgui.TextColored(LA.boss, a.boss) end

                imgui.TableNextColumn()
                imgui.TextColored(LA.name, a.tele)

                imgui.TableNextColumn()
                area_chip_cell(a.need, a.need_c, have)

                imgui.TableNextColumn()
                area_chip_cell(a.reward, a.reward_c)
            end
            imgui.EndTable()
        end

        if ui then
            if blk then ui.block_end() end
            ui.section_end()
        else
            imgui.Dummy(_K[11])
        end
    end

    linv_draw(ui, pw)
end

return M
