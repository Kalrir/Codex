--[[
* AutoLockStyle - Automatic per-job /lockstyleset for Codex (Ashita v4)
*
* Trigger: your job changes (main or support), at any Moogle - the Mog
* House one, a Nomad Moogle, anything that swaps jobs. When every menu and
* NPC event has closed (plus the settle delay) this sends
*   /lockstyleset <N>  then  /sl blink
* for the main job's configured set. Login and zoning alone never start
* an attempt, and there is no manual apply.
*
* Why wait? /lockstyleset is silently dropped while an NPC event or a game
* menu is up (and right after zoning). The job change is noticed while the
* Moogle menu is still open, so the send is held until the player is free.
*
* Verify + retry: after sending, the module waits for proof that it took:
*   - the server's appearance packet (0x051) arriving after the send, or
*   - your own model looks changing before the blink.
* If neither shows up within CONFIRM_SECS it goes back to waiting and sends
* again, up to MAX_TRIES. The outgoing lockstyle packet (0x053) is also
* watched so the status can tell "the game ignored it" from "the server
* never answered".
*
* A pending attempt survives zoning (e.g. change job, close the Moogle,
* walk straight out of the Mog House): it is re-sent once the new zone has
* settled.
*
* Settings live under the host cfg `als_*` namespace; per-job set numbers
* live under cfg.als_data.sets.
--]]

local imgui = require('imgui')

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { 240, 0 },  -- 1
    { 0.18, 0.16, 0.24, 1.00 },  -- 2
    { 0.28, 0.26, 0.38, 0.90 },  -- 3
    { 0.85, 0.88, 0.95, 1.00 },  -- 4
}

local M = {}

-- Stylist's blink command, sent after /lockstyleset to force Stylist to
-- re-render the appearance.
local BLINK_CMD = '/sl blink'

-- Verify / retry tuning.
local CONFIRM_SECS     = 4.0   -- seconds after /lockstyleset to wait for proof
local MAX_TRIES        = 3     -- total sends per job change
local ZONE_SETTLE_SECS = 3.0   -- extra wait after a zone-in before sending
local STATUS_EVENT     = 4     -- entity status while in an NPC event/cutscene

-- Packet ids.
local PKT_ZONE_IN    = 0x00A
local PKT_ZONE_OUT   = 0x00B
local PKT_APPEARANCE = 0x051   -- in:  your own appearance (sent after a lockstyle change)
local PKT_LOCKSTYLE  = 0x053   -- out: the client's lockstyle request

-- Bound from host in M.init():
local cfg      = nil
local vt       = nil
local settings = nil
local helpers  = nil

-- Deferred save (host writes it from the frame loop, at most once a
-- second). Used for window-position saves, which otherwise write the
-- settings file on every frame of a drag.
local function save_soon()
    if helpers and helpers.request_save then helpers.request_save()
    elseif settings then settings.save() end
end

------------------------------------------------------------
-- Job id -> short name (mirrors Renkei.lua's table so the two modules
-- agree on numbering). HorizonXI-era jobs 1..18; extra slots are kept
-- so the table is forward-compatible if the server unlocks more.
------------------------------------------------------------
M.JOB_IDS = {
    [1]='WAR',[2]='MNK',[3]='WHM',[4]='BLM',[5]='RDM',[6]='THF',
    [7]='PLD',[8]='DRK',[9]='BST',[10]='BRD',[11]='RNG',[12]='SAM',
    [13]='NIN',[14]='DRG',[15]='SMN',[16]='BLU',[17]='COR',[18]='PUP',
    [19]='DNC',[20]='SCH',[21]='GEO',[22]='RUN',
}
-- Render order for the config grid (only jobs that exist on this server).
M.JOB_ORDER = { 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18 }

------------------------------------------------------------
-- Defaults exported for the host to merge into default_config.
------------------------------------------------------------
-- Nested data (per-job set numbers).
M.default_data = T{
    -- job_id -> lockstyle set number (0 = do nothing for this job)
    sets = T{},
}
for _, id in ipairs(M.JOB_ORDER) do
    M.default_data.sets[id] = 0
end

-- Flat window/behaviour fields.
M.default_window = {
    als_enabled         = true,   -- master on/off
    als_settle_delay    = 2.0,    -- seconds after menus/events close before /lockstyleset
    als_blink_delay     = 1.0,    -- seconds between /lockstyleset and /sl blink
    als_show_status     = false,  -- show the small status window
    als_status_x        = 300,
    als_status_y        = 300,
    als_font_scale      = 1.0,
    als_lock_ui         = false,
    als_hide_on_menu    = false,
    als_bg_color_r      = 0.06,
    als_bg_color_g      = 0.07,
    als_bg_color_b      = 0.10,
    als_bg_color_a      = 0.96,
}

