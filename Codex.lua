--[[
* Codex - Combined toolkit for FFXI on Ashita v4 (HorizonXI).
* Host addon: owns cfg/vt, the unified config window, and all Ashita
* event registrations; forwards events to these modules:
*   WorldTime, Limbus, SkyTracker, Fishing, Schedules,
*   DynaSea, Renkei, AutoLockStyle
*
* Place folder at: <Ashita>/addons/codex/
* Load with: /addon load codex
* Commands:
*   /codex               - toggle the unified config window
*   /codex perf          - per-module timing report in chat every 5s (again to stop)
*   /world               - toggle World Time window
*   /limbus              - toggle Limbus window
*   /fsh [reset|hookdebug|learndebug] - toggle Fishing window / reset its session stats / hook or catch-learning diagnostics
*   /schedules | /sch    - toggle Schedules window
*   /sky                 - toggle Sky Tracker window
*   /dynasea   | /ds     - toggle DynaSea window
*   /renkei    | /ren    - toggle Renkei window (show|hide|preview|debug)
*   /als                 - AutoLockStyle (on|off|blink|status|log|debug)
--]]

addon.name    = 'Codex';
addon.author  = 'Kalrir';
addon.version = '1.0';
addon.desc    = "Codex - Vana'diel time, fishing, limbus, dynamis search, and skillchain planning.";

require 'common';
local imgui    = require 'imgui';

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { 1.0, 1.0, 1.0, 1.0 },  -- 1
    { 0.60, 0.63, 0.78, 0.85 },  -- 2
    { 0.08, 0.09, 0.12, 1.0 },  -- 3
    { 540, 460 },  -- 4
    { 100000, 100000 },  -- 5
    { 0.08, 0.09, 0.12, 0.96 },  -- 6
    { 0.18, 0.16, 0.24, 1.00 },  -- 7
    { 0.28, 0.26, 0.38, 0.90 },  -- 8
    { 0.40, 0.50, 0.80, 1.00 },  -- 9
    { 0.55, 0.65, 1.00, 1.00 },  -- 10
    { 0.14, 0.15, 0.20, 1.00 },  -- 11
    { 0.18, 0.20, 0.28, 1.00 },  -- 12
    { 0.40, 0.70, 1.00, 1.00 },  -- 13
    { 0.16, 0.18, 0.26, 1.00 },  -- 14
    { 0.24, 0.28, 0.42, 1.00 },  -- 15
    { 0.32, 0.38, 0.58, 1.00 },  -- 16
    { 0.0, 0.0 },  -- 17
    { 10.0, 9.0 },  -- 18
    { 0.06, 0.07, 0.10, 1.0 },  -- 19
    { 0.22, 0.22, 0.32, 1.0 },  -- 20
    { 0.06, 0.07, 0.10, 0.0 },  -- 21
    { 0.0, 6.0 },  -- 22
    { 0.40, 0.60, 1.00, 1.00 },  -- 23
    { 0, 0, 0, 0 },  -- 24
    { 0.28, 0.32, 0.50, 0.30 },  -- 25
    { 0.32, 0.38, 0.58, 0.45 },  -- 26
    { 0.75, 0.78, 0.90, 1.0 },  -- 27
    { 0, 4 },  -- 28
    { 0.14, 0.13, 0.20, 1.00 },  -- 29
    { 0.20, 0.18, 0.30, 1.00 },  -- 30
    { 0.20, 0.20, 0.28, 1.00 },  -- 31
    { 0.85, 0.88, 0.95, 1.00 },  -- 32
    { 6.0, 6.0 },  -- 33
    { 8.0, 4.0 },  -- 34
    { 0.18, 0.26, 0.20, 1.0 },  -- 35
    { 0.26, 0.40, 0.30, 1.0 },  -- 36
    { 0.18, 0.24, 0.34, 1.0 },  -- 37
    { 0.26, 0.36, 0.52, 1.0 },  -- 38
}
local settings = require 'settings';
local ffi      = require 'ffi';
local d3d      = require 'd3d8';

------------------------------------------------------------
-- Sub-modules. Each module is bound to Codex's cfg / vt /
-- settings / helpers via M.init(host) in load_cb (and again on
-- every zone-in, 0x00A).
------------------------------------------------------------
local WorldTime     = require 'WorldTime';
local Limbus        = require 'Limbus';
local SkyTracker    = require 'SkyTracker';
local Fishing       = require 'Fishing';
local Schedules     = require 'Schedules';
local DynaSea       = require 'DynaSea';
local Renkei        = require 'Renkei';
local AutoLockStyle = require 'AutoLockStyle';

------------------------------------------------------------
-- DEFAULT CONFIG
------------------------------------------------------------
local default_config = T{
    font_scale      = 1.0,   -- text size multiplier
    icon_scale      = 1.0,   -- day icon scale multiplier (relative to font height)
    moon_icon_scale = 1.0,   -- moon icon scale — matches day icon by default
    strip_icon_size = 18,    -- day strip icon size in pixels
    show_vana_day   = true,  -- show Vana'diel day row
    show_day_icon   = true,  -- show inline day icon
    show_earth_time = true,  -- show Earth Time row
    show_moon       = true,  -- show Moon Phase row
    show_moon_icon  = true,  -- show inline moon icon
    show_weather    = true,  -- show Weather row
    show_weather_change = false,  -- popup a center-screen banner when zone weather changes
    weather_sound_enabled = false, -- play a sound when zone weather changes
    weather_sound_volume = 50, -- volume (0-100) of the sound played on a weather change; 0 mutes
    weather_sound_file  = 'wind_chimes.wav', -- file in sounds\ played on a weather change
    show_day_change     = false,  -- popup a center-screen banner when the Vana'diel day changes
    day_sound_enabled   = false,  -- play a sound when the Vana'diel day changes
    day_sound_volume    = 50,    -- volume (0-100) of the sound played on a day change; 0 mutes
    day_sound_file      = 'tower_bell.wav', -- file in sounds\ played on a day change
    light_warn_banner   = false,  -- banner when Lightsday has one real minute left
    light_warn_sound    = false,  -- sound when Lightsday has one real minute left
    light_warn_volume   = 50,    -- volume (0-100) of the Light day warning sound; 0 mutes
    light_warn_file     = 'wind_chimes.wav', -- file in sounds\ played for the Light day warning
    show_strip      = true,  -- show day icon strip
    show_position   = true,  -- show map grid position, e.g. (F-5), right of the day/time row
    show_world_time = true,  -- show the World Time window (persists X-button choice)
    hide_on_menu    = false, -- hide when in-game menu is open
    hide_on_chat_expanded = false, -- hide when the chat log is expanded
    lock_ui         = false, -- lock main window position
    win_x           = 50,    -- saved window X position
    win_y           = 50,    -- saved window Y position
    bg_color_r      = 0.06,
    bg_color_g      = 0.07,
    bg_color_b      = 0.10,
    bg_color_a      = 0.90,
    show_fishing    = false, -- show fishing window
    fish_win_x      = 100,   -- fishing window X
    fish_win_y      = 100,   -- fishing window Y
    fish_skill      = 0.0,   -- user-set fishing skill level (e.g. 66.6)
    show_fish_skill     = true,  -- show Skill Level row
    show_fish_restock   = true,  -- show Restock at row
    show_fish_inventory = true,  -- show Inventory row
    show_fish_clipper   = false, -- show Manaclipper Tickets row (off by default)
    fish_clipper_tickets = 0,    -- per-character: known multi-ticket use count (0..10)
    fish_learned         = {},   -- learned hook-signature -> caught id (resolves ties)
    fish_font_scale     = 1.0,   -- font scale for fishing window
    fish_bg_color_r     = 0.08,  -- match the main Codex window background
    fish_bg_color_g     = 0.09,
    fish_bg_color_b     = 0.12,
    fish_bg_color_a     = 0.96,
    fish_lock_ui        = false,
    fish_hide_on_menu   = false,
    fish_auto_hide      = false,
    fish_auto_hide_mins = 5.0,
    fish_hide_on_move   = false,  -- hide after walking away from the fishing spot (overrides idle)
    -- Catch learning (Fishing.lua CATCH LEARNING): data\fish_learned.lua / data\fish_catches.csv
    fish_learn_enabled  = true,   -- record verified catches and use them to name hooks
    fish_learn_confirm  = 3,      -- catches of a hook pattern before its name counts as confirmed
    fish_learn_log      = true,   -- also append every catch to data\fish_catches.csv
    -- Fishing mini-game bar (0x115/0x0110 stamina tracker)
    fish_bar_enabled      = true,   -- enable the fishing mini-game bar
    fish_bar_x            = 0,      -- bar X (0,0 => auto center-bottom on first show)
    fish_bar_y            = 0,      -- bar Y
    fish_bar_w            = 300,    -- bar width in pixels (pre-scale)
    fish_bar_scale        = 1.0,    -- bar overall scale
    fish_bar_lock         = false,  -- lock bar position
    fish_bar_show_timer   = true,   -- show the countdown timer bar
    fish_bar_show_stamina = true,   -- show the fish stamina readout on the bar
    fish_bar_pct          = false,  -- show stamina as a percentage instead of "N / max"
    fish_bar_show_feeling = true,   -- show the angler's "feeling" readout on the bar
    fish_bar_hold_secs    = 4.0,    -- seconds the result banner stays after the game ends
    -- Fishing bar live stamina read (1:1 with the in-game bar; see Fishing.lua).
    -- The read is relative to FFXiMain.dll (the game client), not Ashita, so the
    -- path is stable across Ashita versions and fixed for a given HorizonXI
    -- client. Baked default is the confirmed path:
    --   [FFXiMain.dll + 0x485C78] -> struct base, then +0x04 = current stamina.
    -- If a client patch ever moves it, edit Base off / Offsets in the Fishing
    -- config tab (or press "Restore Known-Good Values").
    fish_bar_live_enabled = true,   -- read the client's current stamina from memory
    fish_bar_live_mode    = 'static', -- always static (kept for back-compat)
    fish_bar_live_module  = 'FFXiMain.dll',
    fish_bar_live_base    = '0x485C78', -- [FFXiMain.dll + this] -> struct base
    fish_bar_live_offsets = '0x04', -- deref base, then +0x04 = current stamina
    fish_bar_live_bits32  = true,   -- always 32-bit
    fish_bar_live_signed  = false,  -- always unsigned
    fish_bar_live_debug   = false,  -- (unused; kept for back-compat)
    -- Limbus
    show_limbus         = false,
    limbus_win_x        = 200,
    limbus_win_y        = 200,
    limbus_font_scale   = 1.0,
    limbus_bg_color_r   = 0.06,
    limbus_bg_color_g   = 0.07,
    limbus_bg_color_b   = 0.10,
    limbus_bg_color_a   = 0.90,
    limbus_lock_ui      = false,
    limbus_hide_on_menu = false,
    show_limbus_timer   = true,
    show_pod_timer      = true,
    limbus_vortex_msg   = true,  -- center-screen banner on "A vortex materializes" (Limbus.render_vortex_popup)
    limbus_only_in_zone = false, -- hide window when no timers are active (i.e. out of zone)
    -- Schedules
    show_schedules      = false,
    sched_win_x         = 300,
    sched_win_y         = 100,
    sched_font_scale    = 1.0,
    sched_bg_color_r    = 0.06,
    sched_bg_color_g    = 0.07,
    sched_bg_color_b    = 0.10,
    sched_bg_color_a    = 0.90,
    sched_lock_ui       = false,
    sched_hide_on_menu  = false,
    show_sched_air_jeuno = true,
    show_sched_air_cities = true,
    show_sched_boats    = true,
    show_sched_manaclipper = true,
    show_sched_barges   = true,  -- Carpenters' Landing barges
    show_sched_guilds   = true,
    show_sched_rse      = true,

    -- =========================
    -- DynaSea (sub-module: Dynamis zone search)
    -- =========================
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
    dynasea_data         = DynaSea.default_data,

    -- =========================
    -- Renkei (sub-module: skillchain planner)
    -- =========================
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
    renkei_chain_filters = Renkei.default_chain_filters,

    -- =========================
    -- AutoLockStyle (sub-module: per-job /lockstyleset with verify+retry)
    -- =========================
    als_data            = AutoLockStyle.default_data,

    -- Per-module kill switches. When true, the module's text_in and
    -- render callbacks are skipped entirely by the dispatchers below.
    -- Useful for diagnosing client desyncs (rule out one module at a
    -- time) or just turning off a module you never use without
    -- uninstalling. Each flag is set via a "Disable Module" checkbox
    -- on the same line as that module's "Show Window" checkbox in the
    -- config tab.
    -- All modules start off on a fresh install. settings.load only fills in
    -- missing keys, so saved settings keep their own values.
    worldtime_disabled = true,
    limbus_disabled    = true,
    nm_disabled        = true,
    fishing_disabled   = true,
    schedules_disabled = true,
    dynasea_disabled   = true,
    renkei_disabled    = true,
    autolockstyle_disabled = true,
};
-- Merge SkyTracker per-window defaults so the user can edit them
-- via the unified config menu. Guarded in case the require failed --
-- a missing default_window shouldn't take the whole addon down.
if SkyTracker and type(SkyTracker.default_window) == 'table' then
    for k, v in pairs(SkyTracker.default_window) do
        if default_config[k] == nil then default_config[k] = v end
    end
end
-- Fishing session stats keep their defaults next to their rows.
for k, v in pairs(Fishing.stats.defaults) do default_config[k] = v end
-- Merge AutoLockStyle per-window defaults the same way.
if AutoLockStyle and type(AutoLockStyle.default_window) == 'table' then
    for k, v in pairs(AutoLockStyle.default_window) do
        if default_config[k] == nil then default_config[k] = v end
    end
end

------------------------------------------------------------
-- DAY DEFINITIONS
------------------------------------------------------------
-- DAYS / MOON_ICONS now live in WorldTime.lua. We alias them here so
-- load_icons() (which runs in Codex on zone-in) can iterate the same
-- tables. DAY_SYMBOLS was unused at module scope; dropped along with
-- the WT extraction.
local DAYS       = WorldTime.DAYS;
local MOON_ICONS = WorldTime.MOON_ICONS;

------------------------------------------------------------
-- STATE
------------------------------------------------------------
local cfg = settings.load(default_config);

------------------------------------------------------------
-- PRIMITIVE BORDERS
-- Uses Ashita's primitives system (renders outside imgui clip)
------------------------------------------------------------
local vt = {
    is_open       = { true },
    config_open   = { false },
    fish_open     = { true },
    limbus_open   = { true },
    sched_open              = { true },
    sched_col_city      = true,
    sched_col_jeuno     = true,
    sched_col_boats     = true,
    sched_col_mana      = true,
    sched_col_barges    = true,
    sched_col_guilds    = true,
    sched_col_rse       = true,
    sched_first_draw        = true,
    sched_measured_w        = 0,
    cfg_sched_font_scale    = { 1.0 },
    cfg_sched_bg_color      = { 0.06, 0.07, 0.10, 0.90 },
    cfg_sched_lock_ui       = { false },
    cfg_sched_hide_on_menu  = { false },
    cfg_tab       = 1,   -- 1=World Time 2=Limbus 3=NM 4=Fishing 5=Schedules 6=DynaSea 7=Renkei 8=AutoLockStyle
    first_draw    = true,
    fish_open           = { true },
    fish_first_draw     = true,
    fish_skill          = { 0.0 },
    cfg_fish_font_scale = { 1.0 },
    cfg_fish_lock_ui        = { false },
    cfg_fish_hide_on_menu   = { false },
    cfg_fish_auto_hide      = { false },
    cfg_fish_auto_hide_mins = { 5.0 },
    cfg_fish_hide_on_move   = { false },
    cfg_fish_learn_enabled  = { true },
    cfg_fish_learn_confirm  = { 3 },
    cfg_fish_learn_log      = { true },
    fish_learn_io_msg       = nil,  -- result of the last learned-data Export/Import click
    fish_learn_io_ok        = true,
    fish_learn_io_at        = nil,  -- os.clock() of that click (message shown for 6 s)
    fish_last_activity      = nil,  -- os.clock() of last fishing end
    cfg_fish_bg_color   = { 0.08, 0.09, 0.12, 0.96 },
    -- Fishing mini-game bar config widgets
    cfg_fish_bar_enabled      = { false },
    cfg_fish_bar_scale        = { 1.0 },
    cfg_fish_bar_lock         = { false },
    cfg_fish_bar_show_timer   = { true },
    cfg_fish_bar_show_stamina = { true },
    cfg_fish_bar_pct          = { false },
    cfg_fish_bar_show_feeling = { true },
    cfg_fish_bar_hold_secs    = { 4.0 },
    cfg_fish_bar_w            = { 300 },
    -- Live stamina read widgets (module always FFXiMain.dll, always 32-bit)
    cfg_fish_bar_live_enabled = { true },
    cfg_fish_bar_live_module  = { 'FFXiMain.dll' },
    cfg_fish_bar_live_base    = { '0x485C78' },
    cfg_fish_bar_live_offsets = { '0x04' },
    cfg_fish_bar_live_bits32  = { true },
    cfg_fish_bar_live_signed  = { false },
    cfg_fish_bar_live_debug   = { false },
    -- Limbus
    limbus_open         = { true },
    limbus_first_draw   = true,
    cfg_limbus_font_scale = { 1.0 },
    cfg_limbus_bg_color   = { 0.06, 0.07, 0.10, 0.90 },
    cfg_limbus_lock_ui        = { false },
    cfg_limbus_hide_on_menu   = { false },
    -- Sky Tracker
    nm_open             = { true },
    nm_first_draw       = true,
    cfg_nm_font_scale   = { 1.0 },
    cfg_nm_bg_color     = { 0.06, 0.07, 0.10, 0.90 },
    cfg_nm_lock_ui      = { false },
    cfg_nm_hide_on_menu = { false },
    cfg_nm_remote_enabled = { false },
    cfg_nm_remote_url   = { '' },
    cfg_nm_remote_key   = { '' },
    cfg_nm_manual_idx   = { 0 },     -- selected index into NM dropdown (0-based)
    cfg_nm_manual_time  = { '' },    -- time string (HH:MM or HH:MM:SS)
    cfg_show_nm         = { false },
    textures      = {},
    moon_textures = {},
    hh=0, mm=0, ss=0,
    day_index=0,
    moon_pct=0,
    moon_phase='New Moon',
    weather=0,

    -- config slider imgui vars (must be tables)
    cfg_font_scale      = { default_config.font_scale },
    cfg_icon_scale      = { default_config.icon_scale },
    cfg_moon_icon_scale = { default_config.moon_icon_scale },
    cfg_strip_icon_size = { default_config.strip_icon_size },
    cfg_show_vana_day   = { default_config.show_vana_day },
    cfg_show_day_icon   = { default_config.show_day_icon },
    cfg_show_earth_time = { default_config.show_earth_time },
    cfg_show_moon       = { default_config.show_moon },
    cfg_show_moon_icon  = { default_config.show_moon_icon },
    cfg_show_weather    = { default_config.show_weather },
    cfg_show_weather_change = { default_config.show_weather_change },
    cfg_weather_sound_enabled = { default_config.weather_sound_enabled },
    cfg_weather_sound_volume = { default_config.weather_sound_volume },
    cfg_show_day_change   = { default_config.show_day_change },
    cfg_day_sound_enabled = { default_config.day_sound_enabled },
    cfg_day_sound_volume  = { default_config.day_sound_volume },
    cfg_light_warn_banner = { default_config.light_warn_banner },
    cfg_light_warn_sound  = { default_config.light_warn_sound },
    cfg_light_warn_volume = { default_config.light_warn_volume },
    cfg_show_strip      = { default_config.show_strip },
    cfg_show_position   = { default_config.show_position },
    cfg_hide_on_menu    = { default_config.hide_on_menu },
    cfg_hide_on_chat_expanded = { default_config.hide_on_chat_expanded },
    cfg_lock_ui         = { default_config.lock_ui },

    cfg_bg_color      = { default_config.bg_color_r, default_config.bg_color_g,
                          default_config.bg_color_b, default_config.bg_color_a },

    -- DynaSea sub-module config vars
    cfg_dynasea_open          = { false },
    cfg_dynasea_font_scale    = { 1.0 },
    cfg_dynasea_lock_ui       = { false },
    cfg_dynasea_hide_on_menu  = { false },
    cfg_dynasea_bg_color      = { 0.06, 0.07, 0.10, 0.96 },

    -- Renkei sub-module config vars
    cfg_renkei_open           = { false },
    cfg_renkei_font_scale     = { 1.0 },
    cfg_renkei_lock_ui        = { false },
    cfg_renkei_hide_on_menu   = { false },
    cfg_renkei_bg_color       = { 0.08, 0.09, 0.12, 0.96 },
};

