--[[
* Schedules - Vana'diel travel + crafting schedule window.
* Module loaded by Codex. Tracks the 8 airship routes (city↔Jeuno),
* Selbina/Mhaura, Mhaura/Whitegate and Whitegate/Nashmau ferries, the Manaclipper loop,
* the Carpenters' Landing barges,
* the 9 crafting guilds (open/close/holiday), and the current RSE
* race + location.
*
* All schedule math lives here (sched_vana_now / sched_status /
* guild_status / rse_current). Cfg fields (show_schedules, sched_*,
* show_sched_*) and vt fields (sched_open, sched_first_draw,
* sched_measured_w, sched_col_*) are still owned by the host.
*
* Host bindings (cfg/vt/helpers/settings) are wired in M.init().
* Shared helpers used here: helpers.is_menu_open, helpers.get_raw_timestamp,
* helpers.draw_titlebar_gear.
--]]

local imgui = require 'imgui'

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { 0.22, 0.20, 0.28, 0.85 },  -- 1
    { 0.18, 0.16, 0.24, 1.00 },  -- 2
    { 0.16, 0.18, 0.26, 1.00 },  -- 3
    { 0.24, 0.28, 0.42, 1.00 },  -- 4
    { 0.32, 0.38, 0.58, 1.00 },  -- 5
    { 0.14, 0.13, 0.20, 1.0 },  -- 6
    { 0.20, 0.18, 0.30, 1.0 },  -- 7
    { 0.20, 0.20, 0.28, 1.0 },  -- 8
}

local M = {}

------------------------------------------------------------
-- SCHEDULES CONSTANTS  (private to module)
------------------------------------------------------------
local GAME_DAY_SECS = 3456  -- earth seconds per Vana'diel day (86400/25)

-- All 8 airship routes (both directions). Board = ship docked, depart = leaves.
-- HorizonXI times from horizonffxi.wiki Horizogenes (MediaWiki:VanaTime.js,
-- Oct 2026): [offset, every 360, arrive, wait] -> board = offset+arrive,
-- depart = board+wait. Rows 1-4 = city -> Jeuno, rows 5-8 = Jeuno -> city.
local AIRSHIPS = {
    { name = 'Bastok',   board_vmins = {14,374,734,1094},   depart_vmins = {74,434,794,1154}   },
    { name = 'Sandy',    board_vmins = {192,552,912,1272},  depart_vmins = {252,612,972,1332}  },
    { name = 'Windurst', board_vmins = {288,648,1008,1368}, depart_vmins = {348,708,1068,1428} },
    { name = 'Kazham',   board_vmins = {110,470,830,1190},  depart_vmins = {160,520,880,1240}  },
    { name = 'Bastok',   board_vmins = {192,552,912,1272},  depart_vmins = {252,612,972,1332}  },
    { name = 'Sandy',    board_vmins = {12,372,732,1092},   depart_vmins = {72,432,792,1152}   },
    { name = 'Windurst', board_vmins = {102,462,822,1182},  depart_vmins = {162,522,882,1242}  },
    { name = 'Kazham',   board_vmins = {290,650,1010,1370}, depart_vmins = {340,700,1060,1420} },
}

local BOATS = {
    -- All boat times: HorizonXI Horizogenes (MediaWiki:VanaTime.js, Oct 2026).
    -- Selbina/Mhaura: docked (boarding) 6:40, 14:40, 22:40; departs 8:00, 16:00, 0:00 VT
    { name = 'Selbina/Mhaura', board_vmins = {400,880,1360}, depart_vmins = {480,960,0} },
    -- Mhaura/Aht Urhgan Whitegate (ToAU): one ship each way, both leave
    -- their port at 4:00, 12:00, 20:00 VT and arrive 6h40 later (10:40,
    -- 18:40, 2:40), so the next ship is docked (boarding) from 2:40, 10:40,
    -- 18:40. Matches Horizogenes, the horizonffxi.wiki route pages and the
    -- fush addon. Boarding Permit needed.
    { name = 'Mhaura/Whitegate', board_vmins = {160,640,1120}, depart_vmins = {240,720,1200} },
    -- Whitegate/Nashmau (ToAU, Silver Sea route): one ship each way, both
    -- docked from 5:00, 13:00, 21:00 VT and leaving at 8:00, 16:00, 0:00.
    -- Matches Horizogenes and LandSandBoat (zone.yaml offset 680 s, 8 VT h
    -- cycle; transport.lua SILVER_SEA). Needs a Silver Sea Ferry Ticket.
    { name = 'Whitegate/Nashmau', board_vmins = {300,780,1260}, depart_vmins = {480,960,0} },
}

