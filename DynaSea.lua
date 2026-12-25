--[[
* DynaSea - Dynamis Zone Search GUI
* Module loaded by Codex. Window settings (UI/font scale, lock,
* hide-on-menu, BG color, open state) come from the host's cfg under
* the `dynasea_*` namespace. Persisted zone state lives under
* cfg.dynasea_data.
--]]

local imgui = require('imgui')

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { -1, 0 },  -- 1
    { 0.18, 0.16, 0.24, 1.00 },  -- 2
    { 0.28, 0.26, 0.38, 0.90 },  -- 3
    { 0.14, 0.15, 0.20, 1.00 },  -- 4
    { 0.18, 0.20, 0.28, 1.00 },  -- 5
    { 0.14, 0.13, 0.20, 1.00 },  -- 6
    { 0.20, 0.18, 0.30, 1.00 },  -- 7
    { 0.16, 0.18, 0.26, 1.00 },  -- 8
    { 0.24, 0.28, 0.42, 1.00 },  -- 9
    { 0.32, 0.38, 0.58, 1.00 },  -- 10
    { 0.40, 0.70, 1.00, 1.00 },  -- 11
    { 0.40, 0.50, 0.80, 1.00 },  -- 12
    { 0.55, 0.65, 1.00, 1.00 },  -- 13
    { 0.20, 0.20, 0.28, 1.00 },  -- 14
    { 0.85, 0.88, 0.95, 1.00 },  -- 15
}

local M = {}

-- Set in M.init from host:
local cfg      = nil  -- bound to host.cfg
local vt       = nil  -- bound to host.vt
local settings = nil  -- bound to host.settings
local helpers  = nil  -- bound to host.helpers

-- Deferred save (host writes it from the frame loop, at most once a
-- second). Use this anywhere a chat/packet handler or a per-keystroke text
-- box would otherwise call settings.save() directly.
local function save_soon()
    if helpers and helpers.request_save then helpers.request_save()
    elseif settings then settings.save() end
end

-- Bound subtables of cfg.dynasea_data once init() runs:
local zoneCounts          = nil
local zoneExitTime        = nil
local zoneExitTimeDisplay = nil
local zoneExitTimeManual  = nil
local zoneLastSearched    = nil

-- =========================
-- Zones / Keys
-- =========================
local ZONE_KEYS = {
    'sandoria','bastok','windurst','jeuno',
    'beau','xarc','valkurm','bub','qufim','tav',
}

local ZONE_DURATION_MINUTES = {
    sandoria = 210, bastok = 210, windurst = 210, jeuno = 210,
    beau = 210, xarc = 210,
    valkurm = 120, bub = 120, qufim = 120, tav = 120,
}

local ZONE_DURATION_DEFAULT      = 210
local EXIT_TIME_RANGE_MIN_SECONDS = 180
local SECONDS_PER_MINUTE         = 60
local CURSOR_HOLD_TIMEOUT_SEC    = 2.5
local SEARCH_COMMAND_WAIT_SEC    = 0.2
local EXIT_TIME_INPUT_MAX_LENGTH = 24
local RESET_BUTTON_WIDTH         = 120
local RESET_BUTTON_RIGHT_PADDING = 16
local COL_WIDTH_ZONE             = 110
local COL_WIDTH_PLAYERS          = 70
local COL_WIDTH_EXIT             = 182
local COL_WIDTH_LASTSEARCH       = 100
local EXIT_INPUT_INSET           = 8
local WINDOW_WIDTH               = 500
local WINDOW_HEIGHT              = 400

-- In-memory only; not persisted (rebuilt at runtime from search responses)
local zoneLastSeenOpen = {
    sandoria=0, bastok=0, windurst=0, jeuno=0,
    beau=0, xarc=0, valkurm=0, bub=0, qufim=0, tav=0,
}

local pendingPreviousCount = {}
local pendingZoneKey = nil