-- Chat logging of every step (/als log). Not persisted.
local verbose = false
local function log(fmt, ...)
    if not verbose then return end
    local ok, msg = pcall(string.format, fmt, ...)
    print('[Codex][AutoLockStyle] ' .. (ok and msg or tostring(fmt)))
end

------------------------------------------------------------
-- Live game-state reads (all guarded; never throw into render loop).
------------------------------------------------------------
local function read_self()
    -- Returns main job, sub job, server id, zone, target index (0s on failure).
    local main, sub, sid, zone, idx = 0, 0, 0, 0, 0
    pcall(function()
        local party = AshitaCore:GetMemoryManager():GetParty()
        if not party then return end
        main = party:GetMemberMainJob(0) or 0
        sub  = party:GetMemberSubJob(0) or 0
        sid  = party:GetMemberServerId(0) or 0
        zone = party:GetMemberZone(0) or 0
        idx  = party:GetMemberTargetIndex(0) or 0
    end)
    return main, sub, sid, zone, idx
end

local function player_status(idx)
    if not idx or idx == 0 then return nil end
    local st = nil
    pcall(function()
        st = AshitaCore:GetMemoryManager():GetEntity():GetStatus(idx)
    end)
    return st
end

-- Your own model looks, used as a second "it worked" signal.
local LOOK_FNS = {
    'GetLookHead', 'GetLookBody', 'GetLookHands', 'GetLookLegs',
    'GetLookFeet', 'GetLookMain', 'GetLookSub', 'GetLookRanged',
}

local function read_self_looks(idx)
    if not idx or idx == 0 then return nil end
    local out = nil
    pcall(function()
        local ent = AshitaCore:GetMemoryManager():GetEntity()
        local t, any = {}, false
        for i, fn in ipairs(LOOK_FNS) do
            local f = ent[fn]
            if f then
                local ok, v = pcall(f, ent, idx)
                if ok and v ~= nil then t[i] = v; any = true end
            end
        end
        if any then out = t end
    end)
    return out
end

local function looks_changed(base, idx)
    if not base then return false end
    local cur = read_self_looks(idx)
    if not cur then return false end
    for i, v in pairs(base) do
        if cur[i] ~= nil and cur[i] ~= v then return true end
    end
    return false
end

-- Menu / event detection.
--
-- GetMenuOpen() alone does NOT catch NPC/event menus (a Moogle is an
-- *event*, not a system menu). So we also read the game's event-system
-- flag and the active game-menu name via the well-known atom0s memory
-- signatures (same ones Stylist/minimapcontrol use), and the player's
-- entity status (4 while in an event). All guarded.
local pGameMenu    = nil
local pEventSystem = nil
local mem_probed   = false

local function probe_menu_memory()
    if mem_probed then return end
    mem_probed = true
    -- The host already found this signature; reuse it when it did.
    if helpers and helpers.game_menu_ptr and helpers.game_menu_ptr ~= 0 then
        pGameMenu = helpers.game_menu_ptr
    else
        pcall(function()
            pGameMenu = ashita.memory.find('FFXiMain.dll', 0,
                '8B480C85C974??8B510885D274??3B05', 16, 0)
        end)
    end
    pcall(function()
        pEventSystem = ashita.memory.find('FFXiMain.dll', 0,
            'A0????????84C0741AA1????????85C0741166A1????????663B05????????0F94C0C3', 0, 0)
    end)
end

local function event_system_active()
    probe_menu_memory()
    if not pEventSystem or pEventSystem == 0 then return false end
    local active = false
    pcall(function()
        local ptr = ashita.memory.read_uint32(pEventSystem + 1)
        if ptr and ptr ~= 0 then
            active = ashita.memory.read_uint8(ptr) == 1
        end
    end)
    return active
end

local function game_menu_name()
    probe_menu_memory()
    if not pGameMenu or pGameMenu == 0 then return '' end
    local name = ''
    pcall(function()
        local menu_pointer = ashita.memory.read_uint32(pGameMenu)
        local menu_val     = ashita.memory.read_uint32(menu_pointer)
        if menu_val == 0 then return end
        local menu_header = ashita.memory.read_uint32(menu_val + 4)
        local s = ashita.memory.read_string(menu_header + 0x46, 16)
        if s then name = s:gsub('%c', '') end
    end)
    return name