------------------------------------------------------------
-- PERFORMANCE: pre-allocated reusable tables (avoids GC pressure every frame)
------------------------------------------------------------
local _dummy = { 0, 0 };  -- reusable dummy size

-- Throttle: vana time + weather only update once per second
local _last_update   = 0;
local _cached_font   = nil; -- cached imgui font handle

-- Cached column widths (recomputed only when font/scale changes)
local _cached_time_col   = 0;
local _cached_scale_key  = '';  -- "font_scale" string to detect changes

------------------------------------------------------------
-- WEATHER DETECTION
------------------------------------------------------------
local pWeather = ashita.memory.find('FFXiMain.dll', 0, '66A1????????663D????72', 0, 0);

-- WEATHER_STRINGS / WEATHER_COLORS now live in WorldTime.lua.
-- get_weather() below still returns the raw weather id used by both
-- modules; only the rendering tables moved.

local function get_weather()
    if pWeather == 0 then return 0; end
    local pointer = ashita.memory.read_uint32(pWeather + 0x02);
    if pointer == 0 then return 0; end
    return ashita.memory.read_uint8(pointer + 0);
end
local pGameMenu = ashita.memory.find('FFXiMain.dll', 0,
    '8B480C85C974??8B510885D274??3B05', 16, 0);

-- The open menu's short name ('fulllog', 'inline', ...), nil when none is open.
local function game_menu_short()
    if pGameMenu == 0 then return nil; end
    local sub = ashita.memory.read_uint32(pGameMenu);
    if sub == 0 then return nil; end
    local val = ashita.memory.read_uint32(sub);
    if val == 0 then return nil; end
    local hdr = ashita.memory.read_uint32(val + 4);
    if hdr == 0 then return nil; end
    local name = string.gsub(ashita.memory.read_string(hdr + 0x46, 16), '\x00', '');
    if name == '' then return nil; end
    local short = name:match('^menu%s+(.+)') or name;
    short = short:gsub('%s+', '');  -- strip all whitespace
    return short;
end

-- Several windows ask every frame; read the menu once per frame instead
-- (_frame_no is advanced at the top of present_cb).
local _frame_no   = 0;
local _menu_frame = -1;
local _menu_open  = false;
local _chat_expanded = false;
local function read_game_menu()
    if _menu_frame == _frame_no then return; end
    _menu_frame = _frame_no;
    local short  = game_menu_short();
    local typing = short ~= nil and short:find('inline') ~= nil;
    -- Always stay visible during chat input
    _menu_open = short ~= nil and not typing;
    -- Typing in the expanded log leaves it expanded
    if not typing then _chat_expanded = short == 'fulllog'; end
end

local function is_menu_open_cached()
    read_game_menu();
    return _menu_open;
end

local function is_chat_expanded()
    read_game_menu();
    return _chat_expanded;
end

------------------------------------------------------------
-- HELPERS
------------------------------------------------------------
local function pad2(n) return string.format('%02d', n); end

local function moon_glyph(pct)
    if pct <= 3  then return '( )'; end
    if pct <= 25 then return '( >'; end
    if pct <= 35 then return '( |'; end
    if pct <= 50 then return '( <'; end
    if pct <= 57 then return ' O '; end
    if pct <= 75 then return '> )'; end
    if pct <= 85 then return '| )'; end
    return '< )';
end

------------------------------------------------------------
-- VANA'DIEL TIME  (Reads Game Memory)
------------------------------------------------------------
local MOON_PHASE_NAMES = {
    [0]='New Moon', [1]='Waxing Crescent', [2]='Waxing Crescent',
    [3]='First Quarter', [4]='Waxing Gibbous', [5]='Waxing Gibbous',
    [6]='Full Moon', [7]='Waning Gibbous', [8]='Waning Gibbous',
    [9]='Last Quarter', [10]='Waning Crescent', [11]='Waning Crescent',
};

local vanatime_pointer = ashita.memory.find('FFXiMain.dll', 0,
    'B0015EC390518B4C24088D4424005068', 0x34, 0);

local function get_raw_timestamp()
    if vanatime_pointer == 0 then return 0; end
    local ptr = ashita.memory.read_uint32(vanatime_pointer);
    return ashita.memory.read_uint32(ptr + 0x0C);
end

local function get_vana_time()
    local ts  = (get_raw_timestamp() + 92514960) * 25;
    local day = math.floor(ts / 86400);
    local hh  = math.floor((ts / 3600) % 24);
    local mm  = math.floor((ts / 60) % 60);
    local ss  = math.floor(ts - (math.floor(ts / 60) * 60));
    local day_index = day % 8;
    local mphase   = (day + 26) % 84;
    local mpercent = ((42 - mphase) * 100) / 42;
    if mpercent < 0 then mpercent = math.abs(mpercent); end
    local moon_pct = math.floor(mpercent + 0.5);
    local moon_phase_idx;
    if mphase >= 38 then
        moon_phase_idx = math.floor((mphase - 38) / 7);
    else
        moon_phase_idx = math.floor((mphase + 46) / 7);
    end
    return hh, mm, ss, day_index, moon_pct, (MOON_PHASE_NAMES[moon_phase_idx] or 'New Moon');
end

------------------------------------------------------------
-- SHARED HELPERS TABLE (passed to sub-modules in M.init)
-- This is the single source of truth for cross-module utilities.
-- Modules access these via host.helpers.<fn>.
------------------------------------------------------------
-- Call a module function; print each distinct error to chat once instead of
-- swallowing it (a silent render error just leaves the UI looking dead).
local _reported_errs = {}
local function report_pcall(tag, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        local msg = tostring(err)
        if not _reported_errs[msg] then
            _reported_errs[msg] = true
            print('[Codex] ' .. tag .. ' error: ' .. msg)
        end
    end
    return ok
end

------------------------------------------------------------
-- DEFERRED SAVE
-- settings.save() is a synchronous disk write. Chat and packet handlers
-- (and per-keystroke text boxes) call helpers.request_save() instead; the
-- write happens from present_cb, at most once per SAVE_MIN_INTERVAL
-- seconds. Pending saves are flushed before the zone-in reload, on
-- zone-out and on unload, so nothing is lost.
------------------------------------------------------------
local SAVE_MIN_INTERVAL = 1.0;
local _save_pending = false;
local _save_last    = -1000;

local function request_save()
    _save_pending = true;
end

local function flush_save(force)
    if not _save_pending then return; end
    local now = os.clock();
    if force or (now - _save_last) >= SAVE_MIN_INTERVAL then
        _save_pending = false;
        _save_last = now;
        settings.save();
    end
end

------------------------------------------------------------
-- SHARED CHAT CLEANING
-- Every chat line goes to several modules' text_in. helpers.chat_clean(raw)
-- strips FFXI escape pairs (\x1e?, \x1f?, \x7f?) and remaining control
-- characters once per line; helpers.chat_lower(raw) is the lowercase of
-- that. One-entry caches: the modules ask in turn for the same string.
------------------------------------------------------------
local _cc_raw, _cc_clean = nil, '';
local _cl_raw, _cl_lower = nil, '';

local function chat_clean(raw)
    if raw ~= _cc_raw then
        _cc_raw = raw;
        _cc_clean = (raw or ''):gsub('\x1e.', ''):gsub('\x1f.', ''):gsub('\x7f.', ''):gsub('%c', '');
    end
    return _cc_clean;
end

local function chat_lower(raw)
    if raw ~= _cl_raw then
        _cl_raw = raw;
        _cl_lower = chat_clean(raw):lower();
    end
    return _cl_lower;
end

local helpers = {
    request_save      = request_save,
    chat_clean        = chat_clean,
    chat_lower        = chat_lower,
    pad2              = pad2,
    moon_glyph        = moon_glyph,
    is_menu_open      = is_menu_open_cached,
    is_chat_expanded  = is_chat_expanded,
    game_menu_ptr     = pGameMenu,   -- shared so AutoLockStyle needn't scan for it again
    get_weather       = get_weather,
    get_vana_time     = get_vana_time,
    get_raw_timestamp = get_raw_timestamp,
};

-- Shared helper: draws a clickable gear icon in the native title bar, just
-- to the left of ImGui's X close button. Works around the title bar's
-- clipping by temporarily expanding the window draw list's clip rect.
--
-- Args:
--   id_suffix: unique imgui id suffix (e.g. "nm", "wt") -- not actually used
--              for hit-testing (we do that ourselves) but kept for clarity.
--   scale:     window-local scale factor (always 1.0 since UI scale removed; font_scale handles sizing)
--   on_click:  function() called when the gear is clicked.
--
-- Must be called between imgui.Begin and imgui.End for THIS window, since
-- we use GetWindowPos/Size and the window's own draw list.
local _gear_shapes = {}
local function draw_titlebar_gear(id_suffix, scale, on_click)
    local gs        = math.floor(15 * scale)
    local sp        = math.floor(4 * scale)
    local x_btn_w   = math.floor(17 * scale)
    local right_pad = math.floor(8 * scale)
    local title_h   = imgui.GetFrameHeight()
    local wx, wy    = imgui.GetWindowPos()
    local ww, _     = imgui.GetWindowSize()

    local gcx = wx + ww - right_pad - x_btn_w - sp - gs * 0.5
    local gcy = wy + title_h * 0.5

    local mx, my = imgui.GetMousePos()
    local hov = mx >= gcx-gs*0.5 and mx <= gcx+gs*0.5
            and my >= gcy-gs*0.5 and my <= gcy+gs*0.5

    if hov and imgui.IsMouseClicked(0) and on_click then
        on_click()
    end

    local dl = imgui.GetWindowDrawList()
    local gear_col = hov and imgui.GetColorU32(_K[1])
                         or  imgui.GetColorU32(_K[2])
    local gr = gs * 0.42
    local gi = gs * 0.22
    local teeth = 6

    -- Expand clip rect to cover the title bar so the gear isn't clipped
    local pushed_clip = false
    if dl.PushClipRectFullScreen then
        pcall(dl.PushClipRectFullScreen, dl)
        pushed_clip = true
    elseif dl.PushClipRect then
        local ok = pcall(dl.PushClipRect, dl,
            {wx, wy}, {wx + ww, wy + title_h + 2}, false)
        if ok then pushed_clip = true end
    end

    -- The teeth's corners are kept per window and worked out again only when
    -- the window has moved.
    local shape = _gear_shapes[id_suffix]
    if shape == nil or shape.x ~= gcx or shape.y ~= gcy or shape.size ~= gs then
        shape = { x = gcx, y = gcy, size = gs }
        for t = 0, teeth-1 do
            local a0=(t/teeth)*math.pi*2;       local a1=a0+(0.25/teeth)*math.pi*2
            local a2=a0+(0.50/teeth)*math.pi*2; local a3=a0+(0.75/teeth)*math.pi*2
            shape[t + 1] = {
                {gcx+math.cos(a0)*gi, gcy+math.sin(a0)*gi},
                {gcx+math.cos(a1)*gr, gcy+math.sin(a1)*gr},
                {gcx+math.cos(a2)*gr, gcy+math.sin(a2)*gr},
                {gcx+math.cos(a3)*gi, gcy+math.sin(a3)*gi},
            }
        end
        _gear_shapes[id_suffix] = shape
    end
    for t = 1, teeth do
        local q = shape[t]
        dl:AddQuadFilled(q[1], q[2], q[3], q[4], gear_col)
    end
    dl:AddCircleFilled({gcx, gcy}, gs*0.16, imgui.GetColorU32(_K[3]))

    if pushed_clip and dl.PopClipRect then
        pcall(dl.PopClipRect, dl)
    end
end
helpers.draw_titlebar_gear = draw_titlebar_gear

------------------------------------------------------------
-- TEXTURE LOADING
------------------------------------------------------------
local D3DFMT_A8R8G8B8 = 21;
local D3DPOOL_MANAGED  = 1;
local TEX_SIZE         = 48;

local _d3d_device = nil; -- lazily cached, reset on zone

local function get_d3d_device()
    if _d3d_device ~= nil then return _d3d_device; end
    local device = d3d.get_device();
    if device == nil then return nil; end
    _d3d_device = device;
    return _d3d_device;
end

local function reset_d3d_device()
    _d3d_device = nil;
end

local D3DX_DEFAULT     = 0xFFFFFFFF;

local function load_tex(device, path)
    if not ashita.fs.exists(path) then return nil; end
    local tp = ffi.new('IDirect3DTexture8*[1]');
    local res = ffi.C.D3DXCreateTextureFromFileExA(
        device, path,
        TEX_SIZE, TEX_SIZE, 1, 0,
        D3DFMT_A8R8G8B8, D3DPOOL_MANAGED,
        D3DX_DEFAULT, D3DX_DEFAULT,
        0, nil, nil, tp
    );
    if res ~= ffi.C.S_OK or tp[0] == nil then return nil; end
    local img = d3d.gc_safe_release(ffi.cast('IDirect3DTexture8*', tp[0]));
    return { ptr = tonumber(ffi.cast('uint32_t', tp[0])), obj = img };
end

local function load_icons()
    local device = get_d3d_device();
    if device == nil then return; end
    local base = addon.path .. 'icons\\';
    for i = 0, 7 do
        local day = DAYS[i];
        if day then
            vt.textures[i] = load_tex(device, base .. day.icon .. '.png');
        end
    end
    for phase, icon in pairs(MOON_ICONS) do
        vt.moon_textures[phase] = load_tex(device, base .. icon .. '.png');
    end
end

------------------------------------------------------------
-- BACKGROUND LOADING  (ThemeName-bg.png, ThemeName-tl/tr/bl/br.png)
------------------------------------------------------------
------------------------------------------------------------
-- FISHING SKILL
-- User sets their current level via InputFloat in the config.
-- Skill-ups come from packet 0x029 (same as xitools/fishe.lua):
--   message==38, param==48 → value/10 = increment (1=+0.1, 2=+0.2)
-- cfg.fish_skill is the float value (e.g. 66.6), saved to disk.
-- vt.fish_skill is the imgui {float} table for live display.
------------------------------------------------------------

-- POOL_RESETS table now lives in Fishing.lua.

-- render_fishing_window now lives in Fishing.lua (see Fishing.render).
-- limbusTimer / podTimer / render_limbus_window now live in Limbus.lua.
-- SCHEDULES (airships/boats/manaclipper/guilds/RSE) data tables, math,
-- and render_schedules_window now live in Schedules.lua (see Schedules.render).


------------------------------------------------------------
-- CONFIG UI KIT  (layout modeled on TrueFPS's settings panel)
--
-- Each group of options sits in a bordered panel with a soft drop
-- shadow and a titled rule. Inside, a two-column table: the label on
-- the left (hover it for help), the control on the right, and short
-- status notes beside the control. Sliders preview live and save when
-- you let go; a small Reset appears next to any slider moved off its
-- default.
--
-- Colors are Codex's existing palette (labels, hints, accent blue,
-- warning red, purple buttons); only the panel fill is new.
--
-- Panel backgrounds are drawn before their contents using the height
-- measured on the previous frame (TrueFPS does the same for its
-- shadow), so no newer child-window flags are needed.
------------------------------------------------------------
local UI = {
    label   = { 0.75, 0.78, 0.90, 1.00 },  -- row labels (Codex label color)
    dim     = { 0.55, 0.58, 0.72, 1.00 },  -- notes / hints ("-- /world" color)
    head    = { 0.55, 0.65, 1.00, 1.00 },  -- panel titles (slider grab active)
    value   = { 0.40, 0.70, 1.00, 1.00 },  -- live readouts (check mark blue)
    warn    = { 1.00, 0.55, 0.45, 1.00 },  -- Disable Module red
    panel   = { 0.11, 0.12, 0.17, 1.00 },  -- panel fill, between window and frame bg
    border  = { 0.28, 0.26, 0.38, 0.90 },  -- Codex border color
    shadow  = { 0.00, 0.00, 0.00, 0.35 },
    btn     = { 0.20, 0.18, 0.28, 1.00 },  -- Reset / Copy / Test buttons
    btn_hov = { 0.30, 0.28, 0.42, 1.00 },
}
local UI_PAD_X    = 10    -- panel inner padding
local UI_PAD_Y    = 8
local UI_SPACE_Y  = 6     -- item spacing inside panels
local UI_GAP      = 12    -- space between panels
local UI_SHADOW   = 3
local UI_RULE_W   = 2.0   -- thickness of the lines beside panel titles
local UI_SLIDER_W = 160
local UI_LABEL_REFS = { 'Hide When Chat Expanded Only', 'Hide In Game Menus', 'Re-Send Lock Every', 'Block Others\' FX', 'Show Only In Zone' }  -- widest labels set the label column

local _ui_sec_h = {}      -- panel id -> height measured last frame
local _ui_sec   = nil     -- panel currently open

local function ui_text(col, text)
    imgui.PushStyleColor(ImGuiCol_Text, col)
    imgui.Text(text)
    imgui.PopStyleColor(1)
end

-- Hover help for the last item, wrapped to a readable width.
local function ui_tip(text)
    if not text or not imgui.IsItemHovered() then return end
    if imgui.PushTextWrapPos then
        imgui.BeginTooltip()
        imgui.PushTextWrapPos(imgui.GetTextLineHeight() * 24)
        imgui.Text(text)
        imgui.PopTextWrapPos()
        imgui.EndTooltip()
    else
        imgui.SetTooltip(text)
    end
end

-- Short note beside the last control; drops to its own line if it won't fit.
local function ui_side(text, col)
    local fits = true
    if imgui.GetItemRectMax then
        local mx = imgui.GetItemRectMax()
        local cx = imgui.GetCursorScreenPos()
        local aw = imgui.GetContentRegionAvail()
        if type(mx) == 'number' and type(cx) == 'number' and type(aw) == 'number' then
            fits = (mx + 8 + imgui.CalcTextSize(text)) <= (cx + aw)
        end
    end
    if fits then imgui.SameLine(0, 8) end
    imgui.AlignTextToFramePadding()
    imgui.PushStyleColor(ImGuiCol_Text, col or UI.dim)
    imgui.TextWrapped(text)
    imgui.PopStyleColor(1)
end

local function ui_section_begin(id, title, width)
    local x, y = imgui.GetCursorScreenPos()
    local dl   = imgui.GetWindowDrawList()
    local h    = _ui_sec_h[id]
    if h and h > 0 then
        dl:AddRectFilled({ x + UI_SHADOW, y + UI_SHADOW }, { x + width + UI_SHADOW, y + h + UI_SHADOW },
            imgui.GetColorU32(UI.shadow), 5.0)
        dl:AddRectFilled({ x, y }, { x + width, y + h }, imgui.GetColorU32(UI.panel), 5.0)
        dl:AddRect({ x, y }, { x + width, y + h }, imgui.GetColorU32(UI.border), 5.0, 0, 1.0)
    end
    _ui_sec = { id = id, x = x, y = y, w = width }

    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing, { 8.0, UI_SPACE_Y })
    imgui.Dummy({ 0, math.max(0, UI_PAD_Y - UI_SPACE_Y) })
    imgui.Indent(UI_PAD_X)

    -- Title centered in the panel, with a rule on each side.
    local hx, hy = imgui.GetCursorScreenPos()
    local tw = imgui.CalcTextSize(title)
    local tx = x + (width - tw) * 0.5
    imgui.SetCursorPosX(imgui.GetCursorPosX() + (tx - hx))
    ui_text(UI.head, title)
    local ly  = hy + imgui.GetTextLineHeight() * 0.5
    local col = imgui.GetColorU32(UI.border)
    local lx1, lx2 = x + UI_PAD_X, tx - 8
    local rx1, rx2 = tx + tw + 8, x + width - UI_PAD_X
    if lx2 > lx1 then dl:AddLine({ lx1, ly }, { lx2, ly }, col, UI_RULE_W) end
    if rx2 > rx1 then dl:AddLine({ rx1, ly }, { rx2, ly }, col, UI_RULE_W) end
end