-- =========================
-- Module-level defaults exported for Codex to merge into its
-- default_config under cfg.dynasea_data. Window-level fields
-- (open/scale/lock/etc.) live as flat host fields and are owned
-- by the host.
-- =========================
M.default_data = T{
    counts = T{
        sandoria='--', bastok='--', windurst='--', jeuno='--',
        beau='--', xarc='--', valkurm='--', bub='--', qufim='--', tav='--',
    },
    exitTime = T{
        sandoria=0, bastok=0, windurst=0, jeuno=0,
        beau=0, xarc=0, valkurm=0, bub=0, qufim=0, tav=0,
    },
    exitTimeDisplay = T{
        sandoria='', bastok='', windurst='', jeuno='',
        beau='', xarc='', valkurm='', bub='', qufim='', tav='',
    },
    exitTimeManual = T{
        sandoria=0, bastok=0, windurst=0, jeuno=0,
        beau=0, xarc=0, valkurm=0, bub=0, qufim=0, tav=0,
    },
    lastSearched = T{
        sandoria=0, bastok=0, windurst=0, jeuno=0,
        beau=0, xarc=0, valkurm=0, bub=0, qufim=0, tav=0,
    },
}

-- Window-level defaults exported so Codex can merge into default_config
M.default_window = {
    dynasea_open         = false,
    dynasea_win_x        = 300,
    dynasea_win_y        = 200,
    dynasea_font_scale   = 1.0,
    dynasea_lock_ui      = false,
    dynasea_hide_on_menu = false,
    dynasea_bg_color_r   = 0.06,
    dynasea_bg_color_g   = 0.07,
    dynasea_bg_color_b   = 0.10,
    dynasea_bg_color_a   = 0.96,
}

-- =========================
-- Helpers
-- =========================
local function FormatTime(epoch)
    if not epoch or epoch == 0 then return '' end
    return os.date('%H:%M:%S', epoch)
end

local function UpdateExitTime(key, previousCount, newCount, now)
    local wasOpen = (previousCount == 'Open' or previousCount == '--' or previousCount == '...')
    local nowHasPlayers = (newCount ~= 'Open')

    if not nowHasPlayers then
        zoneLastSeenOpen[key] = now
    end

    if wasOpen and nowHasPlayers and zoneExitTime[key] == 0 and zoneExitTimeManual[key] == 0 then
        local dur = (ZONE_DURATION_MINUTES[key] or ZONE_DURATION_DEFAULT) * SECONDS_PER_MINUTE
        if zoneLastSeenOpen[key] ~= 0 then
            local gapSeconds = now - zoneLastSeenOpen[key]
            local leftEpoch = zoneLastSeenOpen[key] + dur
            local rightEpoch = now + dur
            if gapSeconds > dur then
                zoneExitTime[key] = 0
            elseif gapSeconds >= EXIT_TIME_RANGE_MIN_SECONDS then
                zoneExitTime[key] = rightEpoch
                zoneExitTimeDisplay[key] = '~' .. FormatTime(leftEpoch) .. ' - ~' .. FormatTime(rightEpoch)
            else
                zoneExitTime[key] = rightEpoch
                zoneExitTimeDisplay[key] = '~' .. FormatTime(leftEpoch)
            end
        end
    elseif not wasOpen and not nowHasPlayers then
        zoneExitTime[key] = 0
        zoneExitTimeDisplay[key] = ''
    end

    if zoneExitTime[key] ~= 0 and now > zoneExitTime[key] then
        zoneExitTime[key] = 0
        zoneExitTimeDisplay[key] = ''
    end
end

local function ClearStaleExitTimes()
    local now = os.time()
    for _,k in ipairs(ZONE_KEYS) do
        local dur = (ZONE_DURATION_MINUTES[k] or ZONE_DURATION_DEFAULT) * SECONDS_PER_MINUTE
        if zoneExitTime[k] ~= 0 and now > zoneExitTime[k] then
            zoneExitTime[k] = 0
            zoneExitTimeDisplay[k] = ''
        end
        if zoneExitTimeManual[k] ~= 0 and now > zoneExitTimeManual[k] + dur then
            zoneExitTimeManual[k] = 0
            zoneExitTimeDisplay[k] = ''
        end
    end