end

local function menu_flag_open()
    local open = false
    pcall(function()
        local mm = AshitaCore:GetMemoryManager()
        local interface = mm and mm:GetInterfaceControl()
        if interface then open = (interface:GetMenuOpen() or 0) ~= 0 end
    end)
    return open
end

-- A game menu counts as open unless it is only the chat input line
-- (same rule as the host's helpers.is_menu_open).
local function game_menu_open()
    local name = game_menu_name()
    if name:match('%S') and not name:lower():find('inline', 1, true) then
        return true
    end
    return menu_flag_open()
end

local function in_game_menu_open()
    if event_system_active() then return true end
    return game_menu_open()
end

------------------------------------------------------------
-- Zone tracking.
------------------------------------------------------------
local zoning     = false
local zone_in_at = 0

local function zone_busy(now)
    if zoning then return true end
    if vt and vt.zoning then return true end
    return now < zone_in_at + ZONE_SETTLE_SECS
end

-- Is the player free to take a /lockstyleset right now?
-- Returns true, or false plus a reason: 'zone', 'event' or 'menu'.
local function ready_to_send(now)
    local _, _, _, zone, idx = read_self()
    if zone == 0 or zone_busy(now) then return false, 'zone' end
    if event_system_active() then return false, 'event' end
    if player_status(idx) == STATUS_EVENT then return false, 'event' end
    if game_menu_open() then return false, 'menu' end
    return true
end

------------------------------------------------------------
-- Apply-session state machine:
--   idle -> waiting (held while busy, then the settle delay)
--        -> blink   (lockstyle sent, waiting to blink)
--        -> confirm (blink sent, waiting for proof)
--        -> applied | (back to waiting, up to MAX_TRIES) | unconfirmed
------------------------------------------------------------
local STATE_IDLE    = 'idle'
local STATE_WAIT    = 'waiting'
local STATE_BLINK   = 'blink'
local STATE_CONFIRM = 'confirm'
local STATE_APPLIED = 'applied'
local STATE_FAILED  = 'unconfirmed'
local STATE_NOSET   = 'no set'

local session = {
    state       = STATE_IDLE,
    job_id      = 0,
    set_n       = 0,
    next_time   = 0,
    hold        = nil,    -- why we're still waiting ('zone' | 'event' | 'menu')
    tries       = 0,
    sent_at     = 0,
    pkt_out     = false,  -- client sent a lockstyle packet for this try
    any_pkt_out = false,  -- ...for any try of this job change
    confirmed   = false,
    how         = nil,    -- 'server' | 'look'
    looks       = nil,    -- look snapshot taken just before the send
}

local function pending()
    local s = session.state
    return s == STATE_WAIT or s == STATE_BLINK or s == STATE_CONFIRM
end

local function settle_delay()
    return cfg and cfg.als_settle_delay or 2.0
end

local function send_lockstyle(n)
    pcall(function()
        AshitaCore:GetChatManager():QueueCommand(1, string.format('/lockstyleset %d', n))
    end)
end

local function send_blink()
    pcall(function()
        AshitaCore:GetChatManager():QueueCommand(1, BLINK_CMD)
    end)
end

-- Arm an apply session for the current main job (if it has a set).
-- Nothing is sent here: tick_session holds it until the player is free.
local function begin_apply(job_id)
    if not cfg.als_enabled then return end
    if job_id == 0 then return end
    local n = cfg.als_data.sets[job_id] or 0
    session.job_id      = job_id
    session.set_n       = n
    session.tries       = 0
    session.any_pkt_out = false
    session.confirmed   = false
    session.how         = nil
    session.hold        = nil
    if n <= 0 then
        session.state = STATE_NOSET
        log('%s: no set configured.', M.JOB_IDS[job_id] or job_id)
        return
    end
    session.state     = STATE_WAIT
    session.next_time = os.clock() + settle_delay()
    log('%s: armed set %d, waiting for menus to close.', M.JOB_IDS[job_id] or job_id, n)
end

-- Per-frame driver for the session.
local function tick_session()
    if not pending() then return end
    if not cfg.als_enabled then session.state = STATE_IDLE; return end
    local now = os.clock()

    if session.state == STATE_WAIT then
        -- Hold while busy, pushing the settle timer forward so the delay
        -- counts from the moment everything is closed.
        local ok, why = ready_to_send(now)
        if not ok then
            if session.hold ~= why then log('holding (%s).', why) end
            session.hold      = why
            session.next_time = now + settle_delay()
            return
        end
        session.hold = nil
        if now < session.next_time then return end

        local _, _, _, _, idx = read_self()
        session.tries     = session.tries + 1
        session.sent_at   = now
        session.pkt_out   = false
        session.confirmed = false
        session.how       = nil
        session.looks     = read_self_looks(idx)
        send_lockstyle(session.set_n)
        session.state     = STATE_BLINK
        session.next_time = now + (cfg.als_blink_delay or 1.0)
        log('sent /lockstyleset %d (try %d/%d).', session.set_n, session.tries, MAX_TRIES)
        return
    end

    -- STATE_BLINK / STATE_CONFIRM
    if session.state == STATE_BLINK then
        -- Look check only before the blink: Stylist's blink can redraw
        -- the model and would look like a change.
        if not session.confirmed then
            local _, _, _, _, idx = read_self()
            if looks_changed(session.looks, idx) then
                session.confirmed = true
                session.how       = 'look'
                log('confirmed: your look changed.')
            end
        end
        if now < session.next_time then return end
        send_blink()
        session.state = STATE_CONFIRM
    end

    if session.confirmed then
        session.state = STATE_APPLIED
        log('set %d applied (%s, try %d).', session.set_n, session.how or '?', session.tries)
        return
    end

    local wait = math.max(CONFIRM_SECS, (cfg.als_blink_delay or 1.0) + 1.5)
    if now < session.sent_at + wait then return end

    if session.tries < MAX_TRIES then
        log('no confirmation for try %d (%s); retrying.', session.tries,
            session.pkt_out and 'packet went out, no server reply' or 'no lockstyle packet went out')
        session.state     = STATE_WAIT
        session.next_time = now + settle_delay()
    else
        session.state = STATE_FAILED
        log('gave up after %d tries.', session.tries)
    end
end

------------------------------------------------------------
-- The only trigger: a job change (main or support), at any Moogle.
------------------------------------------------------------
local last_main   = 0
local last_sub    = 0
local last_sid    = 0
local last_login  = false
local throttle_at = 0

local function poll_triggers()
    local now = os.clock()
    if now - throttle_at < 0.5 then return end   -- 2 Hz is plenty
    throttle_at = now

    local main, sub, sid, zone = read_self()
    local logged = zone > 0

    if not logged then
        -- Zoning (or logged out). Keep last_* and any pending session; the
        -- session is re-gated and re-sent after the next zone-in.
        last_login = false
        return
    end

    if not last_login then
        last_login = true
        -- Same character and we already knew its job: a change that
        -- happened across the zone still counts. Otherwise (login, new
        -- character) just record the job without applying.
        local same_char = (sid ~= 0 and sid == last_sid and last_main ~= 0)
        local changed   = same_char and main > 0 and (main ~= last_main or sub ~= last_sub)
        if not same_char and pending() then session.state = STATE_IDLE end
        last_sid, last_main, last_sub = sid, main, sub
        if changed then begin_apply(main) end
        return
    end

    if main > 0 and (main ~= last_main or sub ~= last_sub) then
        log('job change: %s/%s -> %s/%s.',
            M.JOB_IDS[last_main] or last_main, M.JOB_IDS[last_sub] or last_sub,
            M.JOB_IDS[main] or main, M.JOB_IDS[sub] or sub)
        last_main, last_sub, last_sid = main, sub, sid
        begin_apply(main)
    end
end

------------------------------------------------------------
-- Status helpers (status window / /als status).
------------------------------------------------------------
local HOLD_TEXT = {
    zone  = 'waiting for the zone to load',
    event = 'waiting for the Moogle/NPC to finish',
    menu  = 'waiting for menus to close',
}

function M.status_text()
    local jn = M.JOB_IDS[session.job_id] or '--'
    local s  = session.state
    local n  = session.set_n
    if s == STATE_IDLE  then return 'Idle' end
    if s == STATE_NOSET then return string.format('%s: no set configured', jn) end
    if s == STATE_WAIT  then
        if session.hold then
            return string.format('%s: %s...', jn, HOLD_TEXT[session.hold] or session.hold)
        end
        if session.tries > 0 then
            return string.format('%s: not confirmed, resending set %d (%d/%d)...',
                jn, n, session.tries + 1, MAX_TRIES)
        end
        return string.format('%s: sending set %d...', jn, n)
    end
    if s == STATE_BLINK   then return string.format('%s: set %d sent, blinking...', jn, n) end
    if s == STATE_CONFIRM then return string.format('%s: set %d sent, checking it took...', jn, n) end
    if s == STATE_APPLIED then
        if session.tries > 1 then
            return string.format('%s: set %d applied (try %d)', jn, n, session.tries)
        end
        return string.format('%s: set %d applied', jn, n)
    end
    if s == STATE_FAILED then
        if session.any_pkt_out then
            return string.format('%s: set %d sent %d times, server never confirmed it', jn, n, session.tries)
        end
        return string.format('%s: set %d ignored by the game %d times', jn, n, session.tries)
    end
    return s
end

function M.status_color()
    local s = session.state
    if s == STATE_APPLIED then return { 0.55, 0.90, 0.60, 1.0 } end
    if s == STATE_FAILED  then return { 0.95, 0.55, 0.40, 1.0 } end
    if pending() then return { 0.95, 0.85, 0.45, 1.0 } end
    return { 0.70, 0.73, 0.85, 1.0 }
end

------------------------------------------------------------
-- Module API
------------------------------------------------------------
local initialized = false

function M.init(host)
    cfg      = host.cfg
    vt       = host.vt
    settings = host.settings
    helpers  = host.helpers

    -- Make sure every job in the render order has a sets entry.
    for _, id in ipairs(M.JOB_ORDER) do
        if cfg.als_data.sets[id] == nil then cfg.als_data.sets[id] = 0 end
    end
    -- Looks captured by older versions are no longer used; drop them.
    cfg.als_data.fingerprints = nil

    -- The host re-runs init on every zone-in. Only reset on the first
    -- call, so a pending attempt and the known job survive zoning.
    if not initialized then
        initialized   = true
        session.state = STATE_IDLE
        last_main, last_sub, last_sid = 0, 0, 0
        last_login    = false
        zone_in_at    = os.clock()
    end
end

function M.render()
    if not cfg then return end
    -- Always drive the trigger and the send sequence, even with no window shown.
    poll_triggers()
    tick_session()

    if not cfg.als_show_status then return end
    if cfg.als_hide_on_menu and in_game_menu_open() then return end

    local bg_r = cfg.als_bg_color_r or 0.06
    local bg_g = cfg.als_bg_color_g or 0.07
    local bg_b = cfg.als_bg_color_b or 0.10
    local bg_a = cfg.als_bg_color_a or 0.96

    imgui.SetNextWindowSize(_K[1], ImGuiCond_Always)
    imgui.SetNextWindowPos({ cfg.als_status_x or 300, cfg.als_status_y or 300 }, ImGuiCond_FirstUseEver)

    imgui.PushStyleColor(ImGuiCol_WindowBg,         { bg_r, bg_g, bg_b, bg_a })
    imgui.PushStyleColor(ImGuiCol_TitleBg,          _K[2])
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    _K[2])
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, _K[2])
    imgui.PushStyleColor(ImGuiCol_Border,           _K[3])
    imgui.PushStyleColor(ImGuiCol_Text,             _K[4])
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,   6.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)

    local flags = ImGuiWindowFlags_NoResize
    if cfg.als_lock_ui then flags = bit.bor(flags, ImGuiWindowFlags_NoMove) end

    local visible = { cfg.als_show_status }
    if imgui.Begin('AutoLockStyle', visible, flags) then
        if helpers and helpers.draw_titlebar_gear then
            helpers.draw_titlebar_gear('als', 1.0, function()
                if vt and vt.config_open then
                    vt.config_open[1] = not vt.config_open[1]
                    vt.cfg_tab = 8
                end
            end)
        end
        local c = M.status_color()
        imgui.PushStyleColor(ImGuiCol_Text, c)
        imgui.TextWrapped(M.status_text())
        imgui.PopStyleColor(1)

        local px, py = imgui.GetWindowPos()
        if px and py then
            if math.abs(px - (cfg.als_status_x or 0)) > 0.5
            or math.abs(py - (cfg.als_status_y or 0)) > 0.5 then
                cfg.als_status_x = px; cfg.als_status_y = py
                save_soon()
            end
        end
    end
    imgui.End()
    imgui.PopStyleVar(2)
    imgui.PopStyleColor(6)

    if visible[1] ~= cfg.als_show_status then
        cfg.als_show_status = visible[1]
        settings.save()
    end