-- Manaclipper (Bibiki Bay) — HorizonXI Horizogenes (MediaWiki:VanaTime.js, Oct 2026)
-- Full loop: Bibiki→Purgo→Bibiki→Maliyakaleya Tour→Bibiki→Purgo→Bibiki→Dhalmel Tour (repeats every 24h)
local MANACLIPPERS = {
    { name = 'Bibiki=>Purgo',   board_vmins = {290, 1010}, depart_vmins = {330, 1050} },
    { name = 'Purgo=>Bibiki',   board_vmins = {520, 1240}, depart_vmins = {560, 1280} },
    { name = 'Reef Tour',      board_vmins = {730},        depart_vmins = {770}       },
    { name = 'Dhalmel Tour',   board_vmins = {10},         depart_vmins = {50}        },
}

-- Carpenters' Landing barges (Jugner Forest). HorizonXI Horizogenes
-- (MediaWiki:VanaTime.js, Oct 2026): [offset, every 1440, arrive, wait] ->
-- board = offset+arrive, depart = board+wait. One trip a day per leg (two for
-- Central=>South). The "out of service" runs (South 9:05 / 23:55, North
-- 16:05) carry nobody and are left out.
local BARGES = {
    { name = 'South=>Central', board_vmins = {20},         depart_vmins = {55}         },  -- 0:55
    { name = 'Central=>South', board_vmins = {279, 1160},  depart_vmins = {309, 1190}  },  -- 5:09, 19:50
    { name = 'South=>North',   board_vmins = {575},        depart_vmins = {610}        },  -- 10:10
    { name = 'North=>Central', board_vmins = {1005},       depart_vmins = {1045}       },  -- 17:25
}

-- Crafting guilds: hours and holidays from pyogenes.com guildHelper()
-- 0=Firesday,1=Earthsday,2=Watersday,3=Windsday,4=Iceday,5=Lightningday,6=Lightsday,7=Darksday
local GUILDS = {
    { name = 'Alchemy',    open = 480,  close = 1380, holiday = 5 },  -- Lightningday (HorizonXI, per Horizogenes)
    { name = 'Smithing',   open = 480,  close = 1380, holiday = 2 },  -- Watersday
    { name = 'Bonecraft',  open = 480,  close = 1380, holiday = 3 },  -- Windsday
    { name = 'Goldsmith',  open = 480,  close = 1380, holiday = 4 },  -- Iceday
    { name = 'Clothcraft', open = 360,  close = 1260, holiday = 0 },  -- Firesday
    { name = 'Woodwork',   open = 360,  close = 1260, holiday = 0 },  -- Firesday
    { name = 'Leather',    open = 180,  close = 1080, holiday = 4 },  -- Iceday
    { name = 'Fishing',    open = 180,  close = 1080, holiday = 5 },  -- Lightningday
    { name = 'Cooking',    open = 300,  close = 1200, holiday = 7 },  -- Darksday
}

-- RSE: 8 races x 8 days = 64-day cycle, formula from pyogenes.com
-- RSEdate = 2004-01-28 09:14:24 UTC; M.Hume starts there (index 0)
local RSE_RACES     = { 'Hume M', 'Hume F', 'Elvaan M', 'Elvaan F', 'Taru M', 'Taru F', 'Mithra', 'Galka' }
local RSE_LOCS      = { 'Gusgen Mines', 'Shakrami Maze', 'Ordelle Caves' }
local RSE_START_DAY = 337904  -- vana day of RSE epoch (pyogenes RSEdate)

------------------------------------------------------------
-- HOST BINDINGS (set in M.init)
------------------------------------------------------------
local cfg      = nil
local vt       = nil
local helpers  = nil
local settings = nil

-- Deferred save (host writes it from the frame loop, at most once a
-- second). Used for window-position saves, which otherwise write the
-- settings file on every frame of a drag.
local function save_soon()
    if helpers and helpers.request_save then helpers.request_save()
    elseif settings then settings.save() end
end

------------------------------------------------------------
-- SCHEDULE MATH  (private)
------------------------------------------------------------

