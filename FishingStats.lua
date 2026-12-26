--[[
* FishingStats - fishing session statistics for the Fishing module: casts,
* bites, catches, losses by cause, bait used, skill gained, gil, and how the
* zone you are fishing compares with the others you have fished.
*
* Loaded and driven by Fishing.lua (S.on_* calls); uses cfg.fish_st_*,
* cfg.fish_prices and cfg.fish_zones. The idea and the counting rules (idle
* cap, minimum samples, stay / move limits) come from the floos addon by
* Olennahxi (GPL-3.0); the code is written for Codex.
*
* One cast is one "attempt" (att). Packets and chat only add facts to it;
* settle() then decides the outcome once, so a catch packet and its chat line
* are never counted twice:
*   cast  = 0x0110 mode 2 out      bite = 0x115 in
*   end   = 0x0110 mode 3 / 4 out  catch = your own 0x027 in (id, count)
*   chat  = loss cause, monster, gil, full inventory (wins over the packets)
*
* Nothing here writes a file: zone totals go to cfg and are saved through
* helpers.request_save() once per attempt.
--]]

local imgui = require 'imgui'

local S = {}

------------------------------------------------------------
-- RULES
------------------------------------------------------------
local IDLE_CAP      = 60      -- s: longest gap between two actions that counts as fishing
local RATE_MIN      = 120     -- s: no hourly rates before this much fishing
local RECENT_SECS   = 600     -- s: window of the "last 10 min" rate
local VERDICT_SECS  = 240     -- sample needed here before the zone is judged
local VERDICT_CASTS = 15
local BENCH_SECS    = 600     -- sample another zone needs to be compared against
local BENCH_CASTS   = 40
local STAY_AT       = 1.05    -- x the best other zone
local MOVE_AT       = 0.85
local AWAIT_SECS    = 6.0     -- after the fight: how long the result may take to arrive
local LOSS_SECS     = 2.0     -- same, when the packet already says it was not a catch
local SETTLE_SECS   = 0.7     -- after the first evidence: time for a correcting line
local MAX_LIST      = 30

-- Rows of the Fishing window's Session tab, in order. key = cfg key (on by default unless
-- off), label = settings row.
local ROWS = {
    { key = 'fish_st_time',     label = 'Session Time',  help = 'Time spent fishing this session. A break counts for 60 seconds at most, so the hourly numbers are not dragged down while you do something else.' },
    { key = 'fish_st_casts',    label = 'Casts',         help = 'Casts this session.' },
    { key = 'fish_st_bites',    label = 'Bites',         help = 'How many casts hooked something.' },
    { key = 'fish_st_caught',   label = 'Caught',        help = 'Catches landed, as a share of the hooks you did not let go, and catches per hour.' },
    { key = 'fish_st_lost',     label = 'Lost',          help = 'Hooks that got away, with the cause. Hidden until something gets away.' },
    { key = 'fish_st_letgo',    label = 'Let Go',        help = 'Hooks you released or gave up on. These do not count as losses. Hidden until you let one go.' },
    { key = 'fish_st_bait',     label = 'Bait Used',     help = 'Bait taken from the equipped stack, and its cost per hour once it has a price. A lure only counts when you lose it.' },
    { key = 'fish_st_skill',    label = 'Skill Gained',  help = 'Skill gained this session, and per hour. Hidden until you gain some.' },
    { key = 'fish_st_gil',      label = 'Net Gil',       help = 'Worth of the catch at your prices, plus fished-up gil, minus bait. Set prices in the Prices tab.' },
    { key = 'fish_st_rate',     label = 'Gil Per Hour',  help = 'Net gil per hour. After 10 minutes the rate of the last 10 minutes is shown too.' },
    { key = 'fish_st_lifetime', label = 'Lifetime Gil',  help = 'Net gil over every zone on record, at your current prices.', off = true },
    { key = 'fish_st_zone',     label = 'Zone Verdict',  help = 'Whether this zone does better (Stay) or worse (Move) than the best other zone on record. It needs 4 minutes and 15 casts here, and 10 minutes and 40 casts in another zone.' },
}

local METRICS = {
    { id = 'gil',    label = 'Gil per hour' },
    { id = 'caught', label = 'Catches per hour' },
    { id = 'skill',  label = 'Skill per hour' },
}

-- Merged into Codex's default_config.
S.defaults = { fish_stats_on = true, fish_st_list_n = 10, fish_st_metric = 'gil' }
for _, r in ipairs(ROWS) do S.defaults[r.key] = not r.off end

------------------------------------------------------------
-- STATE
------------------------------------------------------------
local cfg, vt, helpers = nil, nil, nil
local item_name, fish_db = nil, nil     -- given by Fishing.lua

local function new_tally()
    return { secs = 0, casts = 0, bites = 0, caught = 0, letgo = 0,
             lost = 0, lost_skill = 0, lost_line = 0, lost_rod = 0, lost_full = 0,
             gil = 0, skill = 0, catch = {}, bait = {} }
end