end

function M.command(e)
    local a = e.command:lower():args()
    if #a == 0 then return false end
    if a[1] ~= '/als' and a[1] ~= '/autolockstyle' then return false end
    e.blocked = true
    local sub = a[2]

    if sub == nil then
        -- bare /als -> open config on the AutoLockStyle tab
        if vt and vt.config_open then
            vt.config_open[1] = true
            vt.cfg_tab = 8
        end
    elseif sub == 'on' then
        cfg.als_enabled = true; settings.save()
        print('[Codex][AutoLockStyle] enabled.')
    elseif sub == 'off' then
        cfg.als_enabled = false; settings.save()
        print('[Codex][AutoLockStyle] disabled.')
    elseif sub == 'blink' then
        send_blink()
        print('[Codex][AutoLockStyle] sent ' .. BLINK_CMD)
    elseif sub == 'status' then
        print('[Codex][AutoLockStyle] ' .. M.status_text())
    elseif sub == 'log' then
        verbose = not verbose
        print('[Codex][AutoLockStyle] step logging ' .. (verbose and 'on.' or 'off.'))
    elseif sub == 'debug' then
        local main, jsub, _, zone, idx = read_self()
        local now = os.clock()
        local ok, why = ready_to_send(now)
        print(string.format('[Codex][AutoLockStyle] job=%s/%s zone=%d state=%s tries=%d/%d',
            M.JOB_IDS[main] or tostring(main), M.JOB_IDS[jsub] or tostring(jsub),
            zone, session.state, session.tries, MAX_TRIES))
        print(string.format('[Codex][AutoLockStyle] ready=%s%s event=%s status=%s menu="%s" menuflag=%s zone_busy=%s',
            tostring(ok), ok and '' or (' (' .. tostring(why) .. ')'),
            tostring(event_system_active()), tostring(player_status(idx)),
            game_menu_name(), tostring(menu_flag_open()), tostring(zone_busy(now))))
        print(string.format('[Codex][AutoLockStyle] last try: lockstyle packet out=%s, confirmed=%s (%s)',
            tostring(session.pkt_out), tostring(session.confirmed), tostring(session.how)))
    else
        print('[Codex][AutoLockStyle] /als [on|off|blink|status|log|debug]')
    end
    return true