local function ui_section_end()
    local s = _ui_sec
    if not s then return end
    imgui.Unindent(UI_PAD_X)
    imgui.Dummy({ 0, math.max(0, UI_PAD_Y - UI_SPACE_Y) })
    local _, y2 = imgui.GetCursorScreenPos()
    _ui_sec_h[s.id] = (y2 - UI_SPACE_Y) - s.y
    -- Gap to the next panel, made with a real item while the panel's own
    -- spacing is still pushed: the next item lands exactly UI_GAP below the
    -- panel, whatever spacing the host window uses. (Moving the cursor with
    -- SetCursorPosY instead trips ImGui's "extend window boundaries" error
    -- when a panel is the last thing in a window or child.)
    imgui.Dummy({ 0, math.max(0, UI_GAP - 2 * UI_SPACE_Y) })
    imgui.PopStyleVar(1)
    _ui_sec = nil
end

-- Two-column rows table for the open panel. Call imgui.EndTable() when done.
local function ui_rows_begin(id)
    local s  = _ui_sec
    local tw = (s and s.w or 300) - 2 * UI_PAD_X
    if not imgui.BeginTable(id, 2, ImGuiTableFlags_SizingFixedFit or 0, { tw, 0 }) then return false end
    local lw = 0
    for _, t in ipairs(UI_LABEL_REFS) do lw = math.max(lw, (imgui.CalcTextSize(t))) end
    imgui.TableSetupColumn('label',   ImGuiTableColumnFlags_WidthFixed or 0, lw + 16)
    imgui.TableSetupColumn('control', ImGuiTableColumnFlags_WidthStretch or 0)
    return true
end

local function ui_row(label, help, col)
    imgui.TableNextRow()
    imgui.TableSetColumnIndex(0)
    imgui.AlignTextToFramePadding()
    ui_text(col or UI.label, label)
    ui_tip(help)
    UI.row_help = help   -- so the row's control can show the same help
    imgui.TableSetColumnIndex(1)
end

-- Checkbox bound to a 1-element vt mirror; saves on click.
-- A row's `apply` is either a function(v) or the name of the cfg key the
-- value goes to (no closure needed for plain setters).
local function ui_apply(apply, v)
    if type(apply) == 'string' then cfg[apply] = v
    elseif apply then apply(v) end
end

local function ui_check(id, var, apply, help)
    local changed = imgui.Checkbox(id, var)
    if changed then
        ui_apply(apply, var[1])
        settings.save()
    end
    ui_tip(help)
    return changed
end

local function ui_button(label, w)
    imgui.PushStyleColor(ImGuiCol_Button,        UI.btn)
    imgui.PushStyleColor(ImGuiCol_ButtonHovered, UI.btn_hov)
    local clicked = imgui.Button(label, { w or 0, 0 })
    imgui.PopStyleColor(2)
    return clicked
end

-- Slider bound to a vt mirror. Applies live while dragging, saves on
-- release, and shows a small Reset when off its default.
local function ui_slider(kind, id, var, mn, mx, fmt, def, apply, help, width)
    imgui.SetNextItemWidth(width or UI_SLIDER_W)
    local changed
    if kind == 'int' then
        changed = imgui.SliderInt(id, var, mn, mx, fmt)
    else
        changed = imgui.SliderFloat(id, var, mn, mx, fmt)
    end
    if changed then ui_apply(apply, var[1]) end
    local done = changed
    if imgui.IsItemDeactivatedAfterEdit then done = imgui.IsItemDeactivatedAfterEdit() end
    if done then settings.save() end
    ui_tip(help)
    if def ~= nil and math.abs(var[1] - def) > 1e-4 then
        imgui.SameLine(0, 6)
        imgui.PushStyleColor(ImGuiCol_Button,        UI.btn)
        imgui.PushStyleColor(ImGuiCol_ButtonHovered, UI.btn_hov)
        local reset = imgui.SmallButton('Reset' .. id)
        imgui.PopStyleColor(2)
        if reset then
            var[1] = def
            ui_apply(apply, def)
            settings.save()
        end
    end
end

-- Sub-tab bars (Limbus, DynaSea, Renkei) styled like the sidebar:
-- dark idle tabs, lighter selected tab with the blue accent overline,
-- bright text on the selected tab and dim text on the rest. Tab color
-- constants were renamed in newer ImGui (TabActive -> TabSelected,
-- TabUnfocused -> TabDimmed), so only the ones this client defines are
-- pushed; ui_tab_bar_end pops exactly what ui_tab_bar_begin pushed.
local UI_TAB = {
    idle     = { 0.09, 0.10, 0.14, 1.00 },  -- sidebar idle tab
    hover    = { 0.24, 0.28, 0.42, 1.00 },  -- button hovered
    active   = { 0.16, 0.18, 0.26, 1.00 },  -- sidebar active tab
    accent   = { 0.40, 0.60, 1.00, 1.00 },  -- sidebar accent bar
    text_on  = { 0.88, 0.92, 1.00, 1.00 },  -- sidebar active label
    text_off = { 0.55, 0.58, 0.72, 1.00 },  -- sidebar idle label
}
-- Scrollbars for every Codex window (config window, module windows, their
-- child regions, combo lists and popups). Pushed once around all of
-- Codex's rendering in present_cb, so other addons are not affected.
local UI_SCROLL = {
    bg     = { 0.06, 0.07, 0.10, 0.60 },  -- sidebar background, see-through
    grab   = { 0.20, 0.18, 0.28, 1.00 },  -- Reset / Copy button
    hover  = { 0.30, 0.28, 0.42, 1.00 },  -- Reset / Copy button hovered
    active = { 0.40, 0.50, 0.80, 1.00 },  -- slider grab
}
-- (index, color) pairs; an index this ImGui build lacks is nil and skipped.
local UI_SCROLL_PUSH = {
    { ImGuiCol_ScrollbarBg,          UI_SCROLL.bg },
    { ImGuiCol_ScrollbarGrab,        UI_SCROLL.grab },
    { ImGuiCol_ScrollbarGrabHovered, UI_SCROLL.hover },
    { ImGuiCol_ScrollbarGrabActive,  UI_SCROLL.active },
}
local function ui_push_list(list)
    local n = 0
    for i = 1, #list do
        local e = list[i]
        if e[1] ~= nil then imgui.PushStyleColor(e[1], e[2]); n = n + 1; end
    end
    return n
end

local function ui_scroll_colors_push()
    return ui_push_list(UI_SCROLL_PUSH)
end

local _ui_tab_sel    = {}   -- tab bar id -> label selected last frame
local _ui_tab_pushed = {}   -- stack of color counts, one per open bar

local UI_TAB_PUSH = {
    { ImGuiCol_Tab,                 UI_TAB.idle },
    { ImGuiCol_TabHovered,          UI_TAB.hover },
    { ImGuiCol_TabActive,           UI_TAB.active },
    { ImGuiCol_TabSelected,         UI_TAB.active },
    { ImGuiCol_TabSelectedOverline, UI_TAB.accent },
    { ImGuiCol_TabUnfocused,        UI_TAB.idle },
    { ImGuiCol_TabUnfocusedActive,  UI_TAB.active },
    { ImGuiCol_TabDimmed,           UI_TAB.idle },
    { ImGuiCol_TabDimmedSelected,   UI_TAB.active },
}

local function ui_tab_bar_begin(id)
    local n = ui_push_list(UI_TAB_PUSH)
    local open = imgui.BeginTabBar(id, ImGuiTabBarFlags_DrawSelectedOverline or 0)
    if open then
        _ui_tab_pushed[#_ui_tab_pushed + 1] = n
    else
        imgui.PopStyleColor(n)
    end
    return open
end

local function ui_tab_bar_end()
    imgui.EndTabBar()
    local n = table.remove(_ui_tab_pushed) or 0
    if n > 0 then imgui.PopStyleColor(n) end
end

-- BeginTabItem with sidebar-style label colors. The selected label is
-- known from last frame, so the text color is set before the tab draws.
local function ui_tab_item(bar, label)
    local on = (_ui_tab_sel[bar] == label)
    imgui.PushStyleColor(ImGuiCol_Text, on and UI_TAB.text_on or UI_TAB.text_off)
    local open = imgui.BeginTabItem(label)
    imgui.PopStyleColor(1)
    if open then _ui_tab_sel[bar] = label end
    return open
end

-- A dim wrapped explanation line inside a panel (outside a table),
-- wrapped at the panel's right edge.
local function ui_note(text)
    imgui.PushStyleColor(ImGuiCol_Text, UI.dim)
    local s = _ui_sec
    if s and imgui.PushTextWrapPos then
        local wx = imgui.GetWindowPos()
        imgui.PushTextWrapPos(s.x + s.w - UI_PAD_X - wx)
        imgui.Text(text)
        imgui.PopTextWrapPos()
    else
        imgui.TextWrapped(text)
    end
    imgui.PopStyleColor(1)
end

-- Full-width block inside the open panel: a one-column table sized to
-- the panel, so headers, tables and wide widgets stop at the panel edge.
-- Call ui_block_end() when done (only if this returned true).
local function ui_block_begin(id)
    local s  = _ui_sec
    local tw = (s and s.w or 300) - 2 * UI_PAD_X
    if not imgui.BeginTable(id, 1, 0, { tw, 0 }) then return false end
    imgui.TableNextRow()
    imgui.TableSetColumnIndex(0)
    return true
end
local function ui_block_end()
    imgui.EndTable()
end

-- Width available to a panel at the cursor (leaves room for its shadow).
local function ui_panel_width()
    return math.max(100, (imgui.GetContentRegionAvail()) - UI_SHADOW - 2)
end

-- The kit, shared with modules through host.helpers.ui so their own
-- windows (Renkei) can use the same panel layout and tab colors.
helpers.ui = {
    UI = UI, TAB = UI_TAB, PAD_X = UI_PAD_X, SHADOW = UI_SHADOW, SLIDER_W = UI_SLIDER_W,
    text = ui_text, tip = ui_tip, side = ui_side, note = ui_note, button = ui_button, check = ui_check, slider = ui_slider,
    section_begin = ui_section_begin, section_end = ui_section_end, panel_width = ui_panel_width,
    rows_begin = ui_rows_begin, row = ui_row, block_begin = ui_block_begin, block_end = ui_block_end,
    tab_bar_begin = ui_tab_bar_begin, tab_bar_end = ui_tab_bar_end, tab_item = ui_tab_item,
}

------------------------------------------------------------
-- CONFIG WINDOW HELPERS
-- Shared row/pane helpers for render_config, defined once instead of as
-- new closures every frame the config window is open. render_config sets
-- the layout fields of CFGW (window size, sidebar width, label column,
-- slider width) each frame before the tabs use them.
------------------------------------------------------------
local CFGW = { win_w = 0, win_h = 0, sidebar_w = 110, label_col = 0, sliderW = 0 }

-- Reused one-element value buffers for checkboxes/sliders, keyed per row,
-- instead of a new { value } table per row per frame. The current value is
-- written in each frame before the widget reads it, as before.
local _cfg_bufs = {}
function CFGW.buf(key, value)
    local b = _cfg_bufs[key]
    if not b then b = {}; _cfg_bufs[key] = b end
    b[1] = value
    return b
end

-- Row callbacks that do more than set one cfg key, defined once.
function CFGW.on_show_limbus(v)
    cfg.show_limbus = v;
    vt.limbus_open[1] = v;
    if v then vt.limbus_first_draw = true; end
end
function CFGW.on_show_nm(v)
    cfg.show_nm = v;
    vt.cfg_show_nm[1] = v;
    if vt.nm_open then vt.nm_open[1] = v; end
    if v then vt.nm_first_draw = true; end
end
function CFGW.on_show_fishing(v)
    cfg.show_fishing = v;
    vt.fish_open[1]  = v;
    if v then vt.fish_first_draw = true; end
end
function CFGW.on_show_schedules(v)
    cfg.show_schedules = v;
    vt.sched_open[1] = v;
    if v then vt.sched_first_draw = true; end
end
function CFGW.on_show_dynasea(v)
    cfg.dynasea_open = v;
    vt.cfg_dynasea_open[1] = v;
end
function CFGW.on_show_renkei(v)
    cfg.renkei_open = v;
    vt.cfg_renkei_open[1] = v;
end

-- Title bar text; the ### part is the fixed window id, so a new version keeps
-- the saved position and size.
CFGW.title = string.format('%s - V%s - By %s###Codex_config', addon.name, addon.version, addon.author);

local CFG_LIVE_WARN = { 0.95, 0.80, 0.30, 1.0 }
local CFG_LIVE_OK   = { 0.50, 0.95, 0.55, 1.0 }
local CFG_LIVE_IDLE = { 0.60, 0.64, 0.72, 1.0 }

-- Sidebar tabs: names, label lines (split once), button ids, colors.
local CFG_TAB_NAMES = { 'World Time', 'Limbus', 'Sky\nTracker', 'Fishing', 'Schedules', 'DynaSea', 'Renkei', 'Auto\nLockStyle' };
local CFG_TAB_LINES, CFG_TAB_IDS = {}, {};
for i, nm in ipairs(CFG_TAB_NAMES) do
    local lines = {};
    for line in (nm .. '\n'):gmatch('([^\n]*)\n') do lines[#lines + 1] = line; end
    CFG_TAB_LINES[i] = lines;
    CFG_TAB_IDS[i] = '##cfgtab' .. i;
end
local CFG_TAB_BG_ON,  CFG_TAB_BG_OFF  = { 0.16, 0.18, 0.26, 1.0 }, { 0.09, 0.10, 0.14, 1.0 };
local CFG_TAB_TXT_ON, CFG_TAB_TXT_OFF = { 0.88, 0.92, 1.00, 1.00 }, { 0.55, 0.58, 0.72, 1.00 };

function CFGW.config_row_float(label, var, mn, mx, fmt, on_change)
    imgui.PushStyleColor(ImGuiCol_Text, _K[27]);
    imgui.Text(label);
    imgui.PopStyleColor(1);
    imgui.SameLine(CFGW.label_col, 0);
    imgui.SetNextItemWidth(CFGW.sliderW);
    if imgui.SliderFloat('##' .. label, var, mn, mx, fmt or '%.2f') then
        on_change(var[1]);
        settings.save();
    end
end

function CFGW.config_row_int(label, var, mn, mx, on_change)
    imgui.PushStyleColor(ImGuiCol_Text, _K[27]);
    imgui.Text(label);
    imgui.PopStyleColor(1);
    imgui.SameLine(CFGW.label_col, 0);
    imgui.SetNextItemWidth(CFGW.sliderW);
    if imgui.SliderInt('##' .. label, var, mn, mx) then
        on_change(var[1]);
        settings.save();
    end
end

function CFGW.config_checkbox(label, var, on_change)
    if imgui.Checkbox(label, var) then
        on_change(var[1]);
        settings.save();
    end
end

-- ---------------------------------------------------------
--  Tab-level helpers for the panel layout (see CONFIG UI KIT)
-- ---------------------------------------------------------

-- Scrollable pane for a tab's panels so the sidebar never moves.
-- Returns the panel width to pass to ui_section_begin.
function CFGW.pane_begin(id)
    local _, cy = imgui.GetCursorPos();
    imgui.PushStyleColor(ImGuiCol_ChildBg, _K[24]);
    imgui.BeginChild(id, { CFGW.win_w - CFGW.sidebar_w - 14, math.max(60, CFGW.win_h - cy) });
    return CFGW.win_w - CFGW.sidebar_w - 28 - UI_SHADOW;
end
function CFGW.pane_end()
    imgui.Dummy(_K[28]);   -- keep the last shadow inside the scroll area
    imgui.EndChild();
    imgui.PopStyleColor(1);
end

-- Scrollable child that hosts a module's own window body (DynaSea,
-- Renkei). Uses the module window's text/header/separator colors and
-- ImGui's normal item spacing so it looks the same as the window.
function CFGW.embed_begin(id)
    local _, cy = imgui.GetCursorPos();
    imgui.PushStyleColor(ImGuiCol_ChildBg,       _K[24]);
    imgui.PushStyleColor(ImGuiCol_Header,        _K[29]);
    imgui.PushStyleColor(ImGuiCol_HeaderHovered, _K[30]);
    imgui.PushStyleColor(ImGuiCol_Separator,     _K[31]);
    imgui.PushStyleColor(ImGuiCol_Text,          _K[32]);
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding, _K[33]);
    imgui.BeginChild(id, { CFGW.win_w - CFGW.sidebar_w - 14, math.max(60, CFGW.win_h - cy) });
    imgui.PopStyleVar(1);
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing, _K[34]);
end
function CFGW.embed_end()
    imgui.PopStyleVar(1);
    imgui.EndChild();
    imgui.PopStyleColor(5);
end

-- One-line notice above an embedded window when its module is off.
function CFGW.embed_disabled_note(flag, what)
    if cfg[flag] then
        imgui.PushStyleColor(ImGuiCol_Text, UI.warn);
        imgui.TextWrapped(what);
        imgui.PopStyleColor(1);
        imgui.Separator();
    end
end

-- First row of every tab: the module kill switch, in red.
function CFGW.disable_row(flag, help, on_change)
    ui_row('Disable Module', help, UI.warn);
    local v = CFGW.buf(flag, cfg[flag] or false);
    if imgui.Checkbox('##dis_' .. flag, v) then
        cfg[flag] = v[1];
        if on_change then on_change(v[1]); end
        settings.save();
    end
    if cfg[flag] then ui_side('everything below is paused', UI.warn); end
end

-- "Show the window" row; its slash command goes in the help text.
function CFGW.show_row(id, value, on_set, help)
    ui_row('Show the Window', help);
    local v = CFGW.buf(id, value and true or false);
    if imgui.Checkbox(id, v) then
        on_set(v[1]);
        settings.save();
    end
    ui_tip(help);
end

-- Checkbox that opens/closes a module's own window (used where the
-- window's contents also live in a config tab). Reads the live cfg value
-- each frame, so closing the window with its X unticks it.
function CFGW.window_button_row(id, is_open, on_set, help)
    ui_row('Individual Window', help);
    local v = CFGW.buf(id, is_open and true or false);
    if imgui.Checkbox(id, v) then
        on_set(v[1]);
        settings.save();
    end
    ui_tip(help);
end

function CFGW.lock_row(id, var, key)
    ui_row('Lock Its Position', 'Stops the window being dragged by accident.');
    ui_check(id, var, key);
end

function CFGW.hide_menu_row(id, var, key)
    ui_row('Hide In Game Menus', 'Hides the window while an in-game menu is open. Typing in chat does not count as a menu.');
    ui_check(id, var, key);
end

-- Sound File dropdown for an alert: every .wav in <addon>\sounds. Picking one
-- saves it (cfg[key]) and plays it once at the alert's volume. The folder is
-- read again each time a dropdown opens.
function CFGW.sound_file_row(id, key, vol_var, enabled)
    ui_row('Sound File', 'Which sound plays. Picking one plays it once. To add your own, put a .wav file in the addon\'s sounds folder and open this list again.');
    if not enabled then imgui.BeginDisabled(); end
    local list = WorldTime.sound_list();
    local cur  = cfg[key];
    imgui.SetNextItemWidth(UI_SLIDER_W);
    if imgui.BeginCombo('##' .. id .. '_file', list.name[cur] or tostring(cur or '')) then
        if CFGW.sound_open ~= key then
            CFGW.sound_open = key;
            list = WorldTime.sound_list(true);
        end
        for i, f in ipairs(list.files) do
            local is_sel = (f == cur);
            if imgui.Selectable(list.labels[i], is_sel) then
                cfg[key] = f;
                settings.save();
                WorldTime.play_sound_file(f, vol_var[1]);
            end
            if is_sel then imgui.SetItemDefaultFocus(); end
        end
        imgui.EndCombo();
    elseif CFGW.sound_open == key then
        CFGW.sound_open = nil;
    end
    if not enabled then imgui.EndDisabled(); end
    if not list.name[cur] then ui_side('file not found', UI.warn); end
end