local sess       = new_tally()
local visit      = new_tally()   -- since you started fishing in this zone
local visit_zone = nil
local events     = {}            -- { t = session seconds, key/n or gil or bait } for the recent rate
local att        = nil           -- the open cast
local last_at    = nil           -- os.clock() of the last fishing action
local owner      = nil           -- character the session belongs to
local bait_id, bait_n, bait_at = nil, nil, 0
local dirty      = true

function S.reset_session()
    sess, visit, visit_zone = new_tally(), new_tally(), nil
    events, att, last_at = {}, nil, nil
    bait_id, bait_n = nil, nil
    dirty = true
end

local function party() return AshitaCore:GetMemoryManager():GetParty() end
local function raw_zone() return party():GetMemberZone(0) end
local function raw_owner() return party():GetMemberServerId(0) end
local function raw_name() return tostring(party():GetMemberName(0) or ''):gsub('%z', ''):lower() end

local function current_zone()
    local ok, z = pcall(raw_zone)
    return ok and z or 0
end

local function my_name()
    local ok, n = pcall(raw_name)
    return ok and n or ''
end

local _zone_names = {}
local function raw_zone_name(id) return AshitaCore:GetResourceManager():GetString('zones.names', id) end
local function zone_name(id)
    local n = _zone_names[id]
    if not n then
        local ok, s = pcall(raw_zone_name, id)
        n = (ok and type(s) == 'string' and s:gsub('%z', '')) or ''
        if n == '' then return 'Zone ' .. tostring(id) end
        _zone_names[id] = n
    end
    return n
end

-- Saved totals of a zone. Looked up every time: cfg is replaced on zoning.
local function zone_rec(id, make)
    if not id or id == 0 or type(cfg.fish_zones) ~= 'table' then return nil end
    local key = 'z' .. id
    local r = cfg.fish_zones[key]
    if not r and make then
        r = new_tally()
        r.zone = id
        cfg.fish_zones[key] = r
    end
    return r
end

local function bump(t, field, n) if t then t[field] = (t[field] or 0) + n end end
local function add(field, n)
    bump(sess, field, n); bump(visit, field, n); bump(zone_rec(visit_zone, true), field, n)
    dirty = true
end
local function bump_item(t, map, key, n)
    if not t then return end
    if type(t[map]) ~= 'table' then t[map] = {} end
    t[map][key] = (t[map][key] or 0) + n