end

local function ClearStaleZoneCounts()
    local now = os.time()
    for _,k in ipairs(ZONE_KEYS) do
        if zoneLastSearched[k] ~= 0 then
            local dur = (ZONE_DURATION_MINUTES[k] or ZONE_DURATION_DEFAULT) * SECONDS_PER_MINUTE
            if (now - zoneLastSearched[k]) > dur then
                zoneCounts[k] = '--'
            end
        end
    end
end

local function ResetZoneState()
    for _,k in ipairs(ZONE_KEYS) do
        zoneCounts[k] = '--'
        zoneExitTime[k] = 0
        zoneExitTimeDisplay[k] = ''
        zoneLastSearched[k] = 0
        zoneLastSeenOpen[k] = 0
        zoneExitTimeManual[k] = 0
    end
    pendingZoneKey = nil
    settings.save()
end

-- =========================
-- Cursor workaround
-- =========================
local holdGuiUntilMouseMoves = false
local holdStartTime = 0.0
local lastMouseX, lastMouseY = nil, nil

local function GetMousePosSafe()
    local ok,x,y = pcall(function()
        local p = imgui.GetMousePos()
        if type(p) == 'table' then return p[1] or p.x, p[2] or p.y end
        return p, select(2, imgui.GetMousePos())
    end)
    if not ok or type(x)~='number' or type(y)~='number' then return nil,nil end
    return x,y
end

local function BeginHoldUntilMouseMoves()
    holdGuiUntilMouseMoves = true
    holdStartTime = os.clock()
    lastMouseX, lastMouseY = GetMousePosSafe()
end

local function ShouldReleaseHold()
    if not holdGuiUntilMouseMoves then return true end
    if os.clock() - holdStartTime >= CURSOR_HOLD_TIMEOUT_SEC then
        holdGuiUntilMouseMoves = false; return true
    end
    local x,y = GetMousePosSafe()
    if x and y and lastMouseX and lastMouseY and (x~=lastMouseX or y~=lastMouseY) then
        holdGuiUntilMouseMoves = false; return true
    end
    return false
end

-- =========================
-- UI helpers
-- =========================
local function DrawHeaderRow(title)
    imgui.Columns(4,nil,false)
    imgui.SetColumnWidth(0,COL_WIDTH_ZONE)
    imgui.SetColumnWidth(1,COL_WIDTH_PLAYERS)
    imgui.SetColumnWidth(2,COL_WIDTH_EXIT)
    imgui.SetColumnWidth(3,COL_WIDTH_LASTSEARCH)
    imgui.Text(title); imgui.NextColumn()
    imgui.Text('Players:'); imgui.NextColumn()
    imgui.Text('Exit Time:'); imgui.NextColumn()
    imgui.Text('Last Search:')
    imgui.Columns(1); imgui.Separator()
end