-- Get current Vana'diel time components from game memory (same source as World Time clock)
local function sched_vana_now()
    local vs  = math.floor((helpers.get_raw_timestamp() + 92514960) * 25)
    local vd  = math.floor(vs / 86400)
    local tod = vs % 86400
    return {
        total_days = vd,
        weekday    = vd % 8,
        tod_min    = math.floor(tod / 60),   -- 0-1439 (VT minutes)
        tod_vsec   = tod,                    -- 0-86399 (VT seconds, for smooth earth countdowns)
        hour       = math.floor(tod / 3600),
        minute     = math.floor((tod % 3600) / 60),
    }
end

-- Format earth seconds as "Xm Ys" or "Xh Ym"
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

-- Check boarding/departure status for a route
-- sched_status: accepts VT seconds (tod_vsec) for smooth 1-second earth countdowns
-- board_vmins/depart_vmins are still in VT minutes (converted internally)
local function sched_status(tod_vsec, board_vmins, depart_vmins)
    local DAY_VSEC = 86400
    for i, bv in ipairs(board_vmins) do
        local bv_s = bv * 60
        local dv_s = depart_vmins[i] * 60
        local boarding
        if bv_s < dv_s then
            boarding = tod_vsec >= bv_s and tod_vsec < dv_s
        else
            boarding = tod_vsec >= bv_s or tod_vsec < dv_s
        end
        if boarding then
            return { boarding = true,
                earth_depart = ((dv_s - tod_vsec) % DAY_VSEC) / 25.0 }
        end
    end
    local best_diff = DAY_VSEC + 1
    local best_dep  = nil
    for i, bv in ipairs(board_vmins) do
        local bv_s = bv * 60
        local diff = (bv_s - tod_vsec) % DAY_VSEC
        if diff < best_diff then best_diff = diff; best_dep = depart_vmins[i] * 60 end
    end
    return { boarding = false,
        earth_board  = best_diff / 25.0,
        earth_depart = ((best_dep - tod_vsec) % DAY_VSEC) / 25.0 }
end

-- Guild status: returns open/closed/holiday and earth seconds until change
local function guild_status(vn, guild)
    local ts       = vn.tod_vsec                  -- current VT seconds in day
    local open_s   = guild.open  * 60             -- guild.open in VT seconds
    local close_s  = guild.close * 60
    local is_hol   = (vn.weekday == guild.holiday)
    if is_hol then
        local diff = (86400 - ts) + open_s
        return 'Holiday', diff / 25.0
    end
    if ts >= open_s and ts < close_s then
        return 'Open', (close_s - ts) / 25.0
    else
        local diff = (open_s - ts) % 86400
        if diff == 0 then diff = 86400 end
        local tomorrows_day = (vn.weekday + 1) % 8
        if ts >= close_s and tomorrows_day == guild.holiday then
            diff = diff + 86400
        end
        return 'Closed', diff / 25.0
    end
end

-- RSE: current race and days remaining (formula from pyogenes.com)
local function rse_current(vn)
    local elapsed   = vn.total_days - RSE_START_DAY
    local rse_idx   = math.floor(elapsed / 8) % 8 + 1
    local next_idx  = rse_idx % 8 + 1
    local days_in   = elapsed % 8
    local days_left = 7 - days_in
    local loc_idx   = math.floor(elapsed / 8) % 3 + 1
    return RSE_RACES[rse_idx], RSE_RACES[next_idx], days_left, RSE_LOCS[loc_idx]
end

------------------------------------------------------------
-- M.render -- schedules window. Body lifted verbatim from the
-- former host-side render_schedules_window(). Only the bindings
-- were rerouted: cfg/vt come from host, is_menu_open and
-- get_raw_timestamp come from host.helpers, settings is bound
-- at init().
------------------------------------------------------------
------------------------------------------------------------
-- PER-SECOND DISPLAY CACHE
-- Everything shown is in whole earth seconds, so the Vana time snapshot
-- and each row's text/colors are rebuilt once per os.time() second and
-- reused by the frames in between. Cached fields live on the static
-- AIRSHIPS / BOATS / MANACLIPPERS / GUILDS entries (underscore-prefixed).
------------------------------------------------------------
local _vn, _vn_sec = nil, nil

local function sched_vn_cached()
    local t = os.time()
    if t ~= _vn_sec or not _vn then
        _vn = sched_vana_now()
        _vn_sec = t
    end
    return _vn, _vn_sec
end