end

function M.text_in(e)
    -- No chat triggers (see poll_triggers / tick_session).
end

function M.packet_in(e)
    local id = e.id
    if id == PKT_ZONE_OUT then
        zoning = true
        -- A send in flight when we zoned may have been lost: send it again
        -- after the new zone settles, without counting it as a try.
        if (session.state == STATE_BLINK or session.state == STATE_CONFIRM)
        and not session.confirmed then
            session.tries     = math.max(0, session.tries - 1)
            session.state     = STATE_WAIT
            session.next_time = os.clock() + settle_delay()
            log('zoned mid-send; will resend after the zone loads.')
        end
    elseif id == PKT_ZONE_IN then
        zoning     = false
        zone_in_at = os.clock()
    elseif id == PKT_APPEARANCE then
        if (session.state == STATE_BLINK or session.state == STATE_CONFIRM)
        and not session.confirmed and os.clock() >= session.sent_at then
            session.confirmed = true
            session.how       = 'server'
            log('confirmed: server sent your new appearance.')
        end
    end
end

function M.packet_out(e)
    if e.id == PKT_LOCKSTYLE then
        if session.state == STATE_BLINK or session.state == STATE_CONFIRM then
            session.pkt_out     = true
            session.any_pkt_out = true
            log('lockstyle packet went out.')
        end
    end
end

function M.unload()
    if settings then settings.save() end
end

function M.reset_settings(default_config)
    cfg.als_enabled         = default_config.als_enabled
    cfg.als_settle_delay    = default_config.als_settle_delay
    cfg.als_blink_delay     = default_config.als_blink_delay
    cfg.als_show_status     = default_config.als_show_status
    cfg.als_font_scale      = default_config.als_font_scale
    cfg.als_lock_ui         = default_config.als_lock_ui
    cfg.als_hide_on_menu    = default_config.als_hide_on_menu
    cfg.als_bg_color_r      = default_config.als_bg_color_r
    cfg.als_bg_color_g      = default_config.als_bg_color_g
    cfg.als_bg_color_b      = default_config.als_bg_color_b
    cfg.als_bg_color_a      = default_config.als_bg_color_a
    settings.save()
end

-- Called by the host on the 'load' event (after init). Kept for host
-- compatibility; nothing is applied on load.
function M.on_loaded()
end

return M