local function DrawZoneRow(label, cmd, key)
    imgui.Columns(4,nil,false)
    imgui.SetColumnWidth(0,COL_WIDTH_ZONE)
    imgui.SetColumnWidth(1,COL_WIDTH_PLAYERS)
    imgui.SetColumnWidth(2,COL_WIDTH_EXIT)
    imgui.SetColumnWidth(3,COL_WIDTH_LASTSEARCH)

    if imgui.Button(label,_K[1]) then
        pendingPreviousCount[key] = zoneCounts[key]
        pendingZoneKey = key
        zoneCounts[key] = '...'
        settings.save()
        BeginHoldUntilMouseMoves()
        AshitaCore:GetChatManager():ExecuteScriptString(
            '/sendkey esc down;/sendkey esc up;/releasekeys;/wait '..SEARCH_COMMAND_WAIT_SEC..';' .. cmd,'',true)
    end

    imgui.NextColumn()
    imgui.Text(zoneCounts[key])
    imgui.NextColumn()
    imgui.PushItemWidth(COL_WIDTH_EXIT - EXIT_INPUT_INSET)
    local buf = { zoneExitTimeDisplay[key] }
    if imgui.InputText('##exit_'..key, buf, EXIT_TIME_INPUT_MAX_LENGTH) then
        zoneExitTimeDisplay[key] = buf[1]
        zoneExitTime[key] = 0
        if buf[1] == '' then
            zoneExitTimeManual[key] = 0
        else
            zoneExitTimeManual[key] = os.time()
        end
        settings.save()
    end
    imgui.PopItemWidth()
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        if zoneExitTimeManual[key] ~= 0 then
            imgui.Text('Manually entered.')
        elseif zoneExitTime[key] ~= 0 then
            local gapSeconds = zoneLastSearched[key] - zoneLastSeenOpen[key]
            if gapSeconds >= EXIT_TIME_RANGE_MIN_SECONDS then
                imgui.Text('Auto-estimated (range).')
                imgui.Text('Uncertainty window: ' .. gapSeconds .. 's between')
                imgui.Text('last seen Open and run start.')
            else
                imgui.Text('Auto-estimated (single time).')
                imgui.Text('Gap was only ' .. gapSeconds .. 's -- close enough')
                imgui.Text('for a single estimate.')
            end
        elseif zoneCounts[key] == '--' then
            imgui.Text('Zone not searched yet.')
            imgui.Text('Search it to get started.')
        elseif zoneCounts[key] == 'Open' or zoneCounts[key] == '...' then
            if zoneLastSeenOpen[key] == 0 then
                imgui.Text('Zone is open. Search again')
                imgui.Text('after a run starts to estimate.')
            else
                imgui.Text('Zone is open. Waiting for')
                imgui.Text('players to appear.')
            end
        else
            if zoneLastSeenOpen[key] == 0 then
                imgui.Text('Run already in progress when')
                imgui.Text('first searched. Need to catch')
                imgui.Text('it Open to auto-estimate.')
            else
                imgui.Text('Could not estimate: gap between')
                imgui.Text('last seen Open and now exceeded')
                imgui.Text('the zone duration.')
            end
        end
        imgui.EndTooltip()
    end
    imgui.NextColumn()
    imgui.Text(FormatTime(zoneLastSearched[key]))
    imgui.Columns(1)
end

-- =========================
-- Window body: the zone table, command hint and Reset button.
-- Drawn inside the DynaSea window (M.render) and inside the
-- DynaSea tab of the Codex config window (M.render_embedded).
-- =========================
local function draw_body()
    DrawHeaderRow('Cities:')
    DrawZoneRow('Sand D\'oria','/sea "Dynamis - San d\'Oria"','sandoria'); imgui.Separator()
    DrawZoneRow('Bastok','/sea "Dynamis - Bastok"','bastok'); imgui.Separator()
    DrawZoneRow('Windurst','/sea "Dynamis - Windurst"','windurst'); imgui.Separator()
    DrawZoneRow('Jeuno','/sea "Dynamis - Jeuno"','jeuno'); imgui.Separator()

    imgui.Spacing()

    DrawHeaderRow('Outlands:')
    DrawZoneRow('Beaucedine','/sea "Dynamis - Beaucedine"','beau'); imgui.Separator()
    DrawZoneRow('Xarcabard','/sea "Dynamis - Xarcabard"','xarc'); imgui.Separator()
    DrawZoneRow('Valkurm','/sea "Dynamis - Valkurm"','valkurm'); imgui.Separator()
    DrawZoneRow('Buburimu','/sea "Dynamis - Buburimu"','bub'); imgui.Separator()
    DrawZoneRow('Qufim','/sea "Dynamis - Qufim"','qufim'); imgui.Separator()
    DrawZoneRow('Tavnazia','/sea "Dynamis - Tavnazia"','tav'); imgui.Separator()

    imgui.Spacing(); imgui.Separator()

    imgui.Text('Commands: /dynasea or /ds to toggle')
    imgui.SameLine()

    imgui.SetCursorPosX(imgui.GetWindowWidth() - RESET_BUTTON_WIDTH - RESET_BUTTON_RIGHT_PADDING)
    if imgui.Button('Reset',{RESET_BUTTON_WIDTH,0}) then ResetZoneState() end