local function route_view(route, vn, vsec)
    if route._sec ~= vsec then
        route._sec = vsec
        if not route._label then route._label = route.name .. ':' end
        local st = sched_status(vn.tod_vsec, route.board_vmins, route.depart_vmins)
        route._boarding = st.boarding
        if st.boarding then
            route._val = '(' .. fmt_et(st.earth_depart) .. ')'
        else
            local b = st.earth_board
            if     b < 120 then route._r, route._g, route._b = 0.35, 1.0,  0.55  -- < 2min: green
            elseif b < 300 then route._r, route._g, route._b = 0.65, 0.90, 0.35  -- < 5min: yellow-green
            elseif b < 600 then route._r, route._g, route._b = 1.0,  0.80, 0.25  -- < 10min: yellow
            else                route._r, route._g, route._b = 1.0,  0.35, 0.35  -- far: red
            end
            route._val = fmt_et(b)
        end
    end
    return route
end

local _guilds_sec = nil
local function guilds_view(vn, vsec)
    if _guilds_sec == vsec then return end
    _guilds_sec = vsec
    -- Minimum days until next holiday (excluding today's holiday)
    local min_hol_days = 8
    for _, g in ipairs(GUILDS) do
        local days = (g.holiday - vn.weekday) % 8
        if days == 0 then days = 8 end
        if days < min_hol_days then min_hol_days = days end
    end
    for _, g in ipairs(GUILDS) do
        if not g._label then g._label = g.name .. ':' end
        local status, until_sec = guild_status(vn, g)
        local days_until = (g.holiday - vn.weekday) % 8
        if days_until == 0 then days_until = 8 end
        g._status = status
        if status == 'Open' then g._sr, g._sg, g._sb = 0.35, 1.0, 0.55
        elseif status == 'Holiday' then g._sr, g._sg, g._sb = 1.0, 0.80, 0.25
        else g._sr, g._sg, g._sb = 1.0, 0.35, 0.35 end
        g._er, g._eg, g._eb, g._ea = 0.65, 0.78, 0.92, 0.6
        if status == 'Holiday' then
            g._extra = '(Opening In ' .. fmt_et(until_sec) .. ')'
        elseif status == 'Closed' and days_until == min_hol_days then
            if     days_until <= 1 then g._er, g._eg, g._eb = 1.0, 0.35, 0.35
            elseif days_until <= 3 then g._er, g._eg, g._eb = 1.0, 0.80, 0.25
            else                        g._er, g._eg, g._eb = 0.35, 1.0,  0.55 end
            g._ea = 0.85
            local hol_secs = (days_until * 86400 - vn.tod_vsec) / 25.0
            g._extra = '(Holiday In ' .. fmt_et(hol_secs) .. ')'
        elseif status == 'Open' then
            g._extra = '(Closing In ' .. fmt_et(until_sec) .. ')'
        else
            g._extra = '(Opening In ' .. fmt_et(until_sec) .. ')'
        end
    end
end

local _rse = { sec = nil }
local function rse_view(vn, vsec)
    if _rse.sec == vsec then return _rse end
    _rse.sec = vsec
    local cur_race, next_race, days_left, location = rse_current(vn)
    _rse.cur_race, _rse.next_race, _rse.location = cur_race, next_race, location
    if     days_left <= 1 then _rse.rr, _rse.rg, _rse.rb = 1.0, 0.35, 0.35
    elseif days_left <= 3 then _rse.rr, _rse.rg, _rse.rb = 1.0, 0.80, 0.25
    elseif days_left <= 5 then _rse.rr, _rse.rg, _rse.rb = 0.65, 0.90, 0.35
    else                       _rse.rr, _rse.rg, _rse.rb = 0.35, 1.0,  0.55
    end
    if     days_left <= 1 then _rse.nr, _rse.ng, _rse.nb = 0.35, 1.0,  0.55
    elseif days_left <= 3 then _rse.nr, _rse.ng, _rse.nb = 0.65, 0.90, 0.35
    elseif days_left <= 5 then _rse.nr, _rse.ng, _rse.nb = 1.0,  0.80, 0.25
    else                       _rse.nr, _rse.ng, _rse.nb = 1.0,  0.35, 0.35
    end
    _rse.left_txt = days_left .. 'd Left'
    local next_loc_idx = math.floor((vn.total_days - RSE_START_DAY) / 8 + 1) % 3 + 1
    _rse.next_loc = RSE_LOCS[next_loc_idx]
    return _rse
end

-- Window text helper, defined once instead of as a new closure every frame.
-- M.render sets sched_dt (draw list, font, size, scale ratio) before use.
local sched_dt = { dl = nil, font = nil, fs = 0, ratio = 1 }
local sched_dt_p, sched_dt_c, sched_dt_d = { 0, 0 }, { 0, 0, 0, 0 }, { 0, 0 }
local function sched_draw_text(text, cr, cg, cb, ca)
    local st = sched_dt
    local tx, ty = imgui.GetCursorScreenPos()
    sched_dt_p[1] = tx; sched_dt_p[2] = ty
    sched_dt_c[1] = cr; sched_dt_c[2] = cg; sched_dt_c[3] = cb; sched_dt_c[4] = ca
    st.dl:AddText(st.font, st.fs, sched_dt_p, imgui.GetColorU32(sched_dt_c), text)
    local tw = imgui.CalcTextSize(text)
    sched_dt_d[1] = tw * st.ratio; sched_dt_d[2] = st.fs
    imgui.Dummy(sched_dt_d)
end

function M.render()
    if not cfg then return end
    if not cfg.show_schedules then return end
    if cfg.sched_hide_on_menu and helpers.is_menu_open() then return end

    if vt.sched_first_draw then
        imgui.SetNextWindowPos({ cfg.sched_win_x, cfg.sched_win_y }, ImGuiCond_Always)
        vt.sched_first_draw = false
    end

    local scale   = 1.0  -- UI scale removed; sched_font_scale handles all sizing now
    local padding = { 10.0 * scale, 8.0 * scale }
    local spacing = { 6.0 * scale, 4.0 * scale }

    imgui.PushStyleColor(ImGuiCol_WindowBg,  { cfg.sched_bg_color_r, cfg.sched_bg_color_g, cfg.sched_bg_color_b, cfg.sched_bg_color_a })
    imgui.PushStyleColor(ImGuiCol_Border,    _K[1])
    imgui.PushStyleColor(ImGuiCol_TitleBg,          _K[2])
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    _K[2])
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, _K[2])
    -- Button colors (also style the X close button's hover circle).
    imgui.PushStyleColor(ImGuiCol_Button,           _K[3])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,    _K[4])
    imgui.PushStyleColor(ImGuiCol_ButtonActive,     _K[5])
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,   5.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,    padding)
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,      spacing)

    local flags = bit.bor(
        ImGuiWindowFlags_NoScrollbar,
        ImGuiWindowFlags_AlwaysAutoResize,
        ImGuiWindowFlags_NoFocusOnAppearing,
        cfg.sched_lock_ui and ImGuiWindowFlags_NoMove or 0
    )

    -- Use last frame's measured content width + small padding; fall back to estimate on first frame
    local sched_font_ratio = cfg.sched_font_scale
    local sched_padding    = math.floor(28 * scale)
    local sched_max_w
    if vt.sched_measured_w > 0 then
        sched_max_w = vt.sched_measured_w + sched_padding
    elseif cfg.show_sched_guilds then
        sched_max_w = math.floor(420 * scale * math.max(1.0, sched_font_ratio))
    elseif cfg.show_sched_rse then
        sched_max_w = math.floor(290 * scale * math.max(1.0, sched_font_ratio))
    else
        sched_max_w = math.floor(250 * scale * math.max(1.0, sched_font_ratio))
    end
    imgui.SetNextWindowSizeConstraints({ sched_max_w, 0 }, { sched_max_w, 9999 })

    local visible = imgui.Begin('Schedules###Schedules_codex', vt.sched_open, flags)

    -- Sync X click into cfg.show_schedules. Outside the visible branch so
    -- X-clicks on a collapsed window still take effect.
    if not vt.zoning and not vt.sched_open[1] and cfg.show_schedules then
        cfg.show_schedules = false
        settings.save()
    end

    -- Gear runs outside the visible branch so it stays drawn and
    -- clickable on the title bar when the window is collapsed.
    helpers.draw_titlebar_gear('sched', scale, function()
        vt.config_open[1] = not vt.config_open[1]
        vt.cfg_tab = 5
    end)

    if visible then
        imgui.BeginGroup()

        local dl        = imgui.GetWindowDrawList()
        local font      = imgui.GetFont()
        local base_font = imgui.GetTextLineHeight()
        local fs        = cfg.sched_font_scale * base_font * scale
        local fs_ratio  = fs / base_font

        sched_dt.dl, sched_dt.font, sched_dt.fs, sched_dt.ratio = dl, font, fs, fs_ratio
        local draw_text = sched_draw_text

        local label_w   = math.max((imgui.CalcTextSize('Windurst→Jeuno')), (imgui.CalcTextSize('Whitegate/Nashmau:')))
        local label_col = math.floor(label_w * fs_ratio + 18 * scale)
        local val_col   = label_col + math.floor(imgui.CalcTextSize('Boarding') * fs_ratio + 10 * scale)

        local vn, vsec = sched_vn_cached()

        -- AIRSHIPS: Cities → Jeuno
        if cfg.show_sched_air_cities then
            imgui.PushStyleColor(ImGuiCol_Header,        _K[6])
            imgui.PushStyleColor(ImGuiCol_HeaderHovered, _K[7])
            vt.sched_col_city = imgui.CollapsingHeader('City Airships##sched', ImGuiTreeNodeFlags_DefaultOpen or 32)
            imgui.PopStyleColor(2)
            if vt.sched_col_city then
            for i = 1, 4 do
                local route = AIRSHIPS[i]
                local rv = route_view(route, vn, vsec)
                draw_text(rv._label, 0.65, 0.78, 0.92, 1.0)
                imgui.SameLine(label_col, 0)
                if rv._boarding then
                    draw_text('Boarding', 0.35, 1.0, 0.55, 1.0)
                    imgui.SameLine(val_col, 0)
                    draw_text(rv._val, 0.65, 0.78, 0.92, 0.7)
                else
                    draw_text(rv._val, rv._r, rv._g, rv._b, 1.0)
                end
            end
            end -- city collapse
        end

        -- AIRSHIPS: Jeuno → Cities
        if cfg.show_sched_air_jeuno then
            if cfg.show_sched_air_cities then
                imgui.PushStyleColor(ImGuiCol_Separator, _K[8])
                imgui.Separator()
                imgui.PopStyleColor(1)
            end
            imgui.PushStyleColor(ImGuiCol_Header,        _K[6])
            imgui.PushStyleColor(ImGuiCol_HeaderHovered, _K[7])
            vt.sched_col_jeuno = imgui.CollapsingHeader('Jeuno Airships##sched', ImGuiTreeNodeFlags_DefaultOpen or 32)
            imgui.PopStyleColor(2)
            if vt.sched_col_jeuno then
            for i = 5, 8 do
                local route = AIRSHIPS[i]
                local rv = route_view(route, vn, vsec)
                draw_text(rv._label, 0.65, 0.78, 0.92, 1.0)
                imgui.SameLine(label_col, 0)
                if rv._boarding then
                    draw_text('Boarding', 0.35, 1.0, 0.55, 1.0)
                    imgui.SameLine(val_col, 0)
                    draw_text(rv._val, 0.65, 0.78, 0.92, 0.7)
                else
                    draw_text(rv._val, rv._r, rv._g, rv._b, 1.0)
                end
            end
            end -- jeuno collapse
        end

        -- BOATS
        if cfg.show_sched_boats then
            if cfg.show_sched_air_cities or cfg.show_sched_air_jeuno then
                imgui.PushStyleColor(ImGuiCol_Separator, _K[8])
                imgui.Separator()
                imgui.PopStyleColor(1)
            end
            imgui.PushStyleColor(ImGuiCol_Header,        _K[6])
            imgui.PushStyleColor(ImGuiCol_HeaderHovered, _K[7])
            vt.sched_col_boats = imgui.CollapsingHeader('Boats##sched', ImGuiTreeNodeFlags_DefaultOpen or 32)
            imgui.PopStyleColor(2)
            if vt.sched_col_boats then
            for _, route in ipairs(BOATS) do
                local rv = route_view(route, vn, vsec)
                draw_text(rv._label, 0.65, 0.78, 0.92, 1.0)
                imgui.SameLine(label_col, 0)
                if rv._boarding then
                    draw_text('Boarding', 0.35, 1.0, 0.55, 1.0)
                    imgui.SameLine(val_col, 0)
                    draw_text(rv._val, 0.65, 0.78, 0.92, 0.7)
                else
                    draw_text(rv._val, rv._r, rv._g, rv._b, 1.0)
                end
            end
            end -- boats collapse
        end

        -- MANACLIPPER
        if cfg.show_sched_manaclipper then
            if cfg.show_sched_air_cities or cfg.show_sched_air_jeuno or cfg.show_sched_boats then
                imgui.PushStyleColor(ImGuiCol_Separator, _K[8])
                imgui.Separator()
                imgui.PopStyleColor(1)
            end
            imgui.PushStyleColor(ImGuiCol_Header,        _K[6])
            imgui.PushStyleColor(ImGuiCol_HeaderHovered, _K[7])
            vt.sched_col_mana = imgui.CollapsingHeader('Manaclipper##sched', ImGuiTreeNodeFlags_DefaultOpen or 32)
            imgui.PopStyleColor(2)
            if vt.sched_col_mana then
            for _, route in ipairs(MANACLIPPERS) do
                local rv = route_view(route, vn, vsec)
                draw_text(rv._label, 0.65, 0.78, 0.92, 1.0)
                imgui.SameLine(label_col, 0)
                if rv._boarding then
                    draw_text('Boarding', 0.35, 1.0, 0.55, 1.0)
                    imgui.SameLine(val_col, 0)
                    draw_text(rv._val, 0.65, 0.78, 0.92, 0.7)
                else
                    draw_text(rv._val, rv._r, rv._g, rv._b, 1.0)
                end
            end
            end -- mana collapse
        end

        -- CARPENTERS' LANDING BARGES
        if cfg.show_sched_barges then
            if cfg.show_sched_air_cities or cfg.show_sched_air_jeuno or cfg.show_sched_boats or cfg.show_sched_manaclipper then
                imgui.PushStyleColor(ImGuiCol_Separator, _K[8])
                imgui.Separator()
                imgui.PopStyleColor(1)
            end
            imgui.PushStyleColor(ImGuiCol_Header,        _K[6])
            imgui.PushStyleColor(ImGuiCol_HeaderHovered, _K[7])
            vt.sched_col_barges = imgui.CollapsingHeader('Barges##sched', ImGuiTreeNodeFlags_DefaultOpen or 32)
            imgui.PopStyleColor(2)
            if vt.sched_col_barges then
            for _, route in ipairs(BARGES) do
                local rv = route_view(route, vn, vsec)
                draw_text(rv._label, 0.65, 0.78, 0.92, 1.0)
                imgui.SameLine(label_col, 0)
                if rv._boarding then
                    draw_text('Boarding', 0.35, 1.0, 0.55, 1.0)
                    imgui.SameLine(val_col, 0)
                    draw_text(rv._val, 0.65, 0.78, 0.92, 0.7)
                else
                    draw_text(rv._val, rv._r, rv._g, rv._b, 1.0)
                end
            end
            end -- barges collapse
        end

        -- CRAFTING GUILDS
        if cfg.show_sched_guilds then
            if cfg.show_sched_air_cities or cfg.show_sched_air_jeuno or cfg.show_sched_boats or cfg.show_sched_manaclipper or cfg.show_sched_barges then
                imgui.PushStyleColor(ImGuiCol_Separator, _K[8])
                imgui.Separator()
                imgui.PopStyleColor(1)
            end
            imgui.PushStyleColor(ImGuiCol_Header,        _K[6])
            imgui.PushStyleColor(ImGuiCol_HeaderHovered, _K[7])
            vt.sched_col_guilds = imgui.CollapsingHeader('Guilds##sched', ImGuiTreeNodeFlags_DefaultOpen or 32)
            imgui.PopStyleColor(2)
            if vt.sched_col_guilds then
            guilds_view(vn, vsec)
            for _, g in ipairs(GUILDS) do
                draw_text(g._label, 0.65, 0.78, 0.92, 1.0)
                imgui.SameLine(label_col, 0)
                draw_text(g._status, g._sr, g._sg, g._sb, 1.0)
                imgui.SameLine(val_col, 0)
                draw_text(g._extra, g._er, g._eg, g._eb, g._ea)
            end
            end -- guilds collapse
        end

        -- RSE
        if cfg.show_sched_rse then
            imgui.PushStyleColor(ImGuiCol_Header,        _K[6])
            imgui.PushStyleColor(ImGuiCol_HeaderHovered, _K[7])
            vt.sched_col_rse = imgui.CollapsingHeader('RSE##sched', ImGuiTreeNodeFlags_DefaultOpen or 32)
            imgui.PopStyleColor(2)
            if vt.sched_col_rse then
            local rv = rse_view(vn, vsec)
            draw_text('Active:', 0.65, 0.78, 0.92, 1.0)
            imgui.SameLine(label_col, 0)
            draw_text(rv.cur_race, rv.rr, rv.rg, rv.rb, 1.0)
            imgui.SameLine(val_col, 0)
            draw_text(rv.left_txt, rv.rr, rv.rg, rv.rb, 0.75)
            draw_text('Location:', 0.65, 0.78, 0.92, 1.0)
            imgui.SameLine(label_col, 0)
            draw_text(rv.location, 0.90, 0.85, 0.55, 1.0)
            draw_text('Next:', 0.65, 0.78, 0.92, 1.0)
            imgui.SameLine(label_col, 0)
            draw_text(rv.next_race, rv.nr, rv.ng, rv.nb, 0.8)
            draw_text('Next Loc:', 0.65, 0.78, 0.92, 1.0)
            imgui.SameLine(label_col, 0)
            draw_text(rv.next_loc, 0.75, 0.75, 0.80, 0.8)
            end -- rse collapse
        end

        imgui.EndGroup()

        -- Measure content width this frame for next frame's constraint.
        --
        -- IMPORTANT: only accept the measurement when every *visible*
        -- CollapsingHeader is open. When a header is collapsed it stretches
        -- to fill the window's content region, which means the measured
        -- group width includes (window_w - 2*WindowPadding). That value
        -- gets fed into next frame's constraint, which gets stretched to
        -- fill again, and so on -- the window grows by (sched_padding -
        -- 2*WindowPadding) pixels per frame until it hits the screen edge.
        -- Holding the previous measurement when anything is collapsed
        -- breaks the loop. Display-option toggles already reset
        -- sched_measured_w = 0 elsewhere, which forces a remeasure on the
        -- next all-open frame.
        local cw, _ = imgui.GetItemRectSize()
        -- "any visible" guards against the all-unchecked case: with no
        -- sections at all, the EndGroup content is essentially empty
        -- and GetItemRectSize returns the full window content region,
        -- which then gets fed back into next frame's constraint and
        -- runs away to the screen edge -- same feedback loop as a
        -- collapsed CollapsingHeader, just triggered differently.
        local any_visible =
               cfg.show_sched_air_cities
            or cfg.show_sched_air_jeuno
            or cfg.show_sched_boats
            or cfg.show_sched_manaclipper
            or cfg.show_sched_barges
            or cfg.show_sched_guilds
            or cfg.show_sched_rse
        local all_visible_open =
            (not cfg.show_sched_air_cities  or vt.sched_col_city)
        and (not cfg.show_sched_air_jeuno   or vt.sched_col_jeuno)
        and (not cfg.show_sched_boats       or vt.sched_col_boats)
        and (not cfg.show_sched_manaclipper or vt.sched_col_mana)
        and (not cfg.show_sched_barges      or vt.sched_col_barges)
        and (not cfg.show_sched_guilds      or vt.sched_col_guilds)
        and (not cfg.show_sched_rse         or vt.sched_col_rse)
        if cw > 10 and any_visible and all_visible_open then
            vt.sched_measured_w = math.floor(cw)
        end

        -- Save position
        local px, py = imgui.GetWindowPos()
        if not cfg.sched_lock_ui then
            if math.abs(px - cfg.sched_win_x) > 0.5 or math.abs(py - cfg.sched_win_y) > 0.5 then
                cfg.sched_win_x = px; cfg.sched_win_y = py; save_soon()
            end
        end
    end

    imgui.End()
    imgui.PopStyleVar(4)
    imgui.PopStyleColor(8)
end

-- No-op stubs (for fan-out symmetry with other modules)
function M.command(e)    return false end
function M.text_in(e)    end
function M.packet_in(e)  end
function M.unload()      end

------------------------------------------------------------
-- M.init -- bind to host. Must be called once before render.
-- The host hands us:
--   host.cfg      Codex's settings table
--   host.vt       Codex's transient state table
--   host.helpers  shared utilities (is_menu_open, get_raw_timestamp,
--                                   draw_titlebar_gear, ...)
--   host.settings Ashita's settings library
------------------------------------------------------------
function M.init(host)
    cfg      = host.cfg
    vt       = host.vt
    helpers  = host.helpers
    settings = host.settings
end

return M