-- Background color row plus a "Copy To All" row that reaches every other
-- module window. AutoLockStyle's status window has no color row of its own.
local CFGW_BG_TARGETS = {
    wt      = { name = 'World Time', prefix = 'bg_color_',         var = 'cfg_bg_color' },
    fish    = { name = 'Fishing',    prefix = 'fish_bg_color_',    var = 'cfg_fish_bg_color' },
    limbus  = { name = 'Limbus',     prefix = 'limbus_bg_color_',  var = 'cfg_limbus_bg_color' },
    sched   = { name = 'Schedules',  prefix = 'sched_bg_color_',   var = 'cfg_sched_bg_color' },
    nm      = { name = 'Sky Tracker', prefix = 'nm_bg_color_',      var = 'cfg_nm_bg_color' },
    dynasea = { name = 'DynaSea',    prefix = 'dynasea_bg_color_', var = 'cfg_dynasea_bg_color' },
    renkei  = { name = 'Renkei',     prefix = 'renkei_bg_color_',  var = 'cfg_renkei_bg_color' },
    als     = { name = 'AutoLockStyle', prefix = 'als_bg_color_' },
};
local CFGW_BG_ORDER = { 'wt', 'limbus', 'nm', 'fish', 'sched', 'dynasea', 'renkei', 'als' };
for key, src in pairs(CFGW_BG_TARGETS) do
    local names = {};
    for _, t in ipairs(CFGW_BG_ORDER) do
        if t ~= key then names[#names + 1] = CFGW_BG_TARGETS[t].name; end
    end
    src.copy_tip = 'Gives every other Codex window this same background: ' .. table.concat(names, ', ') .. '.';
end
local CFGW_RGBA = { 'r', 'g', 'b', 'a' };
function CFGW.bg_rows(key, fallback)
    local src = CFGW_BG_TARGETS[key];
    local var = vt[src.var];
    local p   = src.prefix;
    ui_row('Background', 'Window background color; A is opacity. Click the swatch for a picker, or right-click it to reset. Saved when you finish editing.');
    imgui.SetNextItemWidth(math.min(imgui.GetContentRegionAvail(), UI_SLIDER_W + 60));
    if imgui.ColorEdit4('##bg_' .. key, var, ImGuiColorEditFlags_AlphaBar) then
        for i, c in ipairs(CFGW_RGBA) do cfg[p .. c] = var[i]; end
        if not imgui.IsItemDeactivatedAfterEdit then settings.save(); end
    end
    if imgui.IsItemDeactivatedAfterEdit and imgui.IsItemDeactivatedAfterEdit() then settings.save(); end
    if imgui.BeginPopupContextItem('##bg_ctx_' .. key) then
        if imgui.MenuItem('Reset To Default') then
            for i, c in ipairs(CFGW_RGBA) do
                local dv = default_config[p .. c];
                if dv == nil and fallback then dv = fallback[i]; end
                if dv ~= nil then cfg[p .. c] = dv; var[i] = dv; end
            end
            settings.save();
        end
        imgui.EndPopup();
    end

    ui_row('', nil);
    if ui_button('Copy To All##bgcopy_' .. key) then
        for _, t in ipairs(CFGW_BG_ORDER) do
            if t ~= key then
                local tt = CFGW_BG_TARGETS[t];
                local tv = tt.var and vt[tt.var];
                for i, c in ipairs(CFGW_RGBA) do
                    cfg[tt.prefix .. c] = cfg[p .. c];
                    if tv then tv[i] = cfg[p .. c]; end
                end
            end
        end
        settings.save();
    end
    ui_tip(src.copy_tip);
end

local function render_config()
    if not vt.config_open[1] then return; end

    imgui.SetNextWindowSize(_K[4], ImGuiCond_FirstUseEver);

    -- The DynaSea and Renkei window tabs need more room than the settings
    -- panels, so the config window is widened (never narrowed) while one
    -- of them is showing.
    do
        local need = nil;
        if vt.cfg_tab == 6 and _ui_tab_sel['##dynasea_cfg_tabs'] == 'DynaSea' then need = 500; end
        if vt.cfg_tab == 7 and _ui_tab_sel['##renkei_cfg_tabs'] == 'Renkei' then need = 600; end
        if need and imgui.SetNextWindowSizeConstraints then
            imgui.SetNextWindowSizeConstraints({ 110 + 14 + need + 30, 300 }, _K[5]);
        end
    end

    imgui.PushStyleColor(ImGuiCol_WindowBg,         _K[6]);
    imgui.PushStyleColor(ImGuiCol_TitleBg,           _K[7]);
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,     _K[7]);
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed,  _K[7]);
    imgui.PushStyleColor(ImGuiCol_Border,            _K[8]);
    imgui.PushStyleColor(ImGuiCol_SliderGrab,        _K[9]);
    imgui.PushStyleColor(ImGuiCol_SliderGrabActive,  _K[10]);
    imgui.PushStyleColor(ImGuiCol_FrameBg,           _K[11]);
    imgui.PushStyleColor(ImGuiCol_FrameBgHovered,    _K[12]);
    imgui.PushStyleColor(ImGuiCol_CheckMark,         _K[13]);
    -- Button colors (also style the X close button's hover circle).
    -- Per-button overrides further down in this file (sidebar tabs,
    -- Reset/Copy/Clear) take precedence; only the X falls through to these.
    imgui.PushStyleColor(ImGuiCol_Button,            _K[14]);
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,     _K[15]);
    imgui.PushStyleColor(ImGuiCol_ButtonActive,      _K[16]);
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding, 6.0);
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,  _K[17]);
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,    _K[18]);
    imgui.PushStyleVar(ImGuiStyleVar_FrameRounding,  4.0);

    if imgui.Begin(CFGW.title, vt.config_open, 0) then

        local win_w, win_h = imgui.GetWindowSize();
        local title_h      = imgui.GetFrameHeight() + 2;
        local sidebar_w    = 110;
        local tab_names    = CFG_TAB_NAMES;
        local tab_h        = 46;
        local tab_w        = sidebar_w - 10;

        ------------------------------------------------------------
        -- SIDEBAR: dark background + divider drawn behind everything
        ------------------------------------------------------------
        local dl = imgui.GetWindowDrawList();
        local wx, wy = imgui.GetWindowPos();
        dl:AddRectFilled(
            { wx, wy },
            { wx + sidebar_w, wy + win_h },
            imgui.GetColorU32(_K[19]), 0
        );
        dl:AddLine(
            { wx + sidebar_w, wy },
            { wx + sidebar_w, wy + win_h },
            imgui.GetColorU32(_K[20]), 1.0
        );

        ------------------------------------------------------------
        -- SIDEBAR CHILD: scrollable tab list (like XIUI)
        ------------------------------------------------------------
        imgui.SetCursorPos({ 5, title_h + 6 });

        -- Style the child region to be transparent (inherits sidebar bg)
        imgui.PushStyleColor(ImGuiCol_ChildBg, _K[21]);
        imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing, _K[22]);
        imgui.BeginChild('##sidebar_tabs', { tab_w, win_h - title_h - 12 });

        local sdl = imgui.GetWindowDrawList();

        for i = 1, #tab_names do
            local active = (vt.cfg_tab == i);
            local bx, by = imgui.GetCursorScreenPos();

            -- Tab background rect
            sdl:AddRectFilled(
                { bx, by }, { bx + tab_w, by + tab_h },
                imgui.GetColorU32(active and CFG_TAB_BG_ON or CFG_TAB_BG_OFF), 4.0
            );
            -- Active accent bar
            if active then
                sdl:AddRectFilled(
                    { bx, by + 6 }, { bx + 3, by + tab_h - 6 },
                    imgui.GetColorU32(_K[23]), 2.0
                );
            end

            -- Clickable invisible button
            imgui.PushStyleColor(ImGuiCol_Button,        _K[24]);
            imgui.PushStyleColor(ImGuiCol_ButtonHovered, _K[25]);
            imgui.PushStyleColor(ImGuiCol_ButtonActive,  _K[26]);
            if imgui.Button(CFG_TAB_IDS[i], { tab_w, tab_h }) then
                vt.cfg_tab = i;
            end
            imgui.PopStyleColor(3);

            -- Centered label text (multi-line via \n)
            local lines = CFG_TAB_LINES[i];
            local lh      = imgui.GetTextLineHeight();
            local total_h = lh * #lines + math.max(0, (#lines - 1) * 3);
            local ly      = by + (tab_h - total_h) * 0.5;
            for _, ltext in ipairs(lines) do
                local lw, _ = imgui.CalcTextSize(ltext);
                local lx    = bx + (tab_w - lw) * 0.5;
                local tc    = active and CFG_TAB_TXT_ON or CFG_TAB_TXT_OFF;
                sdl:AddText({ lx, ly }, imgui.GetColorU32(tc), ltext);
                ly = ly + lh + 3;
            end
        end

        imgui.EndChild();
        imgui.PopStyleVar(1);
        imgui.PopStyleColor(1);

        ------------------------------------------------------------
        -- CONTENT PANEL
        ------------------------------------------------------------
        imgui.SetCursorPos({ sidebar_w + 14, title_h + 10 });
        imgui.BeginGroup();

        local content_w = win_w - sidebar_w - 28;
        local label_col = imgui.CalcTextSize('Moon Icon Scale') + 28;
        local sliderW   = content_w - label_col - 10;

        CFGW.win_w, CFGW.win_h, CFGW.sidebar_w = win_w, win_h, sidebar_w;
        CFGW.label_col, CFGW.sliderW = label_col, sliderW;
        local config_row_float, config_row_int, config_checkbox, pane_begin, pane_end, embed_begin, embed_end, embed_disabled_note, disable_row, show_row, window_button_row, lock_row, hide_menu_row, bg_rows
            = CFGW.config_row_float, CFGW.config_row_int, CFGW.config_checkbox, CFGW.pane_begin, CFGW.pane_end, CFGW.embed_begin, CFGW.embed_end, CFGW.embed_disabled_note, CFGW.disable_row, CFGW.show_row, CFGW.window_button_row, CFGW.lock_row, CFGW.hide_menu_row, CFGW.bg_rows;


        -- =========================================================
        --  TAB 1 : WORLD TIME
        -- =========================================================
        if vt.cfg_tab == 1 then

            -- Scrollable pane so the panels never push the sidebar around.
            imgui.PushStyleColor(ImGuiCol_ChildBg, _K[24]);
            imgui.BeginChild('##wt_cfg_scroll', { win_w - sidebar_w - 14, win_h - title_h - 10 });
            local pw = win_w - sidebar_w - 28 - UI_SHADOW;   -- panel width, leaves room for shadow + scrollbar

            -- ---------------------------------------------------------
            --  Window
            -- ---------------------------------------------------------
            ui_section_begin('wt_window', 'Window', pw);
            if ui_rows_begin('##wt_rows_window') then
                ui_row('Disable Module', 'Turns World Time off completely: no window, no weather or day alerts, and no position lookups. Zone bookkeeping still runs so it comes back cleanly.', UI.warn);
                local wt_dis_var = CFGW.buf('wt_dis', cfg.worldtime_disabled or false);
                if imgui.Checkbox('##wt_disabled', wt_dis_var) then
                    cfg.worldtime_disabled = wt_dis_var[1];
                    settings.save();
                end
                if cfg.worldtime_disabled then ui_side('everything below is paused', UI.warn); end

                ui_row('Show the Window', 'The World Time window. Also /world.');
                local show_wt_var = CFGW.buf('wt_show', vt.is_open[1]);
                if imgui.Checkbox('##wt_show', show_wt_var) then
                    vt.is_open[1] = show_wt_var[1];
                    cfg.show_world_time = vt.is_open[1];
                    settings.save();
                end
                ui_tip(UI.row_help);

                ui_row('Lock Its Position', 'Stops the window being dragged by accident.');
                ui_check('##wt_lock', vt.cfg_lock_ui, 'lock_ui');

                ui_row('Hide In Game Menus', 'Hides the window while an in-game menu is open. Typing in chat does not count as a menu.');
                ui_check('##wt_hidemenu', vt.cfg_hide_on_menu, 'hide_on_menu');

                if cfg.hide_on_menu then imgui.BeginDisabled(); end
                ui_row('Hide When Chat Expanded Only', 'Hides the window while the chat log is expanded, and in no other menu.');
                ui_check('##wt_hidechat', vt.cfg_hide_on_chat_expanded, 'hide_on_chat_expanded');
                if cfg.hide_on_menu then
                    imgui.EndDisabled();
                    ui_side('Hide In Game Menus covers it');
                end

                imgui.EndTable();
            end
            ui_section_end();

            -- ---------------------------------------------------------
            --  Rows
            -- ---------------------------------------------------------
            ui_section_begin('wt_rows', 'Rows', pw);
            if ui_rows_begin('##wt_rows_rows') then
                ui_row("Vana'diel Day", "The day name and Vana'diel time. Icon adds the day's element icon in front.");
                ui_check('##wt_day', vt.cfg_show_vana_day, 'show_vana_day');
                imgui.SameLine(0, 14);
                if not cfg.show_vana_day then imgui.BeginDisabled(); end
                ui_check('Icon##wt_dayicon', vt.cfg_show_day_icon, 'show_day_icon');
                if not cfg.show_vana_day then imgui.EndDisabled(); end

                ui_row('Map Position', 'Your map grid square, like (F-5), at the far right of the day row. The game is asked again each time you move a few yalms, and once after each zone.');
                if not cfg.show_vana_day then imgui.BeginDisabled(); end
                ui_check('##wt_pos', vt.cfg_show_position, 'show_position');
                if not cfg.show_vana_day then imgui.EndDisabled(); end
                if not cfg.show_vana_day then
                    ui_side("needs the Vana'diel day row");
                elseif cfg.show_position then
                    local ok, state, text = pcall(WorldTime.position_status);
                    if not ok then state = 'unknown'; end
                    if state == 'ok' then
                        ui_side('(' .. text .. ')', UI.value);
                    elseif state == 'na' then
                        ui_side('N/A: no map here');
                    elseif not vt.is_open[1] then
                        ui_side('updates while the window is open');
                    elseif state == 'asking' then
                        ui_side('checking...');
                    else
                        ui_side('not known yet');
                    end
                end

                ui_row('Earth Time', 'Your local clock.');
                ui_check('##wt_earth', vt.cfg_show_earth_time, 'show_earth_time');

                ui_row('Weather', "The current zone's weather.");
                ui_check('##wt_weather', vt.cfg_show_weather, 'show_weather');

                ui_row('Moon Phase', 'The moon phase and percentage. Icon adds the phase icon in front.');
                ui_check('##wt_moon', vt.cfg_show_moon, 'show_moon');
                imgui.SameLine(0, 14);
                if not cfg.show_moon then imgui.BeginDisabled(); end
                ui_check('Icon##wt_moonicon', vt.cfg_show_moon_icon, 'show_moon_icon');
                if not cfg.show_moon then imgui.EndDisabled(); end

                ui_row('Day Strip', "The row of all eight day icons under the times, with today's lit.");
                ui_check('##wt_strip', vt.cfg_show_strip, 'show_strip');
                imgui.EndTable();
            end
            ui_section_end();

            -- ---------------------------------------------------------
            --  Look
            -- ---------------------------------------------------------
            ui_section_begin('wt_look', 'Look', pw);
            if ui_rows_begin('##wt_rows_look') then
                ui_row('Text Size', 'Size of the text in the window. Saved when you let go of the slider.');
                ui_slider('float', '##wt_font', vt.cfg_font_scale, 0.5, 2.0, '%.2fx', default_config.font_scale,
                    'font_scale');

                local day_icon_on = cfg.show_vana_day and cfg.show_day_icon;
                ui_row('Day Icon Size', "Size of the day icon, relative to the text. Saved when you let go of the slider.");
                if not day_icon_on then imgui.BeginDisabled(); end
                ui_slider('float', '##wt_dayicon_sz', vt.cfg_icon_scale, 0.5, 3.0, '%.2fx', default_config.icon_scale,
                    'icon_scale');
                if not day_icon_on then imgui.EndDisabled(); end
                if not day_icon_on then ui_side('day icon is off'); end

                local moon_icon_on = cfg.show_moon and cfg.show_moon_icon;
                ui_row('Moon Icon Size', 'Size of the moon icon, relative to the text. Saved when you let go of the slider.');
                if not moon_icon_on then imgui.BeginDisabled(); end
                ui_slider('float', '##wt_moonicon_sz', vt.cfg_moon_icon_scale, 0.5, 3.0, '%.2fx', default_config.moon_icon_scale,
                    'moon_icon_scale');
                if not moon_icon_on then imgui.EndDisabled(); end
                if not moon_icon_on then ui_side('moon icon is off'); end

                ui_row('Strip Icon Size', 'Size of each icon in the day strip, in pixels. Saved when you let go of the slider.');
                if not cfg.show_strip then imgui.BeginDisabled(); end
                ui_slider('int', '##wt_strip_sz', vt.cfg_strip_icon_size, 10, 100, '%d px', default_config.strip_icon_size,
                    'strip_icon_size');
                if not cfg.show_strip then imgui.EndDisabled(); end
                if not cfg.show_strip then ui_side('day strip is off'); end

                bg_rows('wt');
                imgui.EndTable();
            end
            ui_section_end();

            -- ---------------------------------------------------------
            --  Weather alert / Day change alert (same shape)
            -- ---------------------------------------------------------
            local function alert_section(id, title, what, banner_var, set_banner, sound_var, set_sound,
                                         vol_var, set_vol, file_key, test_fn)
                ui_section_begin(id, title, pw);
                if ui_rows_begin('##' .. id .. '_rows') then
                    ui_row('Banner', 'A center-screen banner when ' .. what .. ', fading after a few seconds.');
                    ui_check('##' .. id .. '_banner', banner_var, set_banner);

                    ui_row('Sound', 'Plays a sound when ' .. what .. '. Set its level with Volume.');
                    ui_check('##' .. id .. '_sound', sound_var, set_sound);

                    local sound_on = sound_var[1];
                    CFGW.sound_file_row(id, file_key, vol_var, sound_on);

                    ui_row('Volume', 'How loud the sound is; 0 mutes. Only this sound changes, never the game volume. Saved when you let go of the slider.');
                    if not sound_on then imgui.BeginDisabled(); end
                    ui_slider('int', '##' .. id .. '_vol', vol_var, 0, 100, '%d%%', nil, set_vol);
                    imgui.SameLine(0, 6);
                    if ui_button('Test##' .. id .. '_test') then
                        pcall(test_fn);
                    end
                    ui_tip('Shows the banner and plays the sound at this volume.');
                    if not sound_on then imgui.EndDisabled(); end
                    if not sound_on then ui_side('sound is off'); end
                    imgui.EndTable();
                end
                ui_section_end();
            end

            alert_section('wt_walert', 'Weather Alert', 'the zone weather changes',
                vt.cfg_show_weather_change,   'show_weather_change',
                vt.cfg_weather_sound_enabled, 'weather_sound_enabled',
                vt.cfg_weather_sound_volume,  'weather_sound_volume',
                'weather_sound_file', WorldTime.test_popup);

            alert_section('wt_dalert', 'Day Change Alert', "the Vana'diel day changes",
                vt.cfg_show_day_change,   'show_day_change',
                vt.cfg_day_sound_enabled, 'day_sound_enabled',
                vt.cfg_day_sound_volume,  'day_sound_volume',
                'day_sound_file', WorldTime.test_day_popup);

            alert_section('wt_lalert', 'Lightsday Warning', 'Lightsday has one real minute left',
                vt.cfg_light_warn_banner, 'light_warn_banner',
                vt.cfg_light_warn_sound,  'light_warn_sound',
                vt.cfg_light_warn_volume, 'light_warn_volume',
                'light_warn_file', WorldTime.test_light_warning);

            -- ---------------------------------------------------------
            --  Defaults
            -- ---------------------------------------------------------
            ui_section_begin('wt_defaults', 'Defaults', pw);
            if ui_rows_begin('##wt_rows_defaults') then
                ui_row('All Settings', 'Puts every World Time option back to its default, including the window position and background.');
                if ui_button('Reset##wt_reset_all') then
                    cfg.font_scale      = default_config.font_scale;
                    cfg.icon_scale      = default_config.icon_scale;
                    cfg.moon_icon_scale = default_config.moon_icon_scale;
                    cfg.strip_icon_size = default_config.strip_icon_size;
                    cfg.show_vana_day   = default_config.show_vana_day;
                    cfg.show_day_icon   = default_config.show_day_icon;
                    cfg.show_earth_time = default_config.show_earth_time;
                    cfg.show_moon       = default_config.show_moon;
                    cfg.show_moon_icon  = default_config.show_moon_icon;
                    cfg.show_weather    = default_config.show_weather;
                    cfg.show_weather_change = default_config.show_weather_change;
                    cfg.weather_sound_enabled = default_config.weather_sound_enabled;
                    cfg.weather_sound_volume = default_config.weather_sound_volume;
                    cfg.weather_sound_file = default_config.weather_sound_file;
                    cfg.show_day_change = default_config.show_day_change;
                    cfg.day_sound_enabled = default_config.day_sound_enabled;
                    cfg.day_sound_volume = default_config.day_sound_volume;
                    cfg.day_sound_file = default_config.day_sound_file;
                    cfg.light_warn_banner = default_config.light_warn_banner;
                    cfg.light_warn_sound  = default_config.light_warn_sound;
                    cfg.light_warn_volume = default_config.light_warn_volume;
                    cfg.light_warn_file = default_config.light_warn_file;
                    cfg.show_strip      = default_config.show_strip;
                    cfg.show_position   = default_config.show_position;
                    cfg.hide_on_menu    = default_config.hide_on_menu;
                    cfg.hide_on_chat_expanded = default_config.hide_on_chat_expanded;
                    cfg.lock_ui         = default_config.lock_ui;
                    cfg.win_x           = default_config.win_x;
                    cfg.win_y           = default_config.win_y;
                    cfg.bg_color_r      = default_config.bg_color_r;
                    cfg.bg_color_g      = default_config.bg_color_g;
                    cfg.bg_color_b      = default_config.bg_color_b;
                    cfg.bg_color_a      = default_config.bg_color_a;
                    vt.cfg_font_scale[1]      = cfg.font_scale;
                    vt.cfg_icon_scale[1]      = cfg.icon_scale;
                    vt.cfg_moon_icon_scale[1] = cfg.moon_icon_scale;
                    vt.cfg_strip_icon_size[1] = cfg.strip_icon_size;
                    vt.cfg_show_vana_day[1]   = cfg.show_vana_day;
                    vt.cfg_show_day_icon[1]   = cfg.show_day_icon;
                    vt.cfg_show_earth_time[1] = cfg.show_earth_time;
                    vt.cfg_show_moon[1]       = cfg.show_moon;
                    vt.cfg_show_moon_icon[1]  = cfg.show_moon_icon;
                    vt.cfg_show_weather[1]    = cfg.show_weather;
                    vt.cfg_show_weather_change[1] = cfg.show_weather_change;
                    vt.cfg_weather_sound_enabled[1] = cfg.weather_sound_enabled;
                    vt.cfg_weather_sound_volume[1] = cfg.weather_sound_volume;
                    vt.cfg_show_day_change[1] = cfg.show_day_change;
                    vt.cfg_day_sound_enabled[1] = cfg.day_sound_enabled;
                    vt.cfg_day_sound_volume[1] = cfg.day_sound_volume;
                    vt.cfg_light_warn_banner[1] = cfg.light_warn_banner;
                    vt.cfg_light_warn_sound[1]  = cfg.light_warn_sound;
                    vt.cfg_light_warn_volume[1] = cfg.light_warn_volume;
                                    vt.cfg_show_strip[1]      = cfg.show_strip;
                    vt.cfg_show_position[1]   = cfg.show_position;
                    vt.cfg_hide_on_menu[1]    = cfg.hide_on_menu;
                    vt.cfg_hide_on_chat_expanded[1] = cfg.hide_on_chat_expanded;
                    vt.cfg_lock_ui[1]         = cfg.lock_ui;
                    vt.cfg_bg_color[1]        = cfg.bg_color_r;
                    vt.cfg_bg_color[2]        = cfg.bg_color_g;
                    vt.cfg_bg_color[3]        = cfg.bg_color_b;
                    vt.cfg_bg_color[4]        = cfg.bg_color_a;
                    settings.save();
                end
                ui_tip(UI.row_help);
                imgui.EndTable();
            end
            ui_section_end();

            imgui.Dummy(_K[28]);   -- keep the last shadow inside the scroll area
            imgui.EndChild();
            imgui.PopStyleColor(1);

        -- =========================================================
        --  TAB 2 : LIMBUS
        -- =========================================================
        elseif vt.cfg_tab == 2 then

          -- Nested tab bar: Settings (panels), Payout and Checklist
          -- (drawn by Limbus.lua).
          if ui_tab_bar_begin('##limbus_cfg_tabs') then
          if ui_tab_item('##limbus_cfg_tabs', 'Settings') then
            local pw = pane_begin('##limbus_cfg_scroll');

            ui_section_begin('limbus_window', 'Window', pw);
            if ui_rows_begin('##limbus_rows_window') then
                disable_row('limbus_disabled', 'Turns Limbus off completely: no window, no timers, no roll capture and no trade auto-pay. Zone bookkeeping still runs so it comes back cleanly.');
                show_row('##limbus_show', cfg.show_limbus, CFGW.on_show_limbus, 'The Limbus timer window. Also /limbus.');
                lock_row('##limbus_lock', vt.cfg_limbus_lock_ui, 'limbus_lock_ui');
                hide_menu_row('##limbus_hidemenu', vt.cfg_limbus_hide_on_menu, 'limbus_hide_on_menu');
                ui_row('Show Only In Zone', 'Only shows the window while you are inside Limbus.');
                local oz = CFGW.buf('limbus_oz', cfg.limbus_only_in_zone);
                ui_check('##limbus_onlyzone', oz, 'limbus_only_in_zone');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('limbus_rows', 'Zone', pw);
            if ui_rows_begin('##limbus_rows_rows') then
                ui_row('Limbus Timer', 'Time left in the zone, read from the chat messages when you enter and when time is extended.');
                local lt = CFGW.buf('limbus_lt', cfg.show_limbus_timer);
                ui_check('##limbus_lt', lt, 'show_limbus_timer');
                ui_row('Pod Timer', 'A five minute countdown started by the Pod Ejection message.');
                local pt = CFGW.buf('limbus_pt', cfg.show_pod_timer);
                ui_check('##limbus_pt', pt, 'show_pod_timer');
                ui_row('Vortex Msg', 'Shows a banner in the middle of the screen when the chat says "A vortex materializes". No sound.');
                local vx = CFGW.buf('limbus_vx', cfg.limbus_vortex_msg ~= false);
                ui_check('##limbus_vortex', vx, 'limbus_vortex_msg');
                imgui.SameLine(0, 10);
                if ui_button('Test##limbus_vortex_test') then Limbus.test_vortex_popup(); end
                ui_tip('Shows the vortex banner now (works even when Vortex Msg is off).');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('limbus_look', 'Look', pw);
            if ui_rows_begin('##limbus_rows_look') then
                ui_row('Text Size', 'Size of the text in the window. Saved when you let go of the slider.');
                ui_slider('float', '##limbus_font', vt.cfg_limbus_font_scale, 0.5, 2.0, '%.2fx', default_config.limbus_font_scale,
                    'limbus_font_scale');
                bg_rows('limbus');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('limbus_timers', 'Timers', pw);
            if ui_rows_begin('##limbus_rows_timers') then
                ui_row('Clear', 'Stops a timer early. All also resets the zone state, as leaving Limbus does.');
                if ui_button('Timer##limbus_clr_timer') then Limbus.clear_zone_timer(); end
                ui_tip('Clears the zone timer.');
                imgui.SameLine(0, 6);
                if ui_button('Pods##limbus_clr_pods') then Limbus.clear_pod_timer(); end
                ui_tip('Clears the pod timer.');
                imgui.SameLine(0, 6);
                if ui_button('All##limbus_clr_all') then Limbus.zone_reset(); end
                ui_tip('Clears both timers and the zone state.');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('limbus_defaults', 'Defaults', pw);
            if ui_rows_begin('##limbus_rows_defaults') then
                ui_row('All Settings', 'Puts the Limbus window options back to their defaults. Payout data is not touched.');
                if ui_button('Reset##limbus_reset_all') then
                    cfg.limbus_font_scale = default_config.limbus_font_scale;
                    cfg.limbus_lock_ui    = default_config.limbus_lock_ui;
                    cfg.limbus_hide_on_menu = default_config.limbus_hide_on_menu;
                    cfg.limbus_bg_color_r = default_config.limbus_bg_color_r;
                    cfg.limbus_bg_color_g = default_config.limbus_bg_color_g;
                    cfg.limbus_bg_color_b = default_config.limbus_bg_color_b;
                    cfg.limbus_bg_color_a = default_config.limbus_bg_color_a;
                    vt.cfg_limbus_font_scale[1] = cfg.limbus_font_scale;
                    vt.cfg_limbus_lock_ui[1]    = cfg.limbus_lock_ui;
                    vt.cfg_limbus_hide_on_menu[1] = cfg.limbus_hide_on_menu;
                    vt.cfg_limbus_bg_color[1]   = cfg.limbus_bg_color_r;
                    vt.cfg_limbus_bg_color[2]   = cfg.limbus_bg_color_g;
                    vt.cfg_limbus_bg_color[3]   = cfg.limbus_bg_color_b;
                    vt.cfg_limbus_bg_color[4]   = cfg.limbus_bg_color_a;
                    settings.save();
                end
                ui_tip(UI.row_help);
                imgui.EndTable();
            end
            ui_section_end();

            pane_end();
          imgui.EndTabItem();
          end -- BeginTabItem('Settings')

          -- ------- Payout sub-tab: manual 18-row table -------
          if ui_tab_item('##limbus_cfg_tabs', 'Payout') then
              imgui.PushStyleColor(ImGuiCol_Text, _K[27]);
              imgui.Text('Limbus Payout');
              imgui.PopStyleColor(1);
              imgui.Separator();
              Limbus.render_payout();
              imgui.EndTabItem();
          end -- BeginTabItem('Payout')

          -- ------- Checklist sub-tab: consolidated pay list -------
          if ui_tab_item('##limbus_cfg_tabs', 'Checklist') then
              imgui.PushStyleColor(ImGuiCol_Text, _K[27]);
              imgui.Text('Limbus Payout Checklist');
              imgui.PopStyleColor(1);
              imgui.Separator();
              Limbus.render_checklist();
              imgui.EndTabItem();
          end -- BeginTabItem('Checklist')

          -- ------- Areas sub-tab: entry chips / chip rewards -------
          if ui_tab_item('##limbus_cfg_tabs', 'Areas') then
              local pw = pane_begin('##limbus_areas_scroll');
              if Limbus.render_areas then Limbus.render_areas(pw); end
              pane_end();
              imgui.EndTabItem();
          end -- BeginTabItem('Areas')

          ui_tab_bar_end();
          end -- ui_tab_bar_begin('##limbus_cfg_tabs')

        -- =========================================================
        --  TAB 3 : SKY TRACKER
        -- =========================================================
        elseif vt.cfg_tab == 3 then
            local pw = pane_begin('##nm_cfg_scroll');

            ui_section_begin('nm_window', 'Window', pw);
            if ui_rows_begin('##nm_rows_window') then
                disable_row('nm_disabled', 'Turns Sky Tracker off completely: no window, no kill tracking and no uploads. Zone bookkeeping still runs so it comes back cleanly.');
                show_row('##nm_show', cfg.show_nm, CFGW.on_show_nm, 'The Sky Tracker window. Also /sky.');
                lock_row('##nm_lock', vt.cfg_nm_lock_ui, 'nm_lock_ui');
                hide_menu_row('##nm_hidemenu', vt.cfg_nm_hide_on_menu, 'nm_hide_on_menu');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('nm_look', 'Look', pw);
            if ui_rows_begin('##nm_rows_look') then
                ui_row('Text Size', 'Size of the text in the window. Saved when you let go of the slider.');
                ui_slider('float', '##nm_font', vt.cfg_nm_font_scale, 0.5, 2.0, '%.2fx', default_config.nm_font_scale,
                    'nm_font_scale');
                bg_rows('nm');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('nm_remote', 'Remote Sync', pw);
            if ui_rows_begin('##nm_rows_remote') then
                ui_row('Upload Kills', 'Opt-in. Sends the NM name and time of death to the server when you kill one, so the Discord bot can share it.');
                ui_check('##nm_remote_enabled', vt.cfg_nm_remote_enabled, 'nm_remote_enabled');
                ui_side('name and ToD only');

                local field_w = math.min(imgui.GetContentRegionAvail(), 280);
                ui_row('Server URL', 'Address of the bot server, for example https://example.com. Saved when you leave the box.');
                imgui.SetNextItemWidth(field_w);
                if imgui.InputText('##nm_remote_url', vt.cfg_nm_remote_url, 256) then
                    cfg.nm_remote_url = vt.cfg_nm_remote_url[1];
                    if not imgui.IsItemDeactivatedAfterEdit then settings.save(); end
                end
                if imgui.IsItemDeactivatedAfterEdit and imgui.IsItemDeactivatedAfterEdit() then settings.save(); end

                ui_row('API Key', 'The key the server gave you. Hidden as you type. Saved when you leave the box.');
                imgui.SetNextItemWidth(field_w);
                if imgui.InputText('##nm_remote_key', vt.cfg_nm_remote_key, 256, ImGuiInputTextFlags_Password) then
                    cfg.nm_remote_key = vt.cfg_nm_remote_key[1];
                    if not imgui.IsItemDeactivatedAfterEdit then settings.save(); end
                end
                if imgui.IsItemDeactivatedAfterEdit and imgui.IsItemDeactivatedAfterEdit() then settings.save(); end

                ui_row('', nil);
                if ui_button('Test Connection##nm_remote_test') then
                    if SkyTracker and SkyTracker.fetch_remote_tods then
                        SkyTracker.fetch_remote_tods();
                    end
                end
                ui_tip('Fetches the current ToDs from the server and reports the result here.');
                if SkyTracker and SkyTracker.sync_status
                   and (SkyTracker.sync_status.last_sync_msg or '') ~= '' then
                    ui_side(SkyTracker.sync_status.last_sync_msg);
                end
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('nm_manual', 'Manual ToD', pw);
            if ui_rows_begin('##nm_rows_manual') then
                if not vt.nm_manual_names then
                    vt.nm_manual_names = {};
                    for _, rec in ipairs(SkyTracker and SkyTracker.DB and SkyTracker.DB.LIST or {}) do
                        vt.nm_manual_names[#vt.nm_manual_names + 1] = rec.name;
                    end
                end
                local names   = vt.nm_manual_names;
                local sel_idx = vt.cfg_nm_manual_idx[1];   -- 0-based
                if sel_idx < 0 or sel_idx >= #names then sel_idx = 0; end
                local current_name = names[sel_idx + 1] or '(none)';

                ui_row('Monster', 'The NM to record a kill for. Useful for kills the chat parser missed.');
                imgui.SetNextItemWidth(UI_SLIDER_W);
                if imgui.BeginCombo('##nm_manual_pick', current_name) then
                    for i, name in ipairs(names) do
                        local is_sel = (i - 1 == sel_idx);
                        if imgui.Selectable(name, is_sel) then vt.cfg_nm_manual_idx[1] = i - 1; end
                        if is_sel then imgui.SetItemDefaultFocus(); end
                    end
                    imgui.EndCombo();
                end

                ui_row('Time of Death', 'Your local clock time, HH:MM or HH:MM:SS. A time more than an hour ahead of now is taken as yesterday.');
                imgui.SetNextItemWidth(90);
                imgui.InputText('##nm_manual_time', vt.cfg_nm_manual_time, 16);
                imgui.SameLine(0, 6);
                local add_clicked = ui_button('Add##nm_manual_add');
                ui_tip('Records the kill with this time.');

                if not vt.nm_manual_msg then vt.nm_manual_msg = ''; end
                if add_clicked then
                    local nm_name  = names[vt.cfg_nm_manual_idx[1] + 1];
                    local time_str = (vt.cfg_nm_manual_time[1] or ''):gsub('^%s+', ''):gsub('%s+$', '');
                    if not nm_name or nm_name == '' then
                        vt.nm_manual_msg = 'Pick an NM from the list.';
                    elseif time_str == '' then
                        vt.nm_manual_msg = 'Enter a time (HH:MM or HH:MM:SS).';
                    else
                        local h, m, s = time_str:match('^(%d+):(%d+):(%d+)$');
                        if not h then h, m = time_str:match('^(%d+):(%d+)$'); s = '0'; end
                        h, m, s = tonumber(h), tonumber(m), tonumber(s);
                        if not (h and m and s) or h < 0 or h > 23
                           or m < 0 or m > 59 or s < 0 or s > 59 then
                            vt.nm_manual_msg = 'Invalid time format. Use HH:MM or HH:MM:SS.';
                        else
                            -- Today's date at that wall-clock time; more than an
                            -- hour in the future means it was late last night.
                            local today = os.date('*t');
                            today.hour = h; today.min = m; today.sec = s;
                            local tod = os.time(today);
                            if tod > os.time() + 3600 then tod = tod - 86400; end
                            cfg.nm_tods = cfg.nm_tods or {};
                            cfg.nm_tods[nm_name] = tod;
                            settings.save();
                            vt.nm_manual_msg = string.format('Set %s ToD to %s', nm_name, os.date('%H:%M:%S', tod));
                            vt.cfg_nm_manual_time[1] = '';
                        end
                    end
                end
                if vt.nm_manual_msg ~= '' then
                    ui_row('', nil);
                    imgui.AlignTextToFramePadding();
                    imgui.PushStyleColor(ImGuiCol_Text, UI.dim);
                    imgui.TextWrapped(vt.nm_manual_msg);
                    imgui.PopStyleColor(1);
                end
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('nm_data', 'Tracking Data', pw);
            if ui_rows_begin('##nm_rows_data') then
                ui_row('All ToDs', 'Forgets every recorded time of death. Cannot be undone.');
                if ui_button('Clear##nm_clear_tods') then
                    cfg.nm_tods = {};
                    settings.save();
                end
                ui_side('cannot be undone');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('nm_defaults', 'Defaults', pw);
            if ui_rows_begin('##nm_rows_defaults') then
                ui_row('All Settings', 'Puts the Sky Tracker options back to their defaults.');
                if ui_button('Reset##nm_reset_all') then
                    SkyTracker.reset_settings(default_config);
                    vt.cfg_nm_font_scale[1]    = cfg.nm_font_scale;
                    vt.cfg_nm_lock_ui[1]       = cfg.nm_lock_ui;
                    vt.cfg_nm_hide_on_menu[1]  = cfg.nm_hide_on_menu;
                    vt.cfg_nm_bg_color[1]      = cfg.nm_bg_color_r;
                    vt.cfg_nm_bg_color[2]      = cfg.nm_bg_color_g;
                    vt.cfg_nm_bg_color[3]      = cfg.nm_bg_color_b;
                    vt.cfg_nm_bg_color[4]      = cfg.nm_bg_color_a;
                    vt.cfg_show_nm[1]          = cfg.show_nm;
                end
                ui_tip(UI.row_help);
                imgui.EndTable();
            end
            ui_section_end();

            pane_end();

        -- =========================================================
        --  TAB 4 : FISHING
        -- =========================================================
        elseif vt.cfg_tab == 4 then
          if ui_tab_bar_begin('##fish_cfg_tabs') then
          if ui_tab_item('##fish_cfg_tabs', 'Settings') then
            local pw = pane_begin('##fish_cfg_scroll');

            ui_section_begin('fish_window', 'Window', pw);
            if ui_rows_begin('##fish_rows_window') then
                disable_row('fishing_disabled', 'Turns Fishing off completely: no window, no fishing bar and no skill tracking. Zone bookkeeping still runs so it comes back cleanly.');
                show_row('##fish_show', cfg.show_fishing, CFGW.on_show_fishing, 'The Fishing info window. Also /fsh.');
                lock_row('##fish_lock', vt.cfg_fish_lock_ui, 'fish_lock_ui');
                hide_menu_row('##fish_hidemenu', vt.cfg_fish_hide_on_menu, 'fish_hide_on_menu');

                ui_row('Hide After Moving', 'Shows the window when you cast and hides it once you walk away from your fishing spot (about 2 yalms). It comes back on your next cast. While this is on, the idle options below are not used.');
                ui_check('##fish_hidemove', vt.cfg_fish_hide_on_move, 'fish_hide_on_move');

                -- Hide after moving replaces the idle timer, so grey both idle rows out.
                local move_on = cfg.fish_hide_on_move == true;

                ui_row('Hide When Idle', 'Hides the window after a while with no casting. It comes back on your next cast. Not used while Hide after moving is on.');
                if move_on then imgui.BeginDisabled(); end
                ui_check('##fish_autohide', vt.cfg_fish_auto_hide, 'fish_auto_hide');
                if move_on then imgui.EndDisabled(); end
                if move_on then ui_side('using hide after moving'); end

                ui_row('Idle Time', 'How long without a cast before the window hides. Saved when you let go of the slider.');
                local idle_off = move_on or not cfg.fish_auto_hide;
                if idle_off then imgui.BeginDisabled(); end
                ui_slider('float', '##fish_ah_mins', vt.cfg_fish_auto_hide_mins, 1.0, 30.0, '%.0f min', default_config.fish_auto_hide_mins,
                    'fish_auto_hide_mins');
                if idle_off then imgui.EndDisabled(); end
                if move_on then ui_side('using hide after moving');
                elseif not cfg.fish_auto_hide then ui_side('hide when idle is off'); end
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('fish_skill', 'Skill', pw);
            if ui_rows_begin('##fish_rows_skill') then
                ui_row('Fishing Skill', 'Your current fishing skill, 0 to 110. Set it once; skill-ups from chat keep it current after that.');
                imgui.SetNextItemWidth(UI_SLIDER_W);
                if imgui.InputFloat('##fish_skill', vt.fish_skill, 0.1, 1.0, '%.1f') then
                    vt.fish_skill[1] = math.max(0.0, math.min(110.0, vt.fish_skill[1]));
                    cfg.fish_skill   = vt.fish_skill[1];
                    settings.save();
                end
                ui_side('skill-ups are tracked for you');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('fish_rows', 'Rows', pw);
            if ui_rows_begin('##fish_rows_rows') then
                ui_row('Skill Level', 'Your fishing skill.');
                local v1 = CFGW.buf('fish_v1', cfg.show_fish_skill);
                ui_check('##fish_row_skill', v1, 'show_fish_skill');
                ui_row('Restock At', 'When the fish pool next resets, by Vana\'diel hour.');
                local v2 = CFGW.buf('fish_v2', cfg.show_fish_restock);
                ui_check('##fish_row_restock', v2, 'show_fish_restock');
                ui_row('Inventory', 'Free inventory space.');
                local v3 = CFGW.buf('fish_v3', cfg.show_fish_inventory);
                ui_check('##fish_row_inv', v3, 'show_fish_inventory');
                ui_row('Clipper Tickets', 'Manaclipper multi-ticket trips left, read from chat.');
                local v4 = CFGW.buf('fish_v4', cfg.show_fish_clipper);
                ui_check('##fish_row_clipper', v4, 'show_fish_clipper');
                imgui.EndTable();
            end
            ui_section_end();

            report_pcall('Fishing', Fishing.stats.draw_settings, pw);

            ui_section_begin('fish_look', 'Look', pw);
            if ui_rows_begin('##fish_rows_look') then
                ui_row('Text Size', 'Size of the text in the window. Saved when you let go of the slider.');
                ui_slider('float', '##fish_font', vt.cfg_fish_font_scale, 0.5, 2.0, '%.2fx', default_config.fish_font_scale,
                    'fish_font_scale');
                bg_rows('fish');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('fish_bar', 'Fishing Bar', pw);
            if ui_rows_begin('##fish_rows_bar') then
                local bar_on = cfg.fish_bar_enabled;
                ui_row('Fishing Bar', 'Replaces the in-game stamina bar. Pops up when a fish is hooked and shows its stamina, the time limit, damage per correct arrow, heal per wrong arrow, and the outcome.');
                ui_check('##fish_bar_on', vt.cfg_fish_bar_enabled, 'fish_bar_enabled');
                imgui.SameLine(0, 14);
                imgui.PushStyleColor(ImGuiCol_Button,        _K[35]);
                imgui.PushStyleColor(ImGuiCol_ButtonHovered, _K[36]);
                if imgui.Button('Test Bar##fish_bar_test') then
                    pcall(Fishing.test_bar);
                end
                imgui.PopStyleColor(2);
                ui_tip('Shows the bar with a sample fish so you can place and size it.');

                if not bar_on then imgui.BeginDisabled(); end
                ui_row('Lock the Bar', 'Stops the bar being dragged by accident.');
                ui_check('##fish_bar_lock', vt.cfg_fish_bar_lock, 'fish_bar_lock');

                ui_row('Timer', 'The time left to land the fish.');
                ui_check('##fish_bar_timer', vt.cfg_fish_bar_show_timer, 'fish_bar_show_timer');

                ui_row('Feeling', 'The feeling message for the hooked fish.');
                ui_check('##fish_bar_feeling', vt.cfg_fish_bar_show_feeling, 'fish_bar_show_feeling');

                ui_row('Fish Stamina', 'The fish\'s stamina readout. Percent shows it as a percentage too.');
                ui_check('##fish_bar_stamina', vt.cfg_fish_bar_show_stamina, 'fish_bar_show_stamina');
                imgui.SameLine(0, 14);
                local stam_on = cfg.fish_bar_show_stamina ~= false;
                if not stam_on then imgui.BeginDisabled(); end
                ui_check('Percent##fish_bar_pct', vt.cfg_fish_bar_pct, 'fish_bar_pct');
                if not stam_on then imgui.EndDisabled(); end

                ui_row('Bar Size', 'Overall size of the bar. Saved when you let go of the slider.');
                ui_slider('float', '##fish_bar_scale', vt.cfg_fish_bar_scale, 0.5, 2.0, '%.2fx', default_config.fish_bar_scale,
                    'fish_bar_scale');

                ui_row('Bar Width', 'Width of the bar before sizing, in pixels. Saved when you let go of the slider.');
                ui_slider('int', '##fish_bar_w', vt.cfg_fish_bar_w, 180, 480, '%d px', default_config.fish_bar_w,
                    'fish_bar_w');

                ui_row('Result Hold', 'How long the outcome stays on the bar after the fight ends. Saved when you let go of the slider.');
                ui_slider('float', '##fish_bar_hold', vt.cfg_fish_bar_hold_secs, 1.0, 10.0, '%.0f sec', default_config.fish_bar_hold_secs,
                    'fish_bar_hold_secs');
                if not bar_on then imgui.EndDisabled(); end
                imgui.EndTable();
            end
            if not cfg.fish_bar_enabled then ui_note('Turn the fishing bar on above to change these.'); end
            ui_section_end();

            -- Live stamina pointer. Module, width and sign are fixed, so they
            -- are re-applied every frame while the bar is on; only Base and
            -- the offset chain are editable, and they sit behind a Show button.
            if cfg.fish_bar_enabled then
                cfg.fish_bar_live_enabled = true;
                cfg.fish_bar_live_module  = 'FFXiMain.dll';
                cfg.fish_bar_live_mode    = 'static';
                cfg.fish_bar_live_bits32  = true;
                cfg.fish_bar_live_signed  = false;
            end
            ui_section_begin('fish_live', 'Live Stamina (Advanced)', pw);
            if ui_rows_begin('##fish_rows_live') then
                local lstat = 'off';
                do local okl, r = pcall(Fishing.live_status); if okl and r ~= nil then lstat = r; end end
                local lc = CFG_LIVE_WARN;
                if lstat:find('locked') then lc = CFG_LIVE_OK;
                elseif lstat:find('idle') or lstat:find('off') then lc = CFG_LIVE_IDLE; end
                ui_row('Status', 'Whether the memory path below finds a readable stamina value. Locked means it is working.');
                imgui.AlignTextToFramePadding();
                ui_text(lc, lstat);

                ui_row('Memory Offsets', 'Only change these if live stamina stops working after a client update.');
                if vt.fish_adv_open == nil then vt.fish_adv_open = false; end
                if ui_button((vt.fish_adv_open and 'Hide' or 'Show') .. '##fish_adv_toggle') then
                    vt.fish_adv_open = not vt.fish_adv_open;
                end
                if vt.fish_adv_open then
                    ui_side('DO NOT CHANGE UNLESS OFFSETS ARE BROKEN', { 1.00, 0.25, 0.25, 1.0 });

                    if not cfg.fish_bar_enabled then imgui.BeginDisabled(); end
                    ui_row('Base', 'Static pointer offset inside FFXiMain.dll. Takes effect as you type.');
                    imgui.SetNextItemWidth(UI_SLIDER_W);
                    if imgui.InputText('##fish_live_base', vt.cfg_fish_bar_live_base, 256) then
                        cfg.fish_bar_live_base = vt.cfg_fish_bar_live_base[1];
                        pcall(Fishing.live_invalidate);
                        settings.save();
                    end

                    ui_row('Offset', 'The offset chain followed from Base to the stamina value. Takes effect as you type.');
                    imgui.SetNextItemWidth(UI_SLIDER_W);
                    if imgui.InputText('##fish_live_offsets', vt.cfg_fish_bar_live_offsets, 256) then
                        cfg.fish_bar_live_offsets = vt.cfg_fish_bar_live_offsets[1];
                        pcall(Fishing.live_invalidate);
                        settings.save();
                    end

                    ui_row('', nil);
                    imgui.PushStyleColor(ImGuiCol_Button,        _K[37]);
                    imgui.PushStyleColor(ImGuiCol_ButtonHovered, _K[38]);
                    if imgui.Button('Restore Known-Good Values##fish_live_restore') then
                        cfg.fish_bar_live_base    = default_config.fish_bar_live_base;
                        cfg.fish_bar_live_offsets = default_config.fish_bar_live_offsets;
                        vt.cfg_fish_bar_live_base[1]    = cfg.fish_bar_live_base;
                        vt.cfg_fish_bar_live_offsets[1] = cfg.fish_bar_live_offsets;
                        pcall(Fishing.live_invalidate);
                        settings.save();
                    end
                    imgui.PopStyleColor(2);
                    ui_tip(string.format('Puts back Base %s and Offset %s.',
                        tostring(default_config.fish_bar_live_base), tostring(default_config.fish_bar_live_offsets)));
                    if not cfg.fish_bar_enabled then imgui.EndDisabled(); end
                end
                imgui.EndTable();
            end
            if vt.fish_adv_open then
                ui_note(string.format('FFXiMain.dll, 32-bit. Known-good: Base %s, Offset %s.',
                    tostring(default_config.fish_bar_live_base), tostring(default_config.fish_bar_live_offsets)));
            end
            ui_section_end();

            ui_section_begin('fish_learn', 'Catch Learning', pw);
            if ui_rows_begin('##fish_rows_learn') then
                ui_row('Learn From Catches', 'Every fish or item you reel in is recorded against the hook it came from (zone, rod, size, move, delay and starting stamina). Monsters too: the mob that spawns right next to you after the catch is recorded by name. Once a hook pattern has been caught enough times and nothing else fits it, the bar names it for certain and shows a check mark.');
                ui_check('##fish_learn_on', vt.cfg_fish_learn_enabled, 'fish_learn_enabled');

                local learn_on = cfg.fish_learn_enabled ~= false;
                ui_row('Confirm After', 'How many catches of the same hook pattern before its name counts as confirmed. Until then a learned name only breaks ties, or shows with a "?" when nothing else matches. Saved when you let go of the slider.');
                if not learn_on then imgui.BeginDisabled(); end
                ui_slider('int', '##fish_learn_n', vt.cfg_fish_learn_confirm, 1, 10, '%d catches', default_config.fish_learn_confirm, 'fish_learn_confirm');
                if not learn_on then imgui.EndDisabled(); end

                ui_row('Catch Log', 'Also write catches, with all of their hook stats, to codex\\data\\fish_catches.csv: the first 3 of each fish, item or monster, then that one stops being logged. Learning keeps counting every catch.');
                if not learn_on then imgui.BeginDisabled(); end
                ui_check('##fish_learn_log', vt.cfg_fish_learn_log, 'fish_learn_log');
                if not learn_on then imgui.EndDisabled(); end
                ui_side('data\\fish_catches.csv');

                local okls, n_catch, n_sig, n_conf = pcall(Fishing.learn_stats);
                ui_row('Learned', 'Catches recorded, distinct hook patterns, and fish/items/monsters confirmed at the current confirm count. Stored in codex\\data\\fish_learned.lua, shared by all your characters.');
                imgui.AlignTextToFramePadding();
                if okls then
                    ui_text(UI.value, string.format('%d catches, %d patterns, %d confirmed', n_catch or 0, n_sig or 0, n_conf or 0));
                else
                    ui_text(UI.dim, 'Unavailable');
                end

                ui_row('Learned Data', 'Export writes everything learned to codex\\data\\fish_learned_export.lua. Import reads that file from the data folder and merges it in: new fish and patterns are added, known ones keep the wider stamina range and the higher catch count, so nothing is lost or counted twice.');
                local io_click = nil;
                if ui_button('Export##fish_learn_export') then io_click = Fishing.learn_export; end
                imgui.SameLine(0, 6);
                if ui_button('Import##fish_learn_import') then io_click = Fishing.learn_import; end
                if io_click then
                    local okc, okr, msg = pcall(io_click);
                    vt.fish_learn_io_ok  = okc and okr or false;
                    vt.fish_learn_io_msg = okc and (msg or (okr and 'done' or 'failed')) or 'failed';
                    vt.fish_learn_io_at  = os.clock();
                end
                if vt.fish_learn_io_at and (os.clock() - vt.fish_learn_io_at) < 6.0 then
                    ui_side(vt.fish_learn_io_msg, vt.fish_learn_io_ok and UI.dim or UI.warn);
                end
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('fish_defaults', 'Defaults', pw);
            if ui_rows_begin('##fish_rows_defaults') then
                ui_row('All Settings', 'Puts every Fishing option back to its default, including the fishing bar and memory offsets. Your skill level, learned catches, prices and zone records are kept.');
                if ui_button('Reset##fish_reset_all') then
                    Fishing.stats.reset_settings(default_config);
                    cfg.show_fish_skill     = default_config.show_fish_skill;
                    cfg.show_fish_restock   = default_config.show_fish_restock;
                    cfg.show_fish_inventory = default_config.show_fish_inventory;
                    cfg.show_fish_clipper   = default_config.show_fish_clipper;
                    cfg.fish_font_scale     = default_config.fish_font_scale;
                    cfg.fish_lock_ui        = default_config.fish_lock_ui;
                    cfg.fish_hide_on_menu   = default_config.fish_hide_on_menu;
                    cfg.fish_auto_hide      = default_config.fish_auto_hide;
                    cfg.fish_auto_hide_mins = default_config.fish_auto_hide_mins;
                    cfg.fish_hide_on_move   = default_config.fish_hide_on_move;
                    cfg.fish_learn_enabled  = default_config.fish_learn_enabled;
                    cfg.fish_learn_confirm  = default_config.fish_learn_confirm;
                    cfg.fish_learn_log      = default_config.fish_learn_log;
                    cfg.fish_bar_enabled      = default_config.fish_bar_enabled;
                    cfg.fish_bar_scale        = default_config.fish_bar_scale;
                    cfg.fish_bar_lock         = default_config.fish_bar_lock;
                    cfg.fish_bar_show_timer   = default_config.fish_bar_show_timer;
                    cfg.fish_bar_hold_secs    = default_config.fish_bar_hold_secs;
                    cfg.fish_bar_w            = default_config.fish_bar_w;
                    cfg.fish_bar_live_enabled = default_config.fish_bar_live_enabled;
                    cfg.fish_bar_live_mode    = default_config.fish_bar_live_mode;
                    cfg.fish_bar_live_module  = default_config.fish_bar_live_module;
                    cfg.fish_bar_live_base    = default_config.fish_bar_live_base;
                    cfg.fish_bar_live_offsets = default_config.fish_bar_live_offsets;
                    cfg.fish_bar_live_bits32  = default_config.fish_bar_live_bits32;
                    cfg.fish_bar_live_signed  = default_config.fish_bar_live_signed;
                    cfg.fish_bar_live_debug   = default_config.fish_bar_live_debug;
                    pcall(Fishing.live_invalidate);
                    vt.cfg_fish_bar_enabled[1]      = cfg.fish_bar_enabled;
                    vt.cfg_fish_bar_scale[1]        = cfg.fish_bar_scale;
                    vt.cfg_fish_bar_lock[1]         = cfg.fish_bar_lock;
                    vt.cfg_fish_bar_show_timer[1]   = cfg.fish_bar_show_timer;
                    vt.cfg_fish_bar_hold_secs[1]    = cfg.fish_bar_hold_secs;
                    vt.cfg_fish_bar_w[1]            = cfg.fish_bar_w;
                    vt.cfg_fish_bar_live_enabled[1] = cfg.fish_bar_live_enabled;
                    vt.cfg_fish_bar_live_module[1]  = cfg.fish_bar_live_module;
                    vt.cfg_fish_bar_live_base[1]    = cfg.fish_bar_live_base;
                    vt.cfg_fish_bar_live_offsets[1] = cfg.fish_bar_live_offsets;
                    vt.cfg_fish_bar_live_bits32[1]  = cfg.fish_bar_live_bits32;
                    vt.cfg_fish_bar_live_signed[1]  = cfg.fish_bar_live_signed;
                    vt.cfg_fish_bar_live_debug[1]   = cfg.fish_bar_live_debug;
                    cfg.fish_bg_color_r     = default_config.fish_bg_color_r;
                    cfg.fish_bg_color_g     = default_config.fish_bg_color_g;
                    cfg.fish_bg_color_b     = default_config.fish_bg_color_b;
                    cfg.fish_bg_color_a     = default_config.fish_bg_color_a;
                    vt.cfg_fish_font_scale[1] = cfg.fish_font_scale;
                    vt.cfg_fish_lock_ui[1]      = cfg.fish_lock_ui;
                    vt.cfg_fish_hide_on_menu[1] = cfg.fish_hide_on_menu;
                    vt.cfg_fish_auto_hide[1]      = cfg.fish_auto_hide;
                    vt.cfg_fish_auto_hide_mins[1] = cfg.fish_auto_hide_mins;
                    vt.cfg_fish_hide_on_move[1]   = cfg.fish_hide_on_move;
                    vt.cfg_fish_learn_enabled[1]  = cfg.fish_learn_enabled;
                    vt.cfg_fish_learn_confirm[1]  = cfg.fish_learn_confirm;
                    vt.cfg_fish_learn_log[1]      = cfg.fish_learn_log;
                    vt.cfg_fish_bg_color[1]   = cfg.fish_bg_color_r;
                    vt.cfg_fish_bg_color[2]   = cfg.fish_bg_color_g;
                    vt.cfg_fish_bg_color[3]   = cfg.fish_bg_color_b;
                    vt.cfg_fish_bg_color[4]   = cfg.fish_bg_color_a;
                    settings.save();
                end
                ui_tip(UI.row_help);
                imgui.EndTable();
            end
            ui_section_end();

            pane_end();
          imgui.EndTabItem();
          end -- Settings

          if ui_tab_item('##fish_cfg_tabs', 'Session') then
            local pw = pane_begin('##fish_sess_scroll');
            report_pcall('Fishing', Fishing.stats.draw_session, pw);
            pane_end();
          imgui.EndTabItem();
          end

          if ui_tab_item('##fish_cfg_tabs', 'Prices') then
            local pw = pane_begin('##fish_price_scroll');
            report_pcall('Fishing', Fishing.stats.draw_prices, pw);
            pane_end();
          imgui.EndTabItem();
          end

          if ui_tab_item('##fish_cfg_tabs', 'Zones') then
            local pw = pane_begin('##fish_zone_scroll');
            report_pcall('Fishing', Fishing.stats.draw_zones, pw);
            pane_end();
          imgui.EndTabItem();
          end

          ui_tab_bar_end();
          end -- ui_tab_bar_begin('##fish_cfg_tabs')

        ------------------------------------------------------------
        -- TAB 5: Schedules Settings
        ------------------------------------------------------------
        elseif vt.cfg_tab == 5 then
            local pw = pane_begin('##sched_cfg_scroll');

            ui_section_begin('sched_window', 'Window', pw);
            if ui_rows_begin('##sched_rows_window') then
                disable_row('schedules_disabled', 'Turns Schedules off completely. Zone bookkeeping still runs so it comes back cleanly.');
                show_row('##sched_show', cfg.show_schedules, CFGW.on_show_schedules, 'The Schedules window. Also /schedules or /sch.');
                lock_row('##sched_lock', vt.cfg_sched_lock_ui, 'sched_lock_ui');
                hide_menu_row('##sched_hidemenu', vt.cfg_sched_hide_on_menu, 'sched_hide_on_menu');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('sched_sections', 'Sections', pw);
            if ui_rows_begin('##sched_rows_sections') then
                local function sched_row(label, key, help)
                    ui_row(label, help);
                    local v = CFGW.buf(key, cfg[key]);
                    if ui_check('##' .. key, v, key) then vt.sched_measured_w = 0; end
                end
                sched_row('City Airships',  'show_sched_air_cities',  'Airships between the three nations.');
                sched_row('Jeuno Airships', 'show_sched_air_jeuno',   'Airships to and from Jeuno.');
                sched_row('Boats',          'show_sched_boats',       'Ferries between the ports.');
                sched_row('Manaclipper',    'show_sched_manaclipper', 'The Bibiki Bay Manaclipper.');
                sched_row('Barges',         'show_sched_barges',      "The Carpenters' Landing barges (Jugner Forest).");
                sched_row('Guilds',         'show_sched_guilds',      'Guild shop hours and holidays.');
                sched_row('RSE',            'show_sched_rse',         'The current Race-Specific Equipment race and location.');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('sched_look', 'Look', pw);
            if ui_rows_begin('##sched_rows_look') then
                ui_row('Text Size', 'Size of the text in the window. Saved when you let go of the slider.');
                ui_slider('float', '##sched_font', vt.cfg_sched_font_scale, 0.5, 2.0, '%.2fx', 1.0,
                    'sched_font_scale');
                bg_rows('sched', { 0.06, 0.07, 0.10, 0.90 });
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('sched_defaults', 'Defaults', pw);
            if ui_rows_begin('##sched_rows_defaults') then
                ui_row('All Settings', 'Puts every Schedules option back to its default.');
                if ui_button('Reset##sched_reset_all') then
                    cfg.show_sched_air_cities = true; cfg.show_sched_air_jeuno = true; cfg.show_sched_boats = true; cfg.show_sched_manaclipper = true; cfg.show_sched_barges = true; vt.sched_measured_w = 0;
                    cfg.show_sched_guilds   = true; cfg.show_sched_rse   = true;
                    cfg.sched_font_scale  = 1.0;
                    cfg.sched_lock_ui       = false; cfg.sched_hide_on_menu = false;
                    cfg.sched_bg_color_r    = 0.06; cfg.sched_bg_color_g  = 0.07;
                    cfg.sched_bg_color_b    = 0.10; cfg.sched_bg_color_a  = 0.90;
                    vt.cfg_sched_font_scale[1]    = 1.0;
                    vt.cfg_sched_lock_ui[1]       = false;
                    vt.cfg_sched_hide_on_menu[1]  = false;
                    vt.cfg_sched_bg_color[1]      = 0.06;
                    vt.cfg_sched_bg_color[2]      = 0.07;
                    vt.cfg_sched_bg_color[3]      = 0.10;
                    vt.cfg_sched_bg_color[4]      = 0.90;
                    settings.save();
                end
                ui_tip(UI.row_help);
                imgui.EndTable();
            end
            ui_section_end();

            pane_end();

        -- =========================================================
        --  TAB 6 : DYNASEA
        -- =========================================================
        elseif vt.cfg_tab == 6 then
          if ui_tab_bar_begin('##dynasea_cfg_tabs') then
          if ui_tab_item('##dynasea_cfg_tabs', 'Settings') then
            local pw = pane_begin('##dynasea_cfg_scroll');

            ui_section_begin('dynasea_window', 'Window', pw);
            if ui_rows_begin('##dynasea_rows_window') then
                disable_row('dynasea_disabled', 'Turns DynaSea off completely: no window and no /sea result parsing. Zone bookkeeping still runs so it comes back cleanly.');
                window_button_row('##dynasea_showwin', cfg.dynasea_open, CFGW.on_show_dynasea, 'Shows DynaSea in its own window, separate from this one. Untick to close it. Also /dynasea or /ds.');
                lock_row('##dynasea_lock', vt.cfg_dynasea_lock_ui, 'dynasea_lock_ui');
                hide_menu_row('##dynasea_hidemenu', vt.cfg_dynasea_hide_on_menu, 'dynasea_hide_on_menu');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('dynasea_look', 'Look', pw);
            if ui_rows_begin('##dynasea_rows_look') then
                bg_rows('dynasea');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('dynasea_defaults', 'Defaults', pw);
            if ui_rows_begin('##dynasea_rows_defaults') then
                ui_row('All Settings', 'Puts the DynaSea window options back to their defaults.');
                if ui_button('Reset##dynasea_reset_all') then
                    DynaSea.reset_settings(default_config);
                    vt.cfg_dynasea_font_scale[1]    = cfg.dynasea_font_scale;
                    vt.cfg_dynasea_lock_ui[1]       = cfg.dynasea_lock_ui;
                    vt.cfg_dynasea_hide_on_menu[1]  = cfg.dynasea_hide_on_menu;
                    vt.cfg_dynasea_bg_color[1]      = cfg.dynasea_bg_color_r;
                    vt.cfg_dynasea_bg_color[2]      = cfg.dynasea_bg_color_g;
                    vt.cfg_dynasea_bg_color[3]      = cfg.dynasea_bg_color_b;
                    vt.cfg_dynasea_bg_color[4]      = cfg.dynasea_bg_color_a;
                end
                ui_tip(UI.row_help);
                imgui.EndTable();
            end
            ui_section_end();

            pane_end();
          imgui.EndTabItem();
          end -- Settings

          if ui_tab_item('##dynasea_cfg_tabs', 'DynaSea') then
            embed_begin('##dynasea_embed');
            embed_disabled_note('dynasea_disabled', 'DynaSea is disabled, so /sea results are not read and the player counts will not update.');
            pcall(DynaSea.render_embedded);
            embed_end();
          imgui.EndTabItem();
          end -- DynaSea window tab

          ui_tab_bar_end();
          end -- ui_tab_bar_begin('##dynasea_cfg_tabs')

        -- =========================================================
        --  TAB 7 : RENKEI
        -- =========================================================
        elseif vt.cfg_tab == 7 then
          if ui_tab_bar_begin('##renkei_cfg_tabs') then
          if ui_tab_item('##renkei_cfg_tabs', 'Settings') then
            local pw = pane_begin('##renkei_cfg_scroll');

            ui_section_begin('renkei_window', 'Window', pw);
            if ui_rows_begin('##renkei_rows_window') then
                disable_row('renkei_disabled', 'Turns Renkei off completely: no window and no weapon skill detection. Zone bookkeeping still runs so it comes back cleanly.');
                window_button_row('##renkei_showwin', cfg.renkei_open, CFGW.on_show_renkei, 'Shows Renkei in its own window, separate from this one. Untick to close it. Also /renkei or /ren.');
                lock_row('##renkei_lock', vt.cfg_renkei_lock_ui, 'renkei_lock_ui');
                hide_menu_row('##renkei_hidemenu', vt.cfg_renkei_hide_on_menu, 'renkei_hide_on_menu');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('renkei_look', 'Look', pw);
            if ui_rows_begin('##renkei_rows_look') then
                bg_rows('renkei');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('renkei_defaults', 'Defaults', pw);
            if ui_rows_begin('##renkei_rows_defaults') then
                ui_row('All Settings', 'Puts the Renkei window options back to their defaults.');
                if ui_button('Reset##renkei_reset_all') then
                    Renkei.reset_settings(default_config);
                    vt.cfg_renkei_font_scale[1]    = cfg.renkei_font_scale;
                    vt.cfg_renkei_lock_ui[1]       = cfg.renkei_lock_ui;
                    vt.cfg_renkei_hide_on_menu[1]  = cfg.renkei_hide_on_menu;
                    vt.cfg_renkei_bg_color[1]      = cfg.renkei_bg_color_r;
                    vt.cfg_renkei_bg_color[2]      = cfg.renkei_bg_color_g;
                    vt.cfg_renkei_bg_color[3]      = cfg.renkei_bg_color_b;
                    vt.cfg_renkei_bg_color[4]      = cfg.renkei_bg_color_a;
                end
                ui_tip(UI.row_help);
                imgui.EndTable();
            end
            ui_section_end();

            pane_end();
          imgui.EndTabItem();
          end -- Settings

          if ui_tab_item('##renkei_cfg_tabs', 'Renkei') then
            embed_begin('##renkei_embed');
            embed_disabled_note('renkei_disabled', 'Renkei is disabled, so weapon skills are not detected. Manual chains still work.');
            report_pcall('Renkei', Renkei.render_embedded);
            embed_end();
          imgui.EndTabItem();
          end -- Renkei window tab

          ui_tab_bar_end();
          end -- ui_tab_bar_begin('##renkei_cfg_tabs')

        -- =========================================================
        --  TAB 8 : AUTO LOCKSTYLE
        -- =========================================================
        elseif vt.cfg_tab == 8 then
            local pw = pane_begin('##als_cfg_scroll');

            ui_section_begin('als_general', 'General', pw);
            if ui_rows_begin('##als_rows_general') then
                disable_row('autolockstyle_disabled', 'Turns AutoLockStyle off completely: nothing is watched or sent. Zone bookkeeping still runs so it comes back cleanly.');

                ui_row('AutoLockStyle', 'Change job (main or support) at any Moogle. Once the Moogle and every menu have closed, the job\'s set is sent: /lockstyleset after the settle delay, then /sl blink. If the server doesn\'t confirm it, it is sent again (up to 3 times). Also /als on or off; /als log prints each step.');
                local en = CFGW.buf('als_en', cfg.als_enabled);
                ui_check('##als_enabled', en, 'als_enabled', UI.row_help);

                ui_row('Status Window', 'A small window showing what AutoLockStyle is doing.');
                local ss = CFGW.buf('als_ss', cfg.als_show_status);
                ui_check('##als_status_win', ss, 'als_show_status');


                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('als_timing', 'Timing', pw);
            if ui_rows_begin('##als_rows_timing') then
                ui_row('Settle Delay', 'Seconds to wait after the Moogle, menus and zoning are all done before sending /lockstyleset. Saved when you let go of the slider.');
                local sd = CFGW.buf('als_sd', cfg.als_settle_delay or 2.0);
                ui_slider('float', '##als_sd', sd, 0.0, 10.0, '%.1f sec', default_config.als_settle_delay,
                    'als_settle_delay');

                ui_row('Blink Delay', 'Seconds between /lockstyleset and /sl blink, which makes Stylist redraw your look. Saved when you let go of the slider.');
                local bd = CFGW.buf('als_bd', cfg.als_blink_delay or 1.0);
                ui_slider('float', '##als_bd', bd, 0.0, 5.0, '%.1f sec', default_config.als_blink_delay,
                    'als_blink_delay');
                imgui.EndTable();
            end
            ui_section_end();

            ui_section_begin('als_sets', 'Lockstyle Set Per Job', pw);
            ui_note('0 leaves that job alone.');
            do
                local order = AutoLockStyle.JOB_ORDER;
                local half  = math.ceil(#order / 2);
                local tw    = pw - 2 * UI_PAD_X;
                local job_w = imgui.CalcTextSize('WWWW') + 8;
                if imgui.BeginTable('##als_jobs', 4, ImGuiTableFlags_SizingFixedFit or 0, { tw, 0 }) then
                    imgui.TableSetupColumn('job1', ImGuiTableColumnFlags_WidthFixed or 0, job_w);
                    imgui.TableSetupColumn('set1', ImGuiTableColumnFlags_WidthFixed or 0, 110);
                    imgui.TableSetupColumn('job2', ImGuiTableColumnFlags_WidthFixed or 0, job_w);
                    imgui.TableSetupColumn('set2', ImGuiTableColumnFlags_WidthFixed or 0, 110);
                    for r = 1, half do
                        imgui.TableNextRow();
                        for c = 0, 1 do
                            local jid = order[c * half + r];
                            if jid then
                                imgui.TableSetColumnIndex(c * 2);
                                imgui.AlignTextToFramePadding();
                                ui_text(UI.label, AutoLockStyle.JOB_IDS[jid] or ('J' .. jid));
                                imgui.TableSetColumnIndex(c * 2 + 1);
                                local v = CFGW.buf(jid, cfg.als_data.sets[jid] or 0);
                                imgui.SetNextItemWidth(100);
                                if imgui.InputInt('##als_set_' .. jid, v, 1, 5) then
                                    local n = v[1];
                                    if n < 0 then n = 0 elseif n > 200 then n = 200 end
                                    cfg.als_data.sets[jid] = n;
                                    settings.save();
                                end
                            end
                        end
                    end
                    imgui.EndTable();
                end
            end
            ui_section_end();

            ui_section_begin('als_defaults', 'Defaults', pw);
            if ui_rows_begin('##als_rows_defaults') then
                ui_row('All Settings', 'Puts the AutoLockStyle options back to their defaults.');
                if ui_button('Reset##als_reset_all') then
                    AutoLockStyle.reset_settings(default_config);
                end
                ui_tip(UI.row_help);
                imgui.EndTable();
            end
            ui_section_end();

            pane_end();

        end -- cfg_tab

        imgui.EndGroup();
    end
    imgui.End();

    imgui.PopStyleVar(4);
    imgui.PopStyleColor(13);
end


------------------------------------------------------------
-- EVENTS
------------------------------------------------------------

local function sync_config_vars()
    vt.cfg_font_scale[1]       = cfg.font_scale;
    vt.cfg_icon_scale[1]       = cfg.icon_scale;
    vt.cfg_moon_icon_scale[1]  = cfg.moon_icon_scale;
    vt.cfg_strip_icon_size[1]  = cfg.strip_icon_size;
    vt.cfg_show_vana_day[1]    = cfg.show_vana_day;
    vt.cfg_show_day_icon[1]    = cfg.show_day_icon;
    vt.cfg_show_earth_time[1]  = cfg.show_earth_time;
    vt.cfg_show_moon[1]        = cfg.show_moon;
    vt.cfg_show_moon_icon[1]   = cfg.show_moon_icon;
    vt.cfg_show_weather[1]     = cfg.show_weather;
    vt.cfg_show_weather_change[1] = cfg.show_weather_change;
    vt.cfg_weather_sound_enabled[1] = cfg.weather_sound_enabled;
    vt.cfg_weather_sound_volume[1] = cfg.weather_sound_volume;
    vt.cfg_show_day_change[1]  = cfg.show_day_change;
    vt.cfg_day_sound_enabled[1] = cfg.day_sound_enabled;
    vt.cfg_day_sound_volume[1] = cfg.day_sound_volume;
    vt.cfg_light_warn_banner[1] = cfg.light_warn_banner;
    vt.cfg_light_warn_sound[1]  = cfg.light_warn_sound;
    vt.cfg_light_warn_volume[1] = cfg.light_warn_volume;
    vt.cfg_show_strip[1]       = cfg.show_strip;
    vt.cfg_show_position[1]    = cfg.show_position;
    vt.cfg_hide_on_menu[1]     = cfg.hide_on_menu;
    vt.cfg_hide_on_chat_expanded[1] = cfg.hide_on_chat_expanded;
    vt.cfg_lock_ui[1]          = cfg.lock_ui;
    vt.cfg_bg_color[1]         = cfg.bg_color_r;
    vt.cfg_bg_color[2]         = cfg.bg_color_g;
    vt.cfg_bg_color[3]         = cfg.bg_color_b;
    vt.cfg_bg_color[4]         = cfg.bg_color_a;
    vt.fish_open[1]             = cfg.show_fishing;
    vt.limbus_open[1]           = cfg.show_limbus;
    vt.fish_skill[1]            = cfg.fish_skill;
    vt.cfg_fish_font_scale[1]   = cfg.fish_font_scale;
    vt.cfg_fish_lock_ui[1]      = cfg.fish_lock_ui;
    vt.cfg_fish_hide_on_menu[1] = cfg.fish_hide_on_menu;
    vt.cfg_fish_auto_hide[1]      = cfg.fish_auto_hide;
    vt.cfg_fish_auto_hide_mins[1] = cfg.fish_auto_hide_mins;
    vt.cfg_fish_hide_on_move[1]   = cfg.fish_hide_on_move == true;
    vt.cfg_fish_learn_enabled[1]  = cfg.fish_learn_enabled ~= false;
    vt.cfg_fish_learn_confirm[1]  = tonumber(cfg.fish_learn_confirm) or 3;
    vt.cfg_fish_learn_log[1]      = cfg.fish_learn_log ~= false;
    vt.cfg_fish_bg_color[1]     = cfg.fish_bg_color_r;
    vt.cfg_fish_bg_color[2]     = cfg.fish_bg_color_g;
    vt.cfg_fish_bg_color[3]     = cfg.fish_bg_color_b;
    vt.cfg_fish_bg_color[4]     = cfg.fish_bg_color_a;
    vt.cfg_fish_bar_enabled[1]      = cfg.fish_bar_enabled or false;
    vt.cfg_fish_bar_scale[1]        = cfg.fish_bar_scale or 1.0;
    vt.cfg_fish_bar_lock[1]         = cfg.fish_bar_lock or false;
    vt.cfg_fish_bar_show_timer[1]   = (cfg.fish_bar_show_timer ~= false);
    vt.cfg_fish_bar_show_stamina[1] = (cfg.fish_bar_show_stamina ~= false);
    vt.cfg_fish_bar_pct[1]          = (cfg.fish_bar_pct == true);
    vt.cfg_fish_bar_show_feeling[1] = (cfg.fish_bar_show_feeling ~= false);
    vt.cfg_fish_bar_hold_secs[1]    = cfg.fish_bar_hold_secs or 4.0;
    vt.cfg_fish_bar_w[1]            = cfg.fish_bar_w or 300;
    vt.cfg_fish_bar_live_enabled[1] = cfg.fish_bar_live_enabled or false;
    vt.cfg_fish_bar_live_module[1]  = cfg.fish_bar_live_module or 'FFXiMain.dll';
    vt.cfg_fish_bar_live_base[1]    = cfg.fish_bar_live_base or '';
    vt.cfg_fish_bar_live_offsets[1] = cfg.fish_bar_live_offsets or '';
    vt.cfg_fish_bar_live_bits32[1]  = cfg.fish_bar_live_bits32 or false;
    vt.cfg_fish_bar_live_signed[1]  = cfg.fish_bar_live_signed or false;
    vt.cfg_fish_bar_live_debug[1]   = cfg.fish_bar_live_debug or false;
    vt.cfg_limbus_font_scale[1]     = cfg.limbus_font_scale;
    vt.cfg_limbus_lock_ui[1]        = cfg.limbus_lock_ui;
    vt.cfg_limbus_hide_on_menu[1]   = cfg.limbus_hide_on_menu;
    vt.cfg_sched_font_scale[1]    = cfg.sched_font_scale;
    vt.cfg_sched_lock_ui[1]       = cfg.sched_lock_ui;
    vt.cfg_sched_hide_on_menu[1]  = cfg.sched_hide_on_menu;
    vt.cfg_sched_bg_color[1]      = cfg.sched_bg_color_r;
    vt.cfg_sched_bg_color[2]      = cfg.sched_bg_color_g;
    vt.cfg_sched_bg_color[3]      = cfg.sched_bg_color_b;
    vt.cfg_sched_bg_color[4]      = cfg.sched_bg_color_a;
    vt.cfg_limbus_bg_color[1]   = cfg.limbus_bg_color_r;
    vt.cfg_limbus_bg_color[2]   = cfg.limbus_bg_color_g;
    vt.cfg_limbus_bg_color[3]   = cfg.limbus_bg_color_b;
    vt.cfg_limbus_bg_color[4]   = cfg.limbus_bg_color_a;

    -- DynaSea sub-module
    vt.cfg_dynasea_open[1]         = cfg.dynasea_open;
    vt.cfg_dynasea_font_scale[1]   = cfg.dynasea_font_scale;
    vt.cfg_dynasea_lock_ui[1]      = cfg.dynasea_lock_ui;
    vt.cfg_dynasea_hide_on_menu[1] = cfg.dynasea_hide_on_menu;
    vt.cfg_dynasea_bg_color[1]     = cfg.dynasea_bg_color_r;
    vt.cfg_dynasea_bg_color[2]     = cfg.dynasea_bg_color_g;
    vt.cfg_dynasea_bg_color[3]     = cfg.dynasea_bg_color_b;
    vt.cfg_dynasea_bg_color[4]     = cfg.dynasea_bg_color_a;

    -- Renkei sub-module
    vt.cfg_renkei_open[1]         = cfg.renkei_open;
    vt.cfg_renkei_font_scale[1]   = cfg.renkei_font_scale;
    vt.cfg_renkei_lock_ui[1]      = cfg.renkei_lock_ui;
    vt.cfg_renkei_hide_on_menu[1] = cfg.renkei_hide_on_menu;
    vt.cfg_renkei_bg_color[1]     = cfg.renkei_bg_color_r;
    vt.cfg_renkei_bg_color[2]     = cfg.renkei_bg_color_g;
    vt.cfg_renkei_bg_color[3]     = cfg.renkei_bg_color_b;
    vt.cfg_renkei_bg_color[4]     = cfg.renkei_bg_color_a;

    -- SkyTracker sub-module
    vt.cfg_show_nm[1]         = cfg.show_nm;
    vt.cfg_nm_font_scale[1]   = cfg.nm_font_scale;
    vt.cfg_nm_lock_ui[1]      = cfg.nm_lock_ui;
    vt.cfg_nm_hide_on_menu[1] = cfg.nm_hide_on_menu;
    vt.cfg_nm_remote_enabled[1] = cfg.nm_remote_enabled or false;
    vt.cfg_nm_remote_url[1]     = cfg.nm_remote_url or '';
    vt.cfg_nm_remote_key[1]     = cfg.nm_remote_key or '';
    vt.cfg_nm_bg_color[1]     = cfg.nm_bg_color_r;
    vt.cfg_nm_bg_color[2]     = cfg.nm_bg_color_g;
    vt.cfg_nm_bg_color[3]     = cfg.nm_bg_color_b;
    vt.cfg_nm_bg_color[4]     = cfg.nm_bg_color_a;
    settings.save();
end

ashita.events.register('load', 'load_cb', function()
    sync_config_vars();

    -- Initialize sub-modules. Each binds to Codex's cfg/vt/settings/helpers.
    local host = {
        cfg            = cfg,
        vt             = vt,
        settings       = settings,
        helpers        = helpers,
        default_config = default_config,
    };
    WorldTime.init(host);
    Limbus.init(host);
    SkyTracker.init(host);
    Fishing.init(host);
    Schedules.init(host);
    DynaSea.init(host);
    Renkei.init(host);
    AutoLockStyle.init(host);

    local party = AshitaCore:GetMemoryManager():GetParty();
    if party and party:GetMemberZone(0) > 0 then
        load_icons();
        vt.is_open[1] = (cfg.show_world_time ~= false);
    else
        vt.is_open[1] = false;
    end
    vt._load_msg_frames = 90;
    pcall(AutoLockStyle.on_loaded);
end);

------------------------------------------------------------
-- PERF (/codex perf): per-module timing.
-- Off by default and then costs one boolean check per call. When on, every
-- module call from the host (render, chat, packets) is timed with the
-- Windows high-resolution counter and a report is printed to chat every
-- PERF_REPORT_SECS: render cost in ms per frame, chat/packet cost in ms per
-- second, worst frame. Nothing is saved.
------------------------------------------------------------
local _perf_mul = nil;                    -- ms per counter tick (nil = no QPC)
local _perf_buf = nil;
do
    pcall(ffi.cdef, [[
        int __stdcall QueryPerformanceCounter(int64_t* lpPerformanceCount);
        int __stdcall QueryPerformanceFrequency(int64_t* lpFrequency);
    ]]);
    pcall(function()
        local f = ffi.new('int64_t[1]');
        if ffi.C.QueryPerformanceFrequency(f) ~= 0 and tonumber(f[0]) > 0 then
            _perf_buf = ffi.new('int64_t[1]');
            _perf_mul = 1000.0 / tonumber(f[0]);
        end
    end);
end

local function perf_now()               -- milliseconds
    if _perf_mul then
        ffi.C.QueryPerformanceCounter(_perf_buf);
        return tonumber(_perf_buf[0]) * _perf_mul;
    end
    return os.clock() * 1000.0;
end

local PERF_REPORT_SECS = 5;
local perf = { on = false };

local function perf_reset()
    perf.render = {};       -- name -> total ms (frame work)
    perf.event  = {};       -- name -> total ms (chat / packets)
    perf.frames = 0;
    perf.frame_total = 0;
    perf.frame_max = 0;
    perf.t0 = perf_now();
end

-- pcall(fn, ...) that also adds the elapsed time to bucket[name] while on.
local function timed(bucket, name, fn, ...)
    if not perf.on then return pcall(fn, ...); end
    local t0 = perf_now();
    local ok, err = pcall(fn, ...);
    local b = perf[bucket];
    b[name] = (b[name] or 0) + (perf_now() - t0);
    return ok, err;
end

local function perf_sorted(t)
    local list = {};
    for k, v in pairs(t) do list[#list + 1] = { k, v }; end
    table.sort(list, function(a, b) return a[2] > b[2]; end);
    return list;
end

local function perf_report()
    local secs = (perf_now() - perf.t0) / 1000.0;
    if secs <= 0 or perf.frames == 0 then
        print('[Codex] perf: no frames measured yet.');
        return;
    end
    local n = perf.frames;
    print(string.format('[Codex] perf, last %.1fs (%d frames, %.0f fps): Codex %.3f ms/frame avg, worst frame %.2f ms%s',
        secs, n, n / secs, perf.frame_total / n, perf.frame_max,
        _perf_mul and '' or ' (low-res timer)'));
    local parts = {};
    for _, kv in ipairs(perf_sorted(perf.render)) do
        if kv[2] / n >= 0.0005 then
            parts[#parts + 1] = string.format('%s %.3f', kv[1], kv[2] / n);
        end
    end
    print('  frame (ms/frame): ' .. (#parts > 0 and table.concat(parts, ', ') or 'all under 0.001'));
    parts = {};
    for _, kv in ipairs(perf_sorted(perf.event)) do
        if kv[2] / secs >= 0.0005 then
            parts[#parts + 1] = string.format('%s %.3f', kv[1], kv[2] / secs);
        end
    end
    print('  chat/packets (ms/sec): ' .. (#parts > 0 and table.concat(parts, ', ') or 'all under 0.001'));
end

-- Called at the end of every present_cb with that frame's total.
local function perf_frame_done(frame_ms)
    perf.frames = perf.frames + 1;
    perf.frame_total = perf.frame_total + frame_ms;
    if frame_ms > perf.frame_max then perf.frame_max = frame_ms; end
    if (perf_now() - perf.t0) >= PERF_REPORT_SECS * 1000.0 then
        perf_report();
        perf_reset();
    end
end

-- Packet forwarding honours the per-module kill switches (cfg.<mod>_disabled).
-- Zone packets (0x00A in / 0x00B out) are ALWAYS forwarded, even to disabled
-- modules, so their zone bookkeeping (graces, saves)
-- stays correct if the module is re-enabled later.
local function wants_packet(disabled_flag, e)
    return not cfg[disabled_flag] or e.id == 0x00A or e.id == 0x00B;
end

ashita.events.register('packet_out', 'packet_out_cb', function(e)
    -- Forward to sub-modules. Fishing watches 0x0110 for cast/release.
    if wants_packet('fishing_disabled', e) then timed('event', 'Fishing out', Fishing.packet_out, e); end
    -- Limbus watches 0x034 (items you place in a trade window) so the
    -- payout Checklist can auto-tick Paid when coins are handed over.
    if wants_packet('limbus_disabled', e) then timed('event', 'Limbus out', Limbus.packet_out, e); end
    -- AutoLockStyle watches 0x053 (the client's lockstyle request) to tell
    -- whether the game actually sent /lockstyleset.
    if wants_packet('autolockstyle_disabled', e) then timed('event', 'AutoLockStyle out', AutoLockStyle.packet_out, e); end
end);

ashita.events.register('packet_in', 'packet_in_cb', function(e)
    -- Forward to sub-modules first (they need zone-in/out for state save,
    -- and Renkei watches packet 0x28 for WS detection).
    if wants_packet('worldtime_disabled', e)     then timed('event', 'WorldTime in', WorldTime.packet_in, e); end
    if wants_packet('limbus_disabled', e)        then timed('event', 'Limbus in', Limbus.packet_in, e); end
    if wants_packet('nm_disabled', e)            then timed('event', 'SkyTracker in', SkyTracker.packet_in, e); end
    if wants_packet('fishing_disabled', e)       then timed('event', 'Fishing in', Fishing.packet_in, e); end
    if wants_packet('schedules_disabled', e)     then timed('event', 'Schedules in', Schedules.packet_in, e); end
    if wants_packet('dynasea_disabled', e)       then timed('event', 'DynaSea in', DynaSea.packet_in, e); end
    if wants_packet('renkei_disabled', e)        then timed('event', 'Renkei in', Renkei.packet_in, e); end
    if wants_packet('autolockstyle_disabled', e) then timed('event', 'AutoLockStyle in', AutoLockStyle.packet_in, e); end

    if e.id == 0x00A then
        -- Write any deferred save before the reload replaces cfg.
        flush_save(true);
        -- Re-bind sub-modules since cfg was reloaded.
        cfg = settings.load(default_config);
        sync_config_vars();
        local host = { cfg = cfg, vt = vt, settings = settings, helpers = helpers, default_config = default_config };
        WorldTime.init(host);
        Limbus.init(host);
        SkyTracker.init(host);
        Fishing.init(host);
        Schedules.init(host);
        DynaSea.init(host);
        Renkei.init(host);
        AutoLockStyle.init(host);
        vt.first_draw        = true;
        vt.fish_first_draw   = true;
        vt.limbus_first_draw = true;
        reset_d3d_device();
        load_icons();
        vt.is_open[1] = (cfg.show_world_time ~= false);
        vt.zoning = false;
    elseif e.id == 0x00B then
        _save_pending = false;   -- this save covers anything deferred
        settings.save();
        vt.zoning            = true;
        vt.is_open[1]        = false;
        vt.first_draw        = true;
        vt.fish_first_draw   = true;
        vt.limbus_first_draw = true;
        reset_d3d_device();
        for i = 0, 7 do vt.textures[i] = nil; end
        for k in pairs(vt.moon_textures) do vt.moon_textures[k] = nil; end
        Limbus.zone_reset();
    end
end);

ashita.events.register('unload', 'unload_cb', function()
    pcall(WorldTime.unload);
    pcall(Limbus.unload);
    pcall(SkyTracker.unload);
    pcall(Fishing.unload);
    pcall(Schedules.unload);
    pcall(DynaSea.unload);
    pcall(Renkei.unload);
    pcall(AutoLockStyle.unload);
    _save_pending = false;
    settings.save();
    for i = 0, 7 do vt.textures[i] = nil; end
    for k in pairs(vt.moon_textures) do vt.moon_textures[k] = nil; end
end);


-- Slash command -> the module's Disable Module flag and tab name. While the
-- module is off its commands only print a warning (see command_cb).
CFGW.cmd_module = {
    ['/world']         = { 'worldtime_disabled',     'World Time' },
    ['/limbus']        = { 'limbus_disabled',        'Limbus' },
    ['/sky']           = { 'nm_disabled',            'Sky Tracker' },
    ['/fsh']           = { 'fishing_disabled',       'Fishing' },
    ['/schedules']     = { 'schedules_disabled',     'Schedules' },
    ['/sch']           = { 'schedules_disabled',     'Schedules' },
    ['/dynasea']       = { 'dynasea_disabled',       'DynaSea' },
    ['/ds']            = { 'dynasea_disabled',       'DynaSea' },
    ['/renkei']        = { 'renkei_disabled',        'Renkei' },
    ['/ren']           = { 'renkei_disabled',        'Renkei' },
    ['/als']           = { 'autolockstyle_disabled', 'AutoLockStyle' },
    ['/autolockstyle'] = { 'autolockstyle_disabled', 'AutoLockStyle' },
};

ashita.events.register('command', 'command_cb', function(e)
    local a = e.command:args();
    local mod = a[1] and CFGW.cmd_module[a[1]:lower()];
    if mod and cfg[mod[1]] then
        print(string.format('[Codex] %s is off. To turn it on, open /codex and untick Disable Module on the %s tab.', mod[2], mod[2]));
        -- Bare /als only opens its config tab, which is where to turn it on.
        if #a > 1 or mod[1] ~= 'autolockstyle_disabled' then
            e.blocked = true;
            return;
        end
    end

    -- Forward to sub-modules first; they'll set e.blocked and return true if handled.
    if pcall(function() return SkyTracker.command(e) end) and e.blocked then return; end
    if pcall(function() return DynaSea.command(e) end) and e.blocked then return; end
    if pcall(function() return Renkei.command(e)  end) and e.blocked then return; end
    if pcall(function() return AutoLockStyle.command(e) end) and e.blocked then return; end

    local args = e.command:args();
    if #args == 0 then return; end
    local cmd = args[1]:lower();
    local sub = (#args >= 2) and args[2]:lower() or nil;

    -- ============================================================
    -- /codex             -- toggle the unified config window (tab 1)
    -- /codex perf        -- toggle per-module timing reports in chat
    -- /world             -- toggle World Time window
    -- /limbus            -- toggle Limbus window
    -- /fsh [reset|hookdebug|learndebug] -- toggle Fishing window / reset session / diagnostics
    -- /schedules | /sch  -- toggle Schedules window
    -- ============================================================
    -- /sky, /dynasea, /renkei and /als are handled by their
    -- own modules' command() functions above.
    local function open_config_at_tab(tab_index)
        vt.config_open[1] = true;
        vt.cfg_tab        = tab_index;
    end

    -- /codex eventhide on|off: sent by Balloon for the whole NPC event or cutscene
    -- (player status 4), so Codex stays hidden between dialogue lines too, where
    -- hide_on_menu alone lets it flash back. Temporary and not saved; only stops
    -- drawing (see present_cb). Must be handled before the bare /codex toggle.
    if cmd == '/codex' and sub == 'eventhide' then
        e.blocked = true;
        vt.event_hidden = (#args >= 3 and args[3]:lower() == 'on');
        return;
    end

    if cmd == '/codex' and sub == 'perf' then
        e.blocked = true;
        if perf.on then
            perf_report();
            perf.on = false;
            print('[Codex] perf: off.');
        else
            perf_reset();
            perf.on = true;
            print(string.format('[Codex] perf: on. Reports every %ds; /codex perf again to stop.', PERF_REPORT_SECS));
        end
        return;
    end

    if cmd == '/codex' then
        e.blocked = true;
        -- Toggle the config menu. When opening, land on the World Time
        -- tab; when closing, leave the last-viewed tab alone so next
        -- time something else opens the config it stays where it was.
        if vt.config_open[1] then
            vt.config_open[1] = false;
        else
            open_config_at_tab(1);
        end
        return;
    end

    if cmd == '/world' then
        e.blocked = true;
        vt.is_open[1] = not vt.is_open[1];
        cfg.show_world_time = vt.is_open[1];
        settings.save();
        return;
    end

    if cmd == '/limbus' then
        e.blocked = true;
        cfg.show_limbus = not cfg.show_limbus;
        vt.limbus_open[1] = cfg.show_limbus;
        if cfg.show_limbus then vt.limbus_first_draw = true; end
        settings.save();
        return;
    end

    if cmd == '/fsh' then
        e.blocked = true;
        if sub == 'hookdebug' then
            local on = false;
            pcall(function() on = Fishing.hook_debug(); end);
            print('[Codex] Fishing hook-debug ' .. (on and 'ON - Unknown hooks are logged to data\\Fish_debug.txt.' or 'OFF.'));
            return;
        end
        if sub == 'reset' then
            Fishing.stats.reset_session();
            print('[Codex] Fishing session reset.');
            return;
        end
        if sub == 'learndebug' then
            local ok, on = pcall(Fishing.learn_debug);
            print('[Codex] Fishing learn-debug ' .. ((ok and on) and 'ON - every catch-learning step is printed to chat.' or 'OFF.'));
            return;
        end
        cfg.show_fishing = not cfg.show_fishing;
        vt.fish_open[1] = cfg.show_fishing;
        if cfg.show_fishing then vt.fish_first_draw = true; end
        settings.save();
        return;
    end

    if cmd == '/schedules' or cmd == '/sch' then
        e.blocked = true;
        cfg.show_schedules = not cfg.show_schedules;
        vt.sched_open[1] = cfg.show_schedules;
        if cfg.show_schedules then vt.sched_first_draw = true; end
        settings.save();
        return;
    end
end);

------------------------------------------------------------
-- Forward text_in to sub-modules (DynaSea parses /sea responses,
-- Limbus parses chat for timer state, Fishing parses skill-up text).
------------------------------------------------------------
ashita.events.register('text_in', 'submodule_text_in_cb', function(e)
    -- Skip disabled modules. Each flag is toggled by the "Disable Module"
    -- checkbox in that module's config tab. Skipping at the dispatcher
    -- level means the module sees nothing — no chat parsing, no state
    -- writes, no curl spawns, no anything. This is the cheapest possible
    -- inert state and serves as a reliable A/B-test lever when chasing
    -- client desyncs or other regressions.
    if not cfg.worldtime_disabled then timed('event', 'WorldTime chat', WorldTime.text_in, e); end
    if not cfg.limbus_disabled    then timed('event', 'Limbus chat', Limbus.text_in, e); end
    if not cfg.nm_disabled        then timed('event', 'SkyTracker chat', SkyTracker.text_in, e); end
    if not cfg.fishing_disabled   then timed('event', 'Fishing chat', Fishing.text_in, e); end
    if not cfg.schedules_disabled then timed('event', 'Schedules chat', Schedules.text_in, e); end
    if not cfg.dynasea_disabled   then timed('event', 'DynaSea chat', DynaSea.text_in, e); end
    if not cfg.renkei_disabled    then timed('event', 'Renkei chat', Renkei.text_in, e); end
    if not cfg.autolockstyle_disabled then timed('event', 'AutoLockStyle chat', AutoLockStyle.text_in, e); end
end);

ashita.events.register('d3d_present', 'present_cb', function()
    local perf_f0 = perf.on and perf_now() or nil;
    _frame_no = _frame_no + 1;

    -- Delayed load message
    if vt._load_msg_frames and vt._load_msg_frames > 0 then
        vt._load_msg_frames = vt._load_msg_frames - 1;
        if vt._load_msg_frames == 0 then
            print('/codex to open the config menu');
            vt._load_msg_frames = nil;
        end
    end

    local now = os.clock();
    if (now - _last_update) >= 1.0 then
        _last_update = now;
        vt.hh, vt.mm, vt.ss, vt.day_index, vt.moon_pct, vt.moon_phase = get_vana_time();
        vt.weather     = get_weather();
    end

    -- Hidden by Balloon during NPC events and cutscenes (/codex eventhide).
    -- Only drawing stops; the clock above and deferred saves keep running.
    if vt.event_hidden then
        if _save_pending then flush_save(false); end
        if perf_f0 and perf.on then perf_frame_done(perf_now() - perf_f0); end
        return;
    end

    -- Codex scrollbar colors for every window drawn below; popped after
    -- the config window so nothing outside Codex picks them up.
    local scroll_pushed = ui_scroll_colors_push();

    -- Module-rendered windows. Each gates its own visibility internally.
    -- Per-module kill switches (cfg.<mod>_disabled) skip the render call
    -- entirely so the disabled module does zero work each frame.
    if not cfg.worldtime_disabled then timed('render', 'WorldTime', WorldTime.render);    end
    -- Weather-change popup is independent of the World Time window, so it
    -- renders even when that window is closed (still gated by the module
    -- kill switch and its own cfg.show_weather_change toggle).
    if not cfg.worldtime_disabled then timed('render', 'Weather banner', WorldTime.render_weather_popup); end
    -- Day-change banner: independent of the World Time window, same as the
    -- weather popup. Gated by the module kill switch and its own toggles.
    if not cfg.worldtime_disabled then timed('render', 'Day banner', WorldTime.render_day_popup); end
    -- Light day warning (last real minute of Lightsday): same rules as above.
    if not cfg.worldtime_disabled then timed('render', 'Light warning', WorldTime.render_light_warning); end
    if not cfg.fishing_disabled   then timed('render', 'Fishing', Fishing.render);      end
    if not cfg.limbus_disabled    then timed('render', 'Limbus', Limbus.render);       end
    if not cfg.limbus_disabled    then timed('render', 'Limbus checklist', Limbus.render_mini_checklist); end
    if not cfg.limbus_disabled    then timed('render', 'Vortex banner', Limbus.render_vortex_popup); end
    if not cfg.nm_disabled        then timed('render', 'SkyTracker', SkyTracker.render);end
    if not cfg.schedules_disabled then timed('render', 'Schedules', Schedules.render);    end
    if not cfg.dynasea_disabled   then timed('render', 'DynaSea', DynaSea.render);      end
    if not cfg.renkei_disabled    then timed('render', 'Renkei', report_pcall, 'Renkei', Renkei.render); end
    if not cfg.autolockstyle_disabled then timed('render', 'AutoLockStyle', AutoLockStyle.render); end

    -- Codex-owned windows (the unified config menu). Run under pcall only
    -- so the scrollbar colors are always popped; the error is re-raised
    -- unchanged so it still shows up exactly as before.
    local ok, err = timed('render', 'Config window', render_config);
    if scroll_pushed > 0 then imgui.PopStyleColor(scroll_pushed); end
    -- Deferred saves (helpers.request_save), at most once per second.
    if _save_pending then flush_save(false); end
    if perf_f0 and perf.on then perf_frame_done(perf_now() - perf_f0); end
    if not ok then error(err, 0); end
end);