end

-- =========================
-- in-game menu detection
-- (mirrors how Codex hides its windows on menu open)
-- =========================
local function in_game_menu_open()
    local mm = AshitaCore and AshitaCore:GetMemoryManager()
    if not mm then return false end
    local interface = mm:GetInterfaceControl()
    if not interface then return false end
    return interface:GetMenuOpen() ~= 0
end

-- =========================
-- Module API
-- =========================
function M.init(host)
    cfg      = host.cfg
    vt       = host.vt
    settings = host.settings
    helpers  = host.helpers

    -- Bind subtables. settings.load already merged defaults so these exist.
    zoneCounts          = cfg.dynasea_data.counts
    zoneExitTime        = cfg.dynasea_data.exitTime
    zoneExitTimeDisplay = cfg.dynasea_data.exitTimeDisplay
    zoneExitTimeManual  = cfg.dynasea_data.exitTimeManual
    zoneLastSearched    = cfg.dynasea_data.lastSearched

    ClearStaleExitTimes()
    ClearStaleZoneCounts()
end

function M.render()
    if not cfg or not cfg.dynasea_open then return end
    if cfg.dynasea_hide_on_menu and in_game_menu_open() then return end
    if holdGuiUntilMouseMoves and not ShouldReleaseHold() then return end

    local scale     = 1.0  -- UI scale removed; dynasea_font_scale handles all sizing now
    local font_scale = cfg.dynasea_font_scale or 1.0
    local bg_r = cfg.dynasea_bg_color_r or 0.06
    local bg_g = cfg.dynasea_bg_color_g or 0.07
    local bg_b = cfg.dynasea_bg_color_b or 0.10
    local bg_a = cfg.dynasea_bg_color_a or 0.96

    imgui.SetNextWindowSize(
        { WINDOW_WIDTH * scale, WINDOW_HEIGHT * scale },
        ImGuiCond_Always
    )
    imgui.SetNextWindowPos(
        { cfg.dynasea_win_x or 300, cfg.dynasea_win_y or 200 },
        ImGuiCond_FirstUseEver
    )

    -- Codex-style theme. WindowBg is the user-configurable BG color.
    imgui.PushStyleColor(ImGuiCol_WindowBg,         { bg_r, bg_g, bg_b, bg_a })
    imgui.PushStyleColor(ImGuiCol_TitleBg,          _K[2])
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    _K[2])
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, _K[2])
    imgui.PushStyleColor(ImGuiCol_Border,           _K[3])
    imgui.PushStyleColor(ImGuiCol_FrameBg,          _K[4])
    imgui.PushStyleColor(ImGuiCol_FrameBgHovered,   _K[5])
    imgui.PushStyleColor(ImGuiCol_Header,           _K[6])
    imgui.PushStyleColor(ImGuiCol_HeaderHovered,    _K[7])
    imgui.PushStyleColor(ImGuiCol_Button,           _K[8])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,    _K[9])
    imgui.PushStyleColor(ImGuiCol_ButtonActive,     _K[10])
    imgui.PushStyleColor(ImGuiCol_CheckMark,        _K[11])
    imgui.PushStyleColor(ImGuiCol_SliderGrab,       _K[12])
    imgui.PushStyleColor(ImGuiCol_SliderGrabActive, _K[13])
    imgui.PushStyleColor(ImGuiCol_Separator,        _K[14])
    imgui.PushStyleColor(ImGuiCol_Text,             _K[15])

    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,   6.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)
    imgui.PushStyleVar(ImGuiStyleVar_FrameRounding,    4.0)

    -- Window flags: NoResize always; add NoMove when locked
    local flags = ImGuiWindowFlags_NoResize
    if cfg.dynasea_lock_ui then
        flags = bit.bor(flags, ImGuiWindowFlags_NoMove)
    end

    local visible = { cfg.dynasea_open }
    local begin_ok = imgui.Begin('DynaSea', visible, flags)

    -- Title-bar gear runs OUTSIDE the begin_ok branch so it stays drawn
    -- and clickable on the title bar when the window is collapsed.
    if helpers and helpers.draw_titlebar_gear then
        helpers.draw_titlebar_gear('dyna', 1.0,
            function()
                if vt and vt.config_open then
                    vt.config_open[1] = not vt.config_open[1]
                    vt.cfg_tab = 6
                end
            end)
    end

    if begin_ok then
        draw_body()

        -- Persist window position
        local px, py = imgui.GetWindowPos()
        if px and py then
            if math.abs(px - (cfg.dynasea_win_x or 0)) > 0.5
            or math.abs(py - (cfg.dynasea_win_y or 0)) > 0.5 then
                cfg.dynasea_win_x = px
                cfg.dynasea_win_y = py
                save_soon()
            end
        end
    end
    imgui.End()

    imgui.PopStyleVar(3)
    imgui.PopStyleColor(17)

    -- Sync close-button click back to cfg
    if visible[1] ~= cfg.dynasea_open then
        cfg.dynasea_open = visible[1]
        if vt and vt.cfg_dynasea_open then vt.cfg_dynasea_open[1] = cfg.dynasea_open end
        settings.save()
    end