end
local function add_item(map, key, n)
    bump_item(sess, map, key, n); bump_item(visit, map, key, n)
    bump_item(zone_rec(visit_zone, true), map, key, n)
    events[#events + 1] = { t = sess.secs, map = map, key = key, n = n }
    dirty = true
end

------------------------------------------------------------
-- MONEY AND RATES
------------------------------------------------------------
-- Item keys: 'i<id>' for anything with an item id, 'm' a monster, 'box' a
-- large box, 'n<name>' a catch only known from its chat line.
local _key_names = { m = 'Monster', box = 'Large Box' }
local function key_name(key)
    local n = _key_names[key]
    if not n then
        local id = tonumber(key:match('^i(%d+)$'))
        n = id and item_name(id) or nil
        if id and not n then return 'Item ' .. id end      -- not cached: may load later
        n = n or key:sub(2):gsub('^%l', string.upper)
        _key_names[key] = n
    end
    return n
end
local function priceable(key) return key ~= 'm' and key ~= 'box' end

local function price(key)
    local p = cfg.fish_prices
    return type(p) == 'table' and tonumber(p[key]) or 0
end

local function map_worth(map)
    local w = 0
    if type(map) == 'table' then
        for k, n in pairs(map) do w = w + price(k) * n end
    end
    return w
end
local function net_gil(t) return map_worth(t.catch) + (t.gil or 0) - map_worth(t.bait) end

local function tail_secs()
    if not last_at then return 0 end
    return math.max(0, math.min(os.clock() - last_at, IDLE_CAP))
end
local function live_secs(t) return (t.secs or 0) + tail_secs() end

local function per_hour(v, secs) return secs > 0 and v / secs * 3600 or 0 end

local function metric_rate(t, secs)
    local m = cfg.fish_st_metric
    if m == 'caught' then return per_hour(t.caught or 0, secs) end
    if m == 'skill'  then return per_hour(t.skill or 0, secs) end
    return per_hour(net_gil(t), secs)
end

local function recent_gil(active)
    local from = active - RECENT_SECS
    while events[1] and events[1].t < from do table.remove(events, 1) end
    local v = 0
    for i = 1, #events do
        local e = events[i]
        if e.gil then v = v + e.gil
        elseif e.map == 'bait' then v = v - price(e.key) * e.n
        else v = v + price(e.key) * e.n end
    end
    return per_hour(v, math.min(active, RECENT_SECS))
end

local function best_other_zone()
    local best, best_rate = nil, 0
    for _, r in pairs(cfg.fish_zones) do
        if type(r) == 'table' and r.zone ~= visit_zone
           and (r.secs or 0) >= BENCH_SECS and (r.casts or 0) >= BENCH_CASTS then
            local rate = metric_rate(r, r.secs)
            if rate > best_rate then best, best_rate = r, rate end
        end
    end
    return best, best_rate
end

------------------------------------------------------------
-- TEXT
------------------------------------------------------------
local function commas(n)
    local neg = n < 0
    local s = string.format('%.0f', math.abs(n))
    local out = s:reverse():gsub('(%d%d%d)', '%1,'):reverse():gsub('^,', '')
    return (neg and s ~= '0') and ('-' .. out) or out
end
local function duration(sec)
    sec = math.floor(sec)
    local h, m = math.floor(sec / 3600), math.floor(sec % 3600 / 60)
    if h > 0 then return string.format('%dh %02dm', h, m) end
    return string.format('%dm %02ds', m, sec % 60)
end
local function pct(a, b) return b > 0 and string.format('%.0f%%', a / b * 100) or '-' end
local function metric_text(v)
    if cfg.fish_st_metric == 'caught' then return string.format('%.0f/hr', v) end
    if cfg.fish_st_metric == 'skill'  then return string.format('%.2f/hr', v) end
    return commas(v) .. 'g/hr'
end

local GOOD, OKAY, BAD = { 0.45, 0.95, 0.45 }, { 1.00, 0.80, 0.25 }, { 1.00, 0.45, 0.40 }
local PLAIN, DIM      = { 1.00, 1.00, 1.00 }, { 0.62, 0.65, 0.75 }

local function has_prices()
    if type(cfg.fish_prices) ~= 'table' then return false end
    for _, v in pairs(cfg.fish_prices) do if (tonumber(v) or 0) > 0 then return true end end
    return false
end

-- Verdict text and color for the zone being fished.
local function verdict()
    if not visit_zone then return '-', DIM end
    local secs = live_secs(visit)
    if secs < VERDICT_SECS then return 'Sampling (' .. duration(VERDICT_SECS - secs) .. ')', DIM end
    if visit.casts < VERDICT_CASTS then
        return string.format('Sampling (%d casts)', VERDICT_CASTS - visit.casts), DIM
    end
    if (cfg.fish_st_metric or 'gil') == 'gil' and not has_prices() then return 'Set prices first', DIM end
    local best, rate = best_other_zone()
    if not best then return 'No other zone yet', DIM end
    local here = metric_rate(visit, secs)
    local vs = ' (' .. zone_name(best.zone) .. ' ' .. metric_text(rate) .. ')'
    if here >= rate * STAY_AT then return 'Stay' .. vs, GOOD end
    if here <= rate * MOVE_AT then return 'Move' .. vs, BAD end
    return 'Even' .. vs, OKAY
end

------------------------------------------------------------
-- COUNTING
------------------------------------------------------------
-- A fishing action: advance the clock (breaks capped) and follow the zone.
local function touch()
    local ok, id = pcall(raw_owner)
    if ok and id and id ~= 0 then
        if owner and owner ~= id then S.reset_session() end
        owner = id
    end
    local now = os.clock()
    if last_at then add('secs', math.max(0, math.min(now - last_at, IDLE_CAP))) end
    last_at = now
    local z = current_zone()
    if z ~= 0 and z ~= visit_zone then visit, visit_zone = new_tally(), z end
end

local LOSS_FIELD = { skill = 'lost_skill', line = 'lost_line', rod = 'lost_rod', full = 'lost_full' }
local PACKET_WHY = { lowskill = 'skill', linebreak = 'line', giveup = 'letgo', released = 'letgo' }

-- Decide the open cast's outcome and count it.
local function settle()
    local a = att
    att = nil
    if not a or not a.hooked then return end
    local why = a.chat
    if why == 'monster' or why == 'box' then
        add('caught', 1); add_item('catch', why == 'box' and 'box' or 'm', 1)
    elseif why == 'letgo' then
        add('letgo', 1)
    elseif why == 'lost' or LOSS_FIELD[why] then
        add('lost', 1)
        if LOSS_FIELD[why] then add(LOSS_FIELD[why], 1) end
    elseif a.gil then
        add('caught', 1); add('gil', a.gil)
        events[#events + 1] = { t = sess.secs, gil = a.gil }
    elseif a.id == 1 then
        add('caught', 1)                        -- the gil message; its amount never came
    elseif a.id then
        add('caught', 1); add_item('catch', 'i' .. a.id, a.count)
    elseif a.name then
        add('caught', 1); add_item('catch', a.name, a.count)
    else
        -- No catch and no line: trust the packet. A hook with no end at all
        -- counts as let go.
        local p = PACKET_WHY[a.result]
        if p == 'letgo' or a.result == nil then add('letgo', 1)
        else
            add('lost', 1)
            if p then add(LOSS_FIELD[p], 1) end
        end
    end
    helpers.request_save()
end

local function raw_ammo()
    local inv = AshitaCore:GetMemoryManager():GetInventory()
    local eq  = inv:GetEquippedItem(3)
    if not eq or not eq.Index or eq.Index == 0 then return nil, 0 end
    local it = inv:GetContainerItem(math.floor(eq.Index / 0x100) % 0x100, eq.Index % 0x100)
    if not it or not it.Id or it.Id == 0 or it.Id == 65535 then return nil, 0 end
    return it.Id, it.Count or 1
end

-- Bait used = the equipped stack going down by one while you fish. An empty
-- slot only counts when the last piece vanished right after an action.
local function poll_bait()
    bait_at = os.clock()
    if vt.zoning then bait_id = nil; return end
    local ok, id, n = pcall(raw_ammo)
    if not ok then return end
    if bait_id then
        local used = (id == bait_id and bait_n - n == 1)
            or (not id and bait_n == 1 and last_at and bait_at - last_at <= 10)
        if used then add_item('bait', 'i' .. bait_id, 1) end
    end
    bait_id, bait_n = id, n
end

function S.on_cast()
    if not cfg then return end
    settle()
    touch()
    add('casts', 1)
    att = { hooked = false }
    poll_bait()
end

function S.on_hook()
    if not cfg then return end
    if att == nil or att.hooked then S.on_cast() end     -- the cast itself was missed
    att.hooked = true
    touch()
    add('bites', 1)
end

-- result: outcome_from_stamina() names, or 'released'.
function S.on_end(result)
    if not cfg or not att or not att.hooked or att.end_at then return end
    touch()
    att.end_at = os.clock()
    att.result = result
end

-- Your own catch packet.
function S.on_catch(id, count)
    local a = att
    if not a or not a.end_at or a.id or os.clock() - a.end_at > AWAIT_SECS then return end
    if not id or id <= 0 then return end
    a.id, a.count, a.ev_at = id, math.max(1, count or 1), os.clock()
end

function S.on_skill(inc)
    if cfg and inc and inc > 0 and last_at and os.clock() - last_at <= IDLE_CAP then
        add('skill', inc)
        helpers.request_save()
    end
end

-- Key of a fish named in chat ("a black sole", "3 yellow globes").
local _by_name = nil
local function key_from_chat(what)
    if not _by_name then
        _by_name = {}
        for id, f in pairs(fish_db()) do
            if f.name then _by_name[f.name:lower()] = 'i' .. id end
        end
    end
    return _by_name[what] or _by_name[what:gsub('s$', '')] or ('n' .. what)
end

-- msg is the cleaned, lowercased chat line.
function S.on_chat(msg)
    local a = att
    if not a or not a.hooked then return end
    local why = nil
    if     msg:find('your rod breaks', 1, true)          then why = 'rod'
    elseif msg:find('your line breaks', 1, true)         then why = 'line'
    elseif msg:find('due to your lack of skill', 1, true) then why = 'skill'
    elseif msg:find('you lost your catch', 1, true)      then why = 'lost'
    elseif msg:find('you give up', 1, true)
        or msg:find("you didn't catch anything", 1, true) then why = 'letgo'
    elseif a.end_at then
        local me = my_name()
        local at = me ~= '' and msg:find(me .. ' ', 1, true) or nil
        if not at or (at > 1 and msg:sub(at - 1, at - 1):find('%a')) then return end
        local rest = msg:sub(at + #me + 1)
        if rest:find('^caught a monster!') then why = 'monster'
        elseif rest:find('^fishes up a large box') then why = 'box'
        elseif rest:find('^caught ') then
            if rest:find('cannot carry any more', 1, true) then why = 'full'
            elseif not a.id then
                local n, what = rest:match('^caught (%d+) ([^!%.,]+)')
                if not n then n, what = 1, rest:match('^caught an? ([^!%.,]+)') end
                if not what then return end
                a.name, a.count = key_from_chat(what), tonumber(n) or 1
            end
        else
            local g = rest:match('^obtains ([%d,]+) gil')
            if not g then return end
            a.gil = tonumber((g:gsub(',', '')))
        end
    else
        return
    end
    a.chat  = why or a.chat
    a.ev_at = os.clock()
end

-- Every frame, also while the window is hidden.
function S.tick()
    if not cfg or not last_at then return end
    local now = os.clock()
    local a = att
    if a and a.hooked then
        if (a.ev_at and now - a.ev_at >= SETTLE_SECS)
           or (a.end_at and now - a.end_at >= (a.result == 'caught' and AWAIT_SECS or LOSS_SECS)) then
            settle()
        end
    end
    if now - last_at > IDLE_CAP then bait_id = nil
    elseif now - bait_at >= 1.0 then poll_bait() end
end

------------------------------------------------------------
-- WINDOW ROWS  (drawn by Fishing.lua's M.render)
------------------------------------------------------------
-- rows[i] = { label or nil, text, color }; rebuilt once a second or after a
-- change, and the row tables are reused.
local rows, rows_n, rows_at = {}, 0, -10
local function fill(list, i, label, text, col, label_col, zone)
    local r = list[i]
    if not r then r = {}; list[i] = r end
    r.label, r.text, r.col = label, text, col or PLAIN
    r.lcol, r.zone = label_col, zone      -- label color; zone id on a clickable zone row
end
local function put(label, text, col)
    rows_n = rows_n + 1
    fill(rows, rows_n, label, text, col)
end

local function by_worth(a, b)
    if a.worth ~= b.worth then return a.worth > b.worth end
    if a.n ~= b.n then return a.n > b.n end
    return a.name < b.name
end
local function by_name(a, b) return a.name < b.name end

local function item_list(map, cmp)
    local list = {}
    for k, n in pairs(map or {}) do
        list[#list + 1] = { key = k, name = key_name(k), n = n, worth = price(k) * n }
    end
    table.sort(list, cmp)
    return list
end

local function loss_text(t)
    local parts = {}
    if (t.lost_skill or 0) > 0 then parts[#parts + 1] = t.lost_skill .. ' skill' end
    if (t.lost_line or 0)  > 0 then parts[#parts + 1] = t.lost_line  .. ' line' end
    if (t.lost_rod or 0)   > 0 then parts[#parts + 1] = t.lost_rod   .. ' rod' end
    if (t.lost_full or 0)  > 0 then parts[#parts + 1] = t.lost_full  .. ' bag full' end
    if #parts == 0 then return tostring(t.lost) end
    return t.lost .. ' (' .. table.concat(parts, ', ') .. ')'
end

local function bait_count(t)
    local n = 0
    for _, c in pairs(t.bait or {}) do n = n + c end
    return n
end

local function build_rows()
    rows_n = 0
    local t, secs = sess, live_secs(sess)
    local rated = secs >= RATE_MIN
    if cfg.fish_st_time then
        local idle = tail_secs() >= IDLE_CAP
        put('Session:', duration(secs) .. (idle and ' (idle)' or ''), idle and DIM or PLAIN)
    end
    if cfg.fish_st_casts then put('Casts:', tostring(t.casts)) end
    if cfg.fish_st_bites then put('Bites:', t.bites .. ' (' .. pct(t.bites, t.casts) .. ')') end
    if cfg.fish_st_caught then
        local s = t.caught .. ' (' .. pct(t.caught, t.caught + t.lost) .. ')'
        if rated then s = s .. string.format('  %.0f/hr', per_hour(t.caught, secs)) end
        put('Caught:', s, GOOD)
    end
    if cfg.fish_st_lost and t.lost > 0 then put('Lost:', loss_text(t), BAD) end
    if cfg.fish_st_letgo and t.letgo > 0 then put('Let Go:', tostring(t.letgo), DIM) end
    if cfg.fish_st_bait then
        local s, cost = tostring(bait_count(t)), map_worth(t.bait)
        if rated and cost > 0 then s = s .. '  ' .. commas(per_hour(cost, secs)) .. 'g/hr' end
        put('Bait Used:', s)
    end
    if cfg.fish_st_skill and t.skill > 0 then
        local s = string.format('+%.1f', t.skill)
        if rated then s = s .. string.format('  %.2f/hr', per_hour(t.skill, secs)) end
        put('Skill Up:', s)
    end
    if cfg.fish_st_gil then put('Net Gil:', commas(net_gil(t)) .. 'g', OKAY) end
    if cfg.fish_st_rate then
        local s = '-'
        if rated then
            s = commas(per_hour(net_gil(t), secs)) .. 'g'
            local recent = recent_gil(secs)
            if secs > RECENT_SECS then s = s .. '  (10 min: ' .. commas(recent) .. 'g)' end
        end
        put('Gil/Hr:', s, OKAY)
    end
    if cfg.fish_st_lifetime then
        local w = 0
        for _, r in pairs(cfg.fish_zones) do if type(r) == 'table' then w = w + net_gil(r) end end
        put('Lifetime:', commas(w) .. 'g', OKAY)
    end
    if cfg.fish_st_zone then local s, c = verdict(); put('Zone:', s, c) end
end

-- Session tab: rows to draw and how many.
local EMPTY = { { text = 'Cast a line to start.', col = DIM } }
function S.rows()
    if not cfg or sess.casts == 0 then return EMPTY, 1 end
    local now = os.clock()
    if dirty or now - rows_at >= 1.0 then
        dirty, rows_at = false, now
        build_rows()
    end
    return rows, rows_n
end

------------------------------------------------------------
-- SETTINGS TABS  (called by Codex.lua's Fishing tab)
------------------------------------------------------------
local bufs = {}
local function buf(key, v)
    local b = bufs[key]
    if not b then b = {}; bufs[key] = b end
    b[1] = v
    return b
end
for _, r in ipairs(ROWS) do r.id = '##' .. r.key end

local function mark_dirty() dirty = true end

-- One label + checkbox of the grid below; col = its label column.
local function row_check(ui, r, col)
    imgui.TableSetColumnIndex(col)
    imgui.AlignTextToFramePadding()
    ui.text(ui.UI.label, r.label)
    ui.tip(r.help)
    imgui.TableSetColumnIndex(col + 1)
    if ui.check(r.id, buf(r.key, cfg[r.key]), r.key, r.help) then mark_dirty() end
end

-- The Session tab's row checkboxes in two halves: first half of ROWS on the
-- left, the rest on the right, each checkbox close to its label.
local grid_size = { 0, 0 }
local function draw_row_checks(ui, pw)
    local tw = pw - 2 * ui.PAD_X
    local mid, label_w = math.floor(tw * 0.5), 0
    for _, r in ipairs(ROWS) do label_w = math.max(label_w, (imgui.CalcTextSize(r.label))) end
    label_w = label_w + 16
    grid_size[1] = tw
    if not imgui.BeginTable('##fish_rows_checks', 4, ImGuiTableFlags_SizingFixedFit or 0, grid_size) then return end
    local fixed = ImGuiTableColumnFlags_WidthFixed or 0
    imgui.TableSetupColumn('l1', fixed, label_w)
    imgui.TableSetupColumn('c1', fixed, mid - label_w)
    imgui.TableSetupColumn('l2', fixed, label_w)
    imgui.TableSetupColumn('c2', ImGuiTableColumnFlags_WidthStretch or 0)
    local half = math.ceil(#ROWS / 2)
    for i = 1, half do
        imgui.TableNextRow()
        row_check(ui, ROWS[i], 0)
        if ROWS[i + half] then row_check(ui, ROWS[i + half], 2) end
    end
    imgui.EndTable()
end

function S.draw_settings(pw)
    local ui = helpers.ui
    ui.section_begin('fish_stats', 'Session Stats', pw)
    if ui.rows_begin('##fish_rows_stats') then
        ui.row('Session Stats', 'Counts casts, bites, catches, bait and gil while you fish, and shows them in the Session and Catches tabs of the Fishing window. Counting goes on while this is off, and the window goes back to a single page.')
        ui.check('##fish_stats_on', buf('on', cfg.fish_stats_on), 'fish_stats_on')
        ui.row('Compare Zones By', 'What the zone verdict and the Zones tab rank by. Gil needs prices.')
        imgui.SetNextItemWidth(ui.SLIDER_W)
        local cur = METRICS[1]
        for _, m in ipairs(METRICS) do if m.id == cfg.fish_st_metric then cur = m end end
        if imgui.BeginCombo('##fish_st_metric', cur.label) then
            for _, m in ipairs(METRICS) do
                if imgui.Selectable(m.label, m == cur) then
                    cfg.fish_st_metric = m.id
                    mark_dirty()
                    helpers.request_save()
                end
            end
            imgui.EndCombo()
        end
        imgui.EndTable()
    end
    local off = not cfg.fish_stats_on
    if off then imgui.BeginDisabled() end
    draw_row_checks(ui, pw)
    if off then imgui.EndDisabled() end
    if ui.rows_begin('##fish_rows_stats2') then
        if off then imgui.BeginDisabled() end
        ui.row('Catches Per Zone', 'How many different catches the Catches tab lists under each zone, most valuable first. Saved when you let go of the slider.')
        ui.slider('int', '##fish_st_list_n', buf('list_n', tonumber(cfg.fish_st_list_n) or S.defaults.fish_st_list_n), 1, MAX_LIST, '%d', S.defaults.fish_st_list_n, 'fish_st_list_n')
        if off then imgui.EndDisabled() end
        imgui.EndTable()
    end
    ui.section_end()
end

function S.reset_settings(defaults)
    for k in pairs(S.defaults) do cfg[k] = defaults[k] end
    dirty = true
end

-- Lists for the tabs, rebuilt once a second while a tab is open.
local tab_at, tab_kind, tab_data = -10, nil, nil
local function tab_cache(kind, build)
    local now = os.clock()
    if tab_kind ~= kind or now - tab_at >= 1.0 then
        tab_at, tab_kind, tab_data = now, kind, build()
    end
    return tab_data
end

local function build_session()
    local t, secs = sess, live_secs(sess)
    local rated = secs >= RATE_MIN
    local vtext = verdict()
    local d = { list = item_list(t.catch, by_worth), bait = item_list(t.bait, by_worth), stats = {
        { 'Time',        duration(secs) },
        { 'Casts',       tostring(t.casts) },
        { 'Bites',       t.bites .. ' (' .. pct(t.bites, t.casts) .. ')' },
        { 'Caught',      t.caught .. ' (' .. pct(t.caught, t.caught + t.lost) .. ')' .. (rated and string.format(', %.0f per hour', per_hour(t.caught, secs)) or '') },
        { 'Lost',        loss_text(t) },
        { 'Let Go',      tostring(t.letgo) },
        { 'Skill',       string.format('+%.1f', t.skill) .. (rated and string.format(', %.2f per hour', per_hour(t.skill, secs)) or '') },
        { 'Net Gil',     commas(net_gil(t)) .. 'g' .. (rated and (', ' .. commas(per_hour(net_gil(t), secs)) .. 'g per hour') or '') },
        { 'Zone',        vtext },
    } }
    for _, l in ipairs({ d.list, d.bait }) do
        for _, it in ipairs(l) do it.n_text, it.worth_text = tostring(it.n), it.worth > 0 and (commas(it.worth) .. 'g') or '-' end
    end
    return d
end

local function columns(ui, ...)
    for i = 1, select('#', ...) do
        local h = select(i, ...)
        imgui.TableSetupColumn(h, i == 1 and (ImGuiTableColumnFlags_WidthStretch or 0) or (ImGuiTableColumnFlags_WidthFixed or 0))
    end
    imgui.TableNextRow()
    for i = 1, select('#', ...) do
        imgui.TableSetColumnIndex(i - 1)
        ui.text(ui.UI.dim, (select(i, ...)))
    end
end
local function cell(ui, i, text, col)
    imgui.TableSetColumnIndex(i)
    ui.text(col or ui.UI.label, text)
end

local tbl_size = { 0, 0 }
local function begin_table(ui, id, n, pw)
    tbl_size[1] = pw - 2 * ui.PAD_X
    return imgui.BeginTable(id, n, ImGuiTableFlags_SizingFixedFit or 0, tbl_size)
end

function S.draw_session(pw)
    local ui = helpers.ui
    local d = tab_cache('session', build_session)
    ui.section_begin('fish_sess', 'This Session', pw)
    if ui.rows_begin('##fish_sess_rows') then
        for _, r in ipairs(d.stats) do
            ui.row(r[1])
            ui.text(ui.UI.value, r[2])
        end
        ui.row('Start Over', 'Clears this session. Zone records and prices are kept. Also /fsh reset.')
        if ui.button('Reset Session##fish_sess_reset') then S.reset_session(); tab_at = -10 end
        imgui.EndTable()
    end
    ui.section_end()

    ui.section_begin('fish_sess_list', 'Catches and Bait', pw)
    if #d.list == 0 and #d.bait == 0 then
        ui.note('Nothing yet. Cast a line and your catches show up here.')
    elseif begin_table(ui, '##fish_sess_tbl', 3, pw) then
        columns(ui, 'Item', 'Count', 'Worth')
        for _, it in ipairs(d.list) do
            imgui.TableNextRow()
            cell(ui, 0, it.name); cell(ui, 1, it.n_text); cell(ui, 2, it.worth_text)
        end
        for _, it in ipairs(d.bait) do
            imgui.TableNextRow()
            cell(ui, 0, it.name .. ' (bait)', ui.UI.dim); cell(ui, 1, it.n_text, ui.UI.dim)
            cell(ui, 2, it.worth > 0 and ('-' .. it.worth_text) or '-', ui.UI.dim)
        end
        imgui.EndTable()
    end
    ui.section_end()
end

-- Everything ever caught or used as bait, by name.
local function build_prices()
    local catch, bait = {}, {}
    local function take(t)
        for k, n in pairs(t.catch or {}) do if priceable(k) then catch[k] = (catch[k] or 0) + n end end
        for k, n in pairs(t.bait or {}) do bait[k] = (bait[k] or 0) + n end
    end
    for _, r in pairs(cfg.fish_zones) do if type(r) == 'table' then take(r) end end
    local d = { item_list(catch, by_name), item_list(bait, by_name) }
    for _, l in ipairs(d) do
        for _, it in ipairs(l) do it.n_text, it.id = tostring(it.n), '##fish_price_' .. it.key end
    end
    return d
end

local function price_table(ui, id, title, list, empty, pw)
    ui.section_begin(id, title, pw)
    if #list == 0 then
        ui.note(empty)
    elseif begin_table(ui, '##' .. id, 3, pw) then
        columns(ui, 'Item', 'Count', 'Gil Each')
        for _, it in ipairs(list) do
            imgui.TableNextRow()
            imgui.TableSetColumnIndex(0)
            imgui.AlignTextToFramePadding()
            ui.text(ui.UI.label, it.name)
            cell(ui, 1, it.n_text, ui.UI.dim)
            imgui.TableSetColumnIndex(2)
            imgui.SetNextItemWidth(110)
            local b = buf(it.id, price(it.key))
            if imgui.InputInt(it.id, b, 0, 0) then
                local v = math.max(0, math.min(99999999, b[1]))
                cfg.fish_prices[it.key] = v > 0 and v or nil
                mark_dirty()
                helpers.request_save()
            end
        end
        imgui.EndTable()
    end
    ui.section_end()
end

function S.draw_prices(pw)
    local ui = helpers.ui
    local d = tab_cache('prices', build_prices)
    price_table(ui, 'fish_price_catch', 'What You Catch', d[1], 'Fish and items appear here after you catch them once. Set what one sells for; a new price also applies to earlier catches.', pw)
    price_table(ui, 'fish_price_bait', 'Bait', d[2], 'Bait appears here once you have used some. Its cost is taken off your gil.', pw)
end

local function by_rate(a, b)
    if a.solid ~= b.solid then return a.solid end
    if a.rate ~= b.rate then return a.rate > b.rate end
    return a.name < b.name
end
local function build_zones()
    local list, place = {}, current_zone()
    for _, r in pairs(cfg.fish_zones) do
        if type(r) == 'table' and r.zone and (r.casts or 0) > 0 then
            local secs = (r.secs or 0) + (r.zone == visit_zone and tail_secs() or 0)
            local e = { rec = r, zone = r.zone, name = zone_name(r.zone), rate = metric_rate(r, secs), here = r.zone == place,
                        solid = secs >= BENCH_SECS and (r.casts or 0) >= BENCH_CASTS }
            e.time, e.casts, e.caught = duration(secs), tostring(r.casts), tostring(r.caught or 0)
            e.rate_text = secs >= RATE_MIN and metric_text(e.rate) or '-'
            list[#list + 1] = e
        end
    end
    table.sort(list, by_rate)
    return list
end

-- Catches tab of the Fishing window: everything caught, grouped by zone. The
-- zone you are in comes first and is open; the rest are A-Z and folded until
-- clicked. All-time counts from the zone records.
local NO_CATCH = { { text = 'Nothing caught yet.', col = DIM } }
local zone_open = {}          -- zone id -> true / false once clicked
local crows, crows_n, crows_at = {}, 0, -10

local function by_place(a, b)
    if a.here ~= b.here then return a.here end
    return a.name < b.name
end
local function is_open(zone)
    local o = zone_open[zone]
    if o == nil then return zone == current_zone() end
    return o
end

function S.toggle_zone(zone)
    zone_open[zone] = not is_open(zone)
    crows_at = -10
end

function S.catch_rows()
    if not cfg then return NO_CATCH, 1 end
    local now = os.clock()
    if now - crows_at >= 1.0 then      -- not on dirty: only rows() clears that
        crows_at, crows_n = now, 0
        local zones = build_zones()
        table.sort(zones, by_place)
        local max = tonumber(cfg.fish_st_list_n) or S.defaults.fish_st_list_n
        for _, e in ipairs(zones) do
            local list = item_list(e.rec.catch, by_worth)
            if #list > 0 then
                local open = is_open(e.zone)
                crows_n = crows_n + 1
                fill(crows, crows_n, (open and '- ' or '+ ') .. e.name, e.rate_text ~= '-' and e.rate_text or '', DIM,
                    e.here and GOOD or PLAIN, e.zone)
                for i = 1, open and math.min(#list, max) or 0 do
                    local it = list[i]
                    crows_n = crows_n + 1
                    fill(crows, crows_n, '    ' .. it.n .. 'x ' .. it.name, it.worth > 0 and (commas(it.worth) .. 'g') or '', OKAY)
                end
                if open and #list > max then
                    crows_n = crows_n + 1
                    fill(crows, crows_n, '    ' .. (#list - max) .. ' more', '', DIM, DIM)
                end
            end
        end
    end
    if crows_n == 0 then return NO_CATCH, 1 end
    return crows, crows_n
end

local clear_at = nil
function S.draw_zones(pw)
    local ui = helpers.ui
    local list = tab_cache('zones', build_zones)
    ui.section_begin('fish_zones', 'Zones on Record', pw)
    if #list == 0 then
        ui.note('No zones yet. Each zone you fish in is added here.')
    elseif begin_table(ui, '##fish_zone_tbl', 5, pw) then
        columns(ui, 'Zone', 'Time', 'Casts', 'Caught', 'Rate')
        for _, e in ipairs(list) do
            local c = e.here and ui.UI.value or (e.solid and ui.UI.label or ui.UI.dim)
            imgui.TableNextRow()
            cell(ui, 0, e.name, c); cell(ui, 1, e.time, c); cell(ui, 2, e.casts, c)
            cell(ui, 3, e.caught, c); cell(ui, 4, e.rate_text, c)
        end
        imgui.EndTable()
    end
    ui.note('Best first. Dim zones have less than 10 minutes or 40 casts, so they are not compared yet. The zone you are in is blue.')
    if #list > 0 then
        local armed = clear_at and os.clock() - clear_at < 4.0
        if ui.button(armed and 'Click Again to Clear##fish_zone_clear' or 'Clear Zone Records##fish_zone_clear') then
            if armed then
                cfg.fish_zones = {}
                clear_at, tab_at, dirty = nil, -10, true
                helpers.request_save()
            else
                clear_at = os.clock()
            end
        end
        ui.tip('Deletes the totals of every zone, which also resets lifetime gil and empties the price list. Prices you set are kept. This cannot be undone.')
    end
    ui.section_end()
end

------------------------------------------------------------
-- host: Codex's module host. src: { item_name = fn(id), fish_db = fn() }.
function S.init(host, src)
    cfg, vt, helpers = host.cfg, host.vt, host.helpers
    item_name, fish_db = src.item_name, src.fish_db
    if type(cfg.fish_prices) ~= 'table' then cfg.fish_prices = {} end
    if type(cfg.fish_zones)  ~= 'table' then cfg.fish_zones  = {} end
    bait_id = nil
    dirty = true
end

return S