end

-- Draws the window body inside whatever window/child is current (used by
-- the Codex config window's DynaSea tab). No Begin/End, no position save,
-- no menu hiding: the caller owns the window.
function M.render_embedded()
    if not cfg then return end
    draw_body()
end

function M.command(e)
    local a = e.command:lower():args()
    if #a > 0 and (a[1] == '/dynasea' or a[1] == '/ds') then
        e.blocked = true
        cfg.dynasea_open = not cfg.dynasea_open
        if vt and vt.cfg_dynasea_open then vt.cfg_dynasea_open[1] = cfg.dynasea_open end
        settings.save()
        return true
    end
    return false
end

function M.text_in(e)
    local msg = e.message or e.message_modified or e.text or ''
    local c = msg:match('Search result:%s*(%d+)%s*people found in this area%.')
    if c and pendingZoneKey then
        local key = pendingZoneKey
        local previousCount = pendingPreviousCount[key] or '--'
        pendingPreviousCount[key] = nil
        local newCount = (tonumber(c)==0) and 'Open' or tostring(c)
        local now = os.time()

        zoneCounts[key] = newCount
        zoneLastSearched[key] = now

        UpdateExitTime(key, previousCount, newCount, now)

        pendingZoneKey = nil
        save_soon()
    end
end

function M.packet_in(e)
    -- DynaSea has no packet handling
end

function M.unload()
    if settings then settings.save() end
end

-- Reset all DynaSea-owned window fields to defaults. Called from the
-- config tab's Reset button.
function M.reset_settings(default_config)
    cfg.dynasea_font_scale   = default_config.dynasea_font_scale
    cfg.dynasea_lock_ui      = default_config.dynasea_lock_ui
    cfg.dynasea_hide_on_menu = default_config.dynasea_hide_on_menu
    cfg.dynasea_bg_color_r   = default_config.dynasea_bg_color_r
    cfg.dynasea_bg_color_g   = default_config.dynasea_bg_color_g
    cfg.dynasea_bg_color_b   = default_config.dynasea_bg_color_b
    cfg.dynasea_bg_color_a   = default_config.dynasea_bg_color_a
    settings.save()
end

return M