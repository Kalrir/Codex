--[[
* WorldTime - Vana'diel clock with day strip, moon phase, and weather.
* Module loaded by Codex. Reads cfg/vt directly from the host (so the
* existing field names like cfg.show_moon_icon, vt.is_open, vt.cfg_*
* keep working). Shared helpers (is_menu_open, get_vana_time,
* get_weather, etc.) come from host.helpers.
*
* Image textures (vt.textures, vt.moon_textures) are still loaded by
* the host on zone-in via load_icons(); we just read them out of vt.
--]]

local imgui   = require 'imgui'

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { 0.22, 0.20, 0.28, 0.85 },  -- 1
    { 0.18, 0.16, 0.24, 1.00 },  -- 2
    { 0.16, 0.18, 0.26, 1.00 },  -- 3
    { 0.24, 0.28, 0.42, 1.00 },  -- 4
    { 0.32, 0.38, 0.58, 1.00 },  -- 5
    { 0.20, 0.20, 0.28, 1.0 },  -- 6
    { 4.0, 2.0 },  -- 7
    { 2.0, 2.0 },  -- 8
    { 0.0, 0.0 },  -- 9
}
local scaling = require 'scaling'
local ffi     = require 'ffi'

local M = {}

------------------------------------------------------------
-- HOST BINDINGS (assigned in M.init)
-- Declared up here (rather than only near M.init) so the weather-change
-- sound helper below closes over cfg/vt as upvalues instead of globals.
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
-- WEATHER-CHANGE SOUND
-- Plays a short WAV whenever the zone weather actually changes (and when
-- the config Test button is pressed), at a user-adjustable volume.
--
-- Volume is applied per-sound by scaling the WAV's own PCM samples in a
-- private in-memory copy and playing that copy with PlaySound(SND_MEMORY).
-- We deliberately do NOT use waveOutSetVolume: that changes the whole
-- waveOut device's volume and bleeds into other game audio. Scaling only
-- our buffer leaves every other sound in the game untouched.
--
-- Sound files are <addon>\sounds\*.wav. Supported for scaling:
-- 8/16-bit PCM and 32-bit float, any channel count (the file's own header
-- is preserved; only the sample bytes are attenuated). If the file can't
-- be read/parsed, we fall back to playing it at full volume by filename
-- (still never touching device volume). If winmm can't bind or the file
-- is missing, playback is silently skipped. Volume is
-- cfg.weather_sound_volume, an integer 0..100; 0 mutes.
------------------------------------------------------------

-- Bind winmm.dll lazily/safely so a load failure can never break the
-- module. _winmm stays nil if anything goes wrong.
local _winmm = nil
do
    local ok = pcall(function()
        ffi.cdef[[
            int __stdcall PlaySoundA(const char* pszSound, void* hmod, unsigned int fdwSound);
        ]]
    end)
    if ok then
        local loaded, lib = pcall(ffi.load, 'winmm')
        if loaded then _winmm = lib end
    end
end

local SND_ASYNC     = 0x0001
local SND_NODEFAULT = 0x0002
local SND_MEMORY    = 0x0004
local SND_FILENAME  = 0x00020000

-- Generic per-sound player. Each instance owns its own parsed/cached WAV
-- state so multiple cues (weather change, day change, ...) can coexist
-- without sharing buffers. Per-instance behavior is identical to the old
-- single weather player: read the WAV once, walk its RIFF chunks, and on
-- play(vol) refresh a private scratch image, attenuate the samples in place
-- by the 0..100 volume, then hand that copy to PlaySound(SND_MEMORY) so the
-- device/global volume is never touched. 8/16-bit PCM and 32-bit float are
-- scalable; anything else falls back to full-volume filename playback.

-- Little-endian readers over a 1-based Lua string.
local function _u16(s, i) return s:byte(i) + s:byte(i + 1) * 256 end
local function _u32(s, i)
    return s:byte(i) + s:byte(i + 1) * 256
         + s:byte(i + 2) * 65536 + s:byte(i + 3) * 16777216
end

-- make_sound('tower_bell.wav') -> { play = function(vol) ... end, ready = function() ... end }
-- relwav is a filename under <addon>\sounds\.
local function make_sound(relwav)
    local s = {
        path = nil, loaded = false, ok = false,
        raw = nil, size = 0, dpos = 0, dlen = 0,
        bits = 0, fmt = 0, buf = nil,
    }

    -- Read the WAV once and walk its RIFF chunks to locate 'fmt ' and 'data',
    -- skipping any others (e.g. 'LIST'). Never throws; leaves s.ok=false on
    -- any problem.
    local function load()
        s.loaded = true
        s.ok     = false

        if s.path == nil and addon and addon.path then
            s.path = addon.path .. 'sounds\\' .. relwav
        end
        if not s.path then return end

        local f = io.open(s.path, 'rb')
        if not f then return end
        local raw = f:read('*a'); f:close()
        if not raw or #raw < 44 then return end
        if raw:sub(1, 4) ~= 'RIFF' or raw:sub(9, 12) ~= 'WAVE' then return end

        local n         = #raw
        local pos       = 13          -- 1-based index just past 'WAVE'
        local fmt_found = false
        local data_pos, data_len

        while pos + 8 <= n + 1 do
            local cid  = raw:sub(pos, pos + 3)
            local sz   = _u32(raw, pos + 4)
            local body = pos + 8
            if cid == 'fmt ' and sz >= 16 then
                s.fmt  = _u16(raw, body)          -- audioFormat
                s.bits = _u16(raw, body + 14)     -- bitsPerSample
                fmt_found = true
            elseif cid == 'data' then
                data_pos = body                   -- 1-based
                data_len = sz
            end
            pos = body + sz + (sz % 2)            -- next chunk (word-aligned)
        end

        if not fmt_found or not data_pos then return end
        if data_pos - 1 + data_len > n then data_len = n - (data_pos - 1) end
        if data_len <= 0 then return end

        s.raw  = raw
        s.size = n
        s.dpos = data_pos - 1                     -- 0-based for ffi math
        s.dlen = data_len
        s.buf  = ffi.new('uint8_t[?]', n)         -- persistent full-file image
        ffi.copy(s.buf, raw, n)

        s.ok = (s.fmt == 1 and (s.bits == 16 or s.bits == 8))
            or (s.fmt == 3 and s.bits == 32)
    end

    -- Play at volume vol (0..100). No-ops when winmm is unavailable, the file
    -- is missing, or vol <= 0.
    local function play(vol)
        if not _winmm then return end
        if vol == nil then vol = 50 end
        if vol <= 0 then return end            -- muted: skip playback entirely
        if vol > 100 then vol = 100 end

        if not s.loaded then load() end

        -- Fallback: unreadable or an exotic format we can't attenuate. Play it
        -- at full volume by filename rather than not at all -- this still never
        -- alters any device/global volume.
        if not s.ok or not s.buf then
            if s.path and ashita and ashita.fs and ashita.fs.exists(s.path) then
                pcall(function()
                    _winmm.PlaySoundA(s.path, nil,
                        bit.bor(SND_ASYNC, SND_FILENAME, SND_NODEFAULT))
                end)
            end
            return
        end

        -- Refresh the scratch image from the pristine bytes, then attenuate the
        -- sample region in place. Only our private copy is touched.
        ffi.copy(s.buf, s.raw, s.size)

        local gain = vol / 100
        if gain < 1.0 then                     -- gain == 1.0 needs no scaling
            local base = s.dpos
            local dlen = s.dlen
            if s.fmt == 1 and s.bits == 16 then
                local p     = ffi.cast('int16_t*', s.buf + base)
                local count = math.floor(dlen / 2)
                for i = 0, count - 1 do
                    p[i] = p[i] * gain
                end
            elseif s.fmt == 1 and s.bits == 8 then
                -- 8-bit PCM is unsigned, centered on 128.
                local p = s.buf + base
                for i = 0, dlen - 1 do
                    local v = (p[i] - 128) * gain + 128
                    if v < 0 then v = 0 elseif v > 255 then v = 255 end
                    p[i] = v
                end
            elseif s.fmt == 3 and s.bits == 32 then
                local p     = ffi.cast('float*', s.buf + base)
                local count = math.floor(dlen / 4)
                for i = 0, count - 1 do
                    p[i] = p[i] * gain
                end
            end
        end

        pcall(function()
            _winmm.PlaySoundA(ffi.cast('const char*', s.buf), nil,
                bit.bor(SND_ASYNC, SND_MEMORY, SND_NODEFAULT))
        end)
    end

    return { play = play, ready = function() return s.ok end }
end

-- One player per file name, kept for the whole session: PlaySound reads from
-- the player's buffer while the sound plays, so it must not be collected.
local _players = {}
local function play_sound_file(name, vol)
    if type(name) ~= 'string' or name == '' then return end
    local p = _players[name]
    if not p then
        p = make_sound(name)
        _players[name] = p
    end
    p.play(vol)
end
M.play_sound_file = play_sound_file

-- The .wav files in <addon>\sounds, for the Sound File dropdowns:
-- { files = { 'tower_bell.wav', ... }, labels = { 'Tower Bell##tower_bell.wav', ... },
--   name = { [file] = 'Tower Bell' } }. Read from disk on first use and again
-- each time a dropdown opens (refresh = true), so new files show up at once.
local _sound_list = nil
function M.sound_list(refresh)
    if _sound_list and not refresh then return _sound_list end
    local list = { files = {}, labels = {}, name = {} }
    local ok, found = pcall(function()
        return ashita.fs.get_directory(addon.path .. 'sounds\\', '.*')
    end)
    if ok and type(found) == 'table' then
        for _, f in pairs(found) do
            if type(f) == 'string' and f:lower():match('%.wav$') then
                list.files[#list.files + 1] = f
            end
        end
    end
    table.sort(list.files, function(a, b) return a:lower() < b:lower() end)
    for i, f in ipairs(list.files) do
        local n = f:sub(1, -5):gsub('_', ' '):gsub('(%a)(%w*)', function(c, rest) return c:upper() .. rest end)
        list.name[f]   = n
        list.labels[i] = n .. '##' .. f
    end
    -- A file that was missing or unreadable before may be fine now.
    if refresh then
        for name, p in pairs(_players) do
            if not p.ready() then _players[name] = nil end
        end
    end
    _sound_list = list
    return list
end

-- Weather, day-change and Lightsday sounds: the file picked in the config
-- window (cfg.*_sound_file) at that alert's own volume (0..100).
local function play_weather_sound()
    if not cfg then return end
    play_sound_file(cfg.weather_sound_file, cfg.weather_sound_volume)
end
local function play_day_sound()
    if not cfg then return end
    play_sound_file(cfg.day_sound_file, cfg.day_sound_volume)
end

------------------------------------------------------------
-- WORLD TIME CONSTANTS  (private to module)
------------------------------------------------------------
M.DAYS = {
    [0] = { name='Firesday',     short='Fire',  r=1.00, g=0.33, b=0.13, icon='firesday'     },
    [1] = { name='Earthsday',    short='Earth', r=0.78, g=0.56, b=0.29, icon='earthsday'    },
    [2] = { name='Watersday',    short='Water', r=0.23, g=0.50, b=0.91, icon='watersday'    },
    [3] = { name='Windsday',     short='Wind',  r=0.38, g=0.78, b=0.19, icon='windsday'     },
    [4] = { name='Iceday',       short='Ice',   r=0.50, g=0.80, b=0.94, icon='iceday'       },
    [5] = { name='Lightningday', short='Ltng',  r=0.75, g=0.50, b=0.94, icon='lightningday' },
    [6] = { name='Lightsday',    short='Light', r=0.94, g=0.95, b=1.00, icon='lightsday'    },
    [7] = { name='Darksday',     short='Dark',  r=0.63, g=0.31, b=0.85, icon='darksday'     },
}
local DAYS = M.DAYS

M.MOON_ICONS = {
    ['New Moon']        = 'moon_new',
    ['Waxing Crescent'] = 'moon_waxing_crescent',
    ['First Quarter']   = 'moon_first_quarter',
    ['Waxing Gibbous']  = 'moon_waxing_gibbous',
    ['Full Moon']       = 'moon_full',
    ['Waning Gibbous']  = 'moon_waning_gibbous',
    ['Last Quarter']    = 'moon_last_quarter',
    ['Waning Crescent'] = 'moon_waning_crescent',
}

local WEATHER_STRINGS = T{
    [0]='Clear',     [1]='Sunshine', [2]='Clouds',  [3]='Fog',
    [4]='Fire',      [5]='Fire x2',  [6]='Water',   [7]='Water x2',
    [8]='Earth',     [9]='Earth x2', [10]='Wind',   [11]='Wind x2',
    [12]='Ice',      [13]='Ice x2',  [14]='Thunder',[15]='Thunder x2',
    [16]='Light',    [17]='Light x2',[18]='Dark',   [19]='Dark x2',
}

local WEATHER_COLORS = {
    [0]={0.55,0.58,0.62}, [1]={0.95,0.90,0.50},
    [2]={0.65,0.70,0.80}, [3]={0.70,0.75,0.70},
    [4]={1.00,0.33,0.13}, [5]={1.00,0.33,0.13},
    [6]={0.23,0.50,0.91}, [7]={0.23,0.50,0.91},
    [8]={0.78,0.56,0.29}, [9]={0.78,0.56,0.29},
    [10]={0.38,0.78,0.19},[11]={0.38,0.78,0.19},
    [12]={0.50,0.80,0.94},[13]={0.50,0.80,0.94},
    [14]={0.75,0.50,0.94},[15]={0.75,0.50,0.94},
    [16]={0.94,0.95,1.00},[17]={0.94,0.95,1.00},
    [18]={0.63,0.31,0.85},[19]={0.63,0.31,0.85},
}

------------------------------------------------------------
-- WEATHER CHANGE POPUP
-- Center-screen announcement shown when the zone weather changes.
-- The label and color are produced by weather_display() below, the same
-- helper the World Time weather row uses, so the popup always matches
-- exactly what the UI shows for a given weather id.
------------------------------------------------------------

-- Single source of truth for how a weather id is labeled/colored. Used by
-- both the World Time weather row and the change popup so they stay in sync.
-- Mirrors the UI's rule: ids 0-1 (Clear/Sunshine) read as 'None'.
local function weather_display(wid)
    local text = (wid <= 1) and 'None' or (WEATHER_STRINGS[wid] or 'Unknown')
    local col  = (wid <= 1) and WEATHER_COLORS[0] or (WEATHER_COLORS[wid] or WEATHER_COLORS[0])
    return text, col
end

-- Popup banner text. Clear/Sunshine (ids 0-1) read "No Weather Detected";
-- everything else is "<Weather> Weather Detected", e.g. "Clouds Weather Detected".
local function weather_popup_text(wid)
    if wid <= 1 then return 'No Weather Detected' end
    return (WEATHER_STRINGS[wid] or 'Unknown') .. ' Weather Detected'
end

-- Hold at full opacity for at least 3s, then fade out over 1s.
local WW_HOLD_SECS  = 3.0
local WW_FADE_SECS  = 1.0
local WW_TEXT_SCALE = 2.2   -- popup text size relative to the base font

-- After a zone transition the new zone's weather settles a moment later
-- (vt.weather only refreshes ~once/second), and vt.zoning has usually
-- already cleared by then -- so that settle could still fire the alert.
-- We suppress the SOUND for a short grace window past the end of zoning.
local WW_ZONE_GRACE_SECS = 3.0

-- Popup runtime state (module-private)
local _ww_prev    = nil     -- last seen weather id (nil = not yet synced)
local _ww_active  = false    -- popup currently showing/fading
local _ww_start   = 0        -- os.clock() when the popup was triggered
local _ww_text    = ''
local _ww_r, _ww_g, _ww_b = 1, 1, 1
local _ww_force    = false   -- true when the popup was triggered by the Test button
local _ww_test_idx = -1      -- last weather id shown by the test cycler
local _ww_zone_grace = 0     -- os.clock() until which the sound stays suppressed

------------------------------------------------------------
-- PERFORMANCE: pre-allocated reusable tables
------------------------------------------------------------
local _dummy             = { 0, 0 }
local _cached_font       = nil
local _cached_scale_key  = ''
local _cached_time_col   = 0

------------------------------------------------------------
-- (Host bindings cfg/vt/helpers/settings are declared near the top of
--  this file so play_weather_sound can close over them.)
------------------------------------------------------------

local function pad2(n) return string.format('%02d', n) end

------------------------------------------------------------
-- MAP POSITION  -- e.g. "(F-5)" on the far right of the day row.
--
-- The grid square is asked of the game client itself through the <pos>
-- text placeholder, so it is always identical to what the in-game map
-- shows (multi-floor maps included) without shipping any map data.
-- We queue "/echo CodexPos: <pos>", catch the echoed line in text_in,
-- keep the grid string, and block the line so it never reaches the log.
--
-- Queries are sparse: only after the player has moved POS_MOVE_YALMS
-- (at most one every POS_MIN_INTERVAL s), once after each zone-in
-- (after POS_ZONE_SETTLE s), and a slow retry while the position is
-- unknown (zones without a map). Nothing heavy happens in text_in; it
-- just stores a string.
------------------------------------------------------------
local POS_TAG          = 'CodexPos:'
local POS_MOVE_YALMS   = 3.0
local POS_MIN_INTERVAL = 2.0
local POS_RETRY_SECS   = 30.0   -- retry cadence while the grid is unknown
local POS_TIMEOUT_SECS = 5.0    -- give up waiting for an echo (cutscene, etc.)
local POS_ZONE_SETTLE  = 4.0

local _pos = {
    text        = nil,   -- 'F-5' once known
    pending_at  = nil,   -- os.clock() of the outstanding query
    last_query  = 0,
    next_ok     = 0,
    lx = nil, ly = nil, lz = nil,  -- player xyz at the last query
    na          = false, -- no map here (Mog House etc.): the echo came back as a literal "<pos>"
}
local _pos_right_edge = 0  -- widest non-position row last frame (window-relative)

local function pos_reset(settle)
    _pos.text       = nil
    _pos.na         = false   -- every zone gets a fresh check (leaving the Mog House, etc.)
    _pos.pending_at = nil
    _pos.lx, _pos.ly, _pos.lz = nil, nil, nil
    if settle then _pos.next_ok = os.clock() + settle end
end

local function player_xyz()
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

local function poll_position()
    if vt.zoning then return end
    local now = os.clock()
    if _pos.pending_at then
        if now - _pos.pending_at < POS_TIMEOUT_SECS then return end
        _pos.pending_at = nil   -- echo never came back; allow a retry
    end
    if now < _pos.next_ok then return end

    local ok, x, y, z = pcall(player_xyz)
    if not ok or not x then return end

    local moved = true
    if _pos.lx then
        local dx, dy, dz = x - _pos.lx, y - _pos.ly, z - _pos.lz
        moved = (dx * dx + dy * dy + dz * dz) >= POS_MOVE_YALMS * POS_MOVE_YALMS
    end
    -- Where there is no map (N/A), walking around will not change that, so
    -- only the slow retry applies; a zone change resets it via pos_reset.
    if _pos.na or not moved then
        if _pos.text then return end
        if now - _pos.last_query < POS_RETRY_SECS then return end
    end

    _pos.lx, _pos.ly, _pos.lz = x, y, z
    _pos.last_query = now
    _pos.next_ok    = now + POS_MIN_INTERVAL
    _pos.pending_at = now
    pcall(function()
        AshitaCore:GetChatManager():QueueCommand(1, '/echo ' .. POS_TAG .. ' <pos>')
    end)
end

-- For the config tab: what the position readout is doing right now.
-- Returns state, text: 'ok', 'F-5' | 'na' | 'asking' | 'unknown'.
function M.position_status()
    if _pos.na then return 'na', nil end
    if _pos.text then return 'ok', _pos.text end
    if _pos.pending_at then return 'asking', nil end
    return 'unknown', nil
end

local function pos_display()
    if _pos.na then return '(N/A)' end
    if _pos.text then return '(' .. _pos.text .. ')' end
    return '(--)'
end

------------------------------------------------------------
-- M.render -- main world time window. Body lifted verbatim from the
-- original render_window() so layout matches exactly. Only the
-- bindings were rerouted: cfg/vt come from host, is_menu_open() comes
-- from host.helpers, and settings is bound at init().
------------------------------------------------------------
-- World Time row text helper, defined once instead of as a new closure
-- every frame. M.render sets wt_dt each frame; wt_dt.frame_right collects
-- the widest measured row (used to right-align the map position).
local wt_dt = { dl = nil, font = nil, fs = 0, mul = 1, win_x0 = 0, frame_right = 0 }
local wt_dt_p, wt_dt_d = { 0, 0 }, { 0, 0 }

-- Packed colour of r, g, b, a as ImGui's own GetColorU32 would make it, without
-- the call into ImGui. wt_alpha is the style's alpha, read once a frame.
local wt_alpha = 1.0
local function pack_byte(v)
    if v <= 0 then return 0 end
    if v >= 1 then return 255 end
    return math.floor(v * 255 + 0.5)
end
local function pack_color(r, g, b, a)
    return pack_byte(a * wt_alpha) * 16777216 + pack_byte(b) * 65536
        + pack_byte(g) * 256 + pack_byte(r)
end

-- Text widths, one slot per text drawn in a frame, measured again only when
-- that slot's text or the font size changes.
local wt_width = { n = 0, base = nil, text = {}, w = {} }
local function text_width(text)
    local c = wt_width
    local n = c.n + 1
    c.n = n
    if c.text[n] ~= text then
        c.text[n] = text
        c.w[n]    = imgui.CalcTextSize(text)
    end
    return c.w[n]
end
local function wt_draw_text(text, cr, cg, cb, ca, row_h, no_measure)
    local st = wt_dt
    local fs = st.fs
    row_h = row_h or fs
    local tx, ty = imgui.GetCursorScreenPos()
    local offset_y = math.max(0, (row_h - fs) * 0.5)
    wt_dt_p[1] = tx; wt_dt_p[2] = ty + offset_y
    st.dl:AddText(st.font, fs, wt_dt_p, pack_color(cr, cg, cb, ca), text)
    local tw = text_width(text)
    wt_dt_d[1] = tw * st.mul; wt_dt_d[2] = row_h
    imgui.Dummy(wt_dt_d)
    if not no_measure then
        local r = tx + wt_dt_d[1] - st.win_x0
        if r > st.frame_right then st.frame_right = r end
    end
end

-- Row text that changes at most once a second, rebuilt only when its
-- input changes instead of being formatted every frame.
local _txt = { vana_h = nil, vana_m = nil, vana_s = nil, vana = '',
               earth_t = nil, earth = '', moon_p = nil, moon_n = nil, moon = '' }
local STRIP_IDS = {}
for i = 0, 7 do STRIP_IDS[i] = '##strip' .. i end

local function vana_text()
    if _txt.vana_s ~= vt.ss or _txt.vana_m ~= vt.mm or _txt.vana_h ~= vt.hh then
        _txt.vana_h, _txt.vana_m, _txt.vana_s = vt.hh, vt.mm, vt.ss
        _txt.vana = string.format('%s:%s:%s', pad2(vt.hh), pad2(vt.mm), pad2(vt.ss))
    end
    return _txt.vana
end

local function earth_text()
    local t = os.time()
    if t ~= _txt.earth_t then
        _txt.earth_t = t
        _txt.earth = os.date('%H:%M:%S', t)
    end
    return _txt.earth
end

local function moon_text()
    if _txt.moon_p ~= vt.moon_pct or _txt.moon_n ~= vt.moon_phase then
        _txt.moon_p, _txt.moon_n = vt.moon_pct, vt.moon_phase
        _txt.moon = string.format('%s (%d%%)', vt.moon_phase, vt.moon_pct)
    end
    return _txt.moon
end

-- The day strip as one invisible button and plain draw-list calls (local speed
-- patch): the same boxes, border and icons as eight styled buttons, for about a
-- quarter of the calls into ImGui. Returns false, having drawn nothing, when an
-- icon is missing; the caller then draws the buttons as before.
local STRIP_GAP = 4
local _strip_uv0, _strip_uv1, _strip_size = { 0, 0 }, { 1, 1 }, { 0, 0 }
-- The boxes' corners and colours, worked out again only when the strip has
-- moved, or its size, the style's alpha or its frame border has changed.
local _strip = { p1 = {}, p2 = {}, idle = {}, idle_icon = {}, active = {}, active_icon = {}, ring = {} }
local function strip_layout(x0, y0, size, edge)
    local s = _strip
    if s.x ~= x0 or s.y ~= y0 or s.size ~= size then
        s.x, s.y, s.size = x0, y0, size
        for i = 0, 7 do
            local x = x0 + i * (size + STRIP_GAP)
            s.p1[i] = { x, y0 }
            s.p2[i] = { x + size, y0 + size }
        end
    end
    if s.alpha ~= wt_alpha or s.edge ~= edge then
        s.alpha, s.edge = wt_alpha, edge
        local k = _K[1]
        s.edge_col = pack_color(k[1], k[2], k[3], k[4])
        for i = 0, 7 do
            local day     = DAYS[i]
            local r, g, b = day.r, day.g, day.b
            s.idle[i]        = pack_color(r * 0.10, g * 0.10, b * 0.10, 0.40)
            s.idle_icon[i]   = pack_color(r, g, b, 0.28)
            s.active[i]      = pack_color(r * 0.30, g * 0.30, b * 0.30, 0.90)
            s.active_icon[i] = pack_color(r, g, b, 1.0)
            s.ring[i]        = pack_color(r, g, b, 0.85)
        end
    end
    return s
end
local function draw_strip_fast(dl, style, size)
    if dl == nil then return false end
    for i = 0, 7 do
        if vt.textures[i] == nil then return false end
    end

    local x0, y0 = imgui.GetCursorScreenPos()
    _strip_size[1] = 8 * size + 7 * STRIP_GAP
    _strip_size[2] = size
    imgui.InvisibleButton('##strip', _strip_size)

    local hovered_day, held = nil, false
    if imgui.IsItemHovered() then
        local offset = imgui.GetMousePos() - x0
        local slot   = math.floor(offset / (size + STRIP_GAP))
        if slot >= 0 and slot <= 7 and offset - slot * (size + STRIP_GAP) < size then
            hovered_day = slot
            held        = imgui.IsItemActive()
        end
    end

    -- The style's own frame border is what the seven other days get.
    local edge = style.FrameBorderSize or 0
    local s = strip_layout(x0, y0, size, edge)
    for i = 0, 7 do
        local p1, p2 = s.p1[i], s.p2[i]
        local active = (i == vt.day_index)

        local back = active and s.active[i] or s.idle[i]
        if i == hovered_day then
            local day   = DAYS[i]
            local m, a  = 0.35, 0.9
            if held then m, a = 0.45, 1.0 end
            back = pack_color(day.r * m, day.g * m, day.b * m, a)
        end
        dl:AddRectFilled(p1, p2, back, 10.0)

        local col = active and s.active_icon[i] or s.idle_icon[i]
        if active then
            dl:AddRect(p1, p2, s.ring[i], 10.0, 0, 1.5)
            dl:AddRectFilled(p1, p2, col, 6)
        elseif edge > 0 then
            dl:AddRect(p1, p2, s.edge_col, 10.0, 0, edge)
        end
        dl:AddImage(vt.textures[i].ptr, p1, p2, _strip_uv0, _strip_uv1, col)
    end

    if hovered_day then
        local day = DAYS[hovered_day]
        imgui.BeginTooltip()
        imgui.PushStyleColor(ImGuiCol_Text, { day.r, day.g, day.b, 1.0 })
        imgui.Text(day.name)
        imgui.PopStyleColor(1)
        imgui.EndTooltip()
    end
    return true
end

function M.render()
    if not cfg or not vt then return end
    -- ImGui's native X close button writes vt.is_open[1] = false. Persist
    -- that into cfg.show_world_time so the choice survives zone-ins
    -- (which otherwise re-bootstrap the window from cfg).
    -- Skip when vt.zoning is true: the addon hides the window during zone
    -- transitions, and that transient hide must not be misread as the user
    -- clicking X.
    if not vt.zoning and not vt.is_open[1] and cfg.show_world_time ~= false then
        cfg.show_world_time = false
        settings.save()
    end
    if not vt.is_open[1] then return end

    -- Hide when in-game menu is open
    if cfg.hide_on_menu and helpers.is_menu_open() then return end
    if cfg.hide_on_chat_expanded and helpers.is_chat_expanded() then return end

    local scale      = 1.0  -- UI scale removed; font_scale handles all sizing now
    local padding    = { 10.0 * scale, 8.0 * scale }
    local spacing    = { 6.0 * scale, 4.0 * scale }
    local ICON_SIZE_SM = math.floor(cfg.strip_icon_size * scale)

    if vt.first_draw then
        imgui.SetNextWindowPos({ cfg.win_x, cfg.win_y }, ImGuiCond_Always)
        vt.first_draw = false
    end

    local flags = bit.bor(
        ImGuiWindowFlags_NoScrollbar,
        ImGuiWindowFlags_AlwaysAutoResize,
        ImGuiWindowFlags_NoFocusOnAppearing,
        cfg.lock_ui and ImGuiWindowFlags_NoMove or 0
    )

    imgui.PushStyleColor(ImGuiCol_WindowBg, { cfg.bg_color_r, cfg.bg_color_g, cfg.bg_color_b, cfg.bg_color_a })
    imgui.PushStyleColor(ImGuiCol_Border,   _K[1])
    imgui.PushStyleColor(ImGuiCol_TitleBg,          _K[2])
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    _K[2])
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, _K[2])
    -- Button colors (also style the X close button's hover circle).
    -- The day-strip buttons push their own colors locally and override these.
    imgui.PushStyleColor(ImGuiCol_Button,           _K[3])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,    _K[4])
    imgui.PushStyleColor(ImGuiCol_ButtonActive,     _K[5])
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,  5.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,   padding)
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,     spacing)

    -- Capture Begin's return into a local. Begin returns false when the
    -- window is collapsed -- but we still want the gear icon to render on
    -- the title bar in that case, so we draw the gear unconditionally and
    -- gate only the body content behind `visible`. imgui.End() at the
    -- bottom of this function is already unconditional, so the call pair
    -- stays balanced. The gear helper only uses GetWindowPos/Size,
    -- GetFrameHeight, GetMousePos, and the window draw list -- all of
    -- which remain valid for a collapsed window.
    local visible = imgui.Begin('World Time###WorldTime_codex', vt.is_open, flags)

    helpers.draw_titlebar_gear('wt', scale, function()
        vt.config_open[1] = not vt.config_open[1]
        vt.cfg_tab = 1
    end)

    if visible then
        local show_pos = cfg.show_position and cfg.show_vana_day
        if show_pos then poll_position() end
        local win_x0   = imgui.GetWindowPos()
        -- widest row this frame, excluding the position text: wt_dt.frame_right

        local d        = DAYS[vt.day_index]
        local tex      = vt.textures[vt.day_index]
        local moon_tex = vt.moon_textures[vt.moon_phase]

        imgui.BeginGroup()

        if _cached_font == nil then
            _cached_font = imgui.GetFont()
        end
        local dl   = imgui.GetWindowDrawList()
        local font = _cached_font

        local base_font  = imgui.GetTextLineHeight()
        local icon_size  = base_font * cfg.icon_scale * scale
        local moon_size  = base_font * cfg.moon_icon_scale * scale
        local fs         = cfg.font_scale * base_font * scale

        local style = imgui.GetStyle()
        wt_alpha = style.Alpha or 1.0
        wt_width.n = 0
        if wt_width.base ~= base_font then
            wt_width.base = base_font
            wt_width.text = {}
        end

        local any_icon_shown = (cfg.show_vana_day and cfg.show_day_icon) or
                               (cfg.show_moon and cfg.show_moon_icon)
        local icon_col_w = any_icon_shown and (icon_size + 4 * scale) or 0

        local scale_key = cfg.font_scale .. ',' .. cfg.icon_scale
                       .. ',' .. tostring(any_icon_shown)
        if scale_key ~= _cached_scale_key then
            local day_label_w,     _ = imgui.CalcTextSize('Lightningday:')
            local earth_label_w,   _ = imgui.CalcTextSize('Earth Time:')
            local moon_label_w,    _ = imgui.CalcTextSize('Moon Phase:')
            local weather_label_w, _ = imgui.CalcTextSize('Weather:')
            local longest_w = math.max(day_label_w, earth_label_w, moon_label_w, weather_label_w) * cfg.font_scale * scale
            _cached_time_col  = icon_col_w + longest_w + 6 * scale
            _cached_scale_key = scale_key
        end
        local time_col = _cached_time_col

        wt_dt.dl, wt_dt.font, wt_dt.fs = dl, font, fs
        wt_dt.mul, wt_dt.win_x0, wt_dt.frame_right = cfg.font_scale * scale, win_x0, 0
        local draw_text = wt_draw_text

        -- Line 1: [day icon] Dayname: HH:MM:SS
        if cfg.show_vana_day then
            local row1_h = math.max(cfg.show_day_icon and icon_size or 0, fs)
            if cfg.show_day_icon then
                local ix, iy = imgui.GetCursorScreenPos()
                _dummy[1] = icon_size; _dummy[2] = row1_h
                imgui.Dummy(_dummy)
                if tex ~= nil then
                    local icon_oy = math.max(0, (row1_h - icon_size) * 0.5)
                    dl:AddImage(tex.ptr, {ix, iy+icon_oy}, {ix+icon_size, iy+icon_oy+icon_size})
                end
                imgui.SameLine(0, 4)
            elseif icon_col_w > 0 then
                _dummy[1] = icon_col_w; _dummy[2] = row1_h
                imgui.Dummy(_dummy)
                imgui.SameLine(0, 0)
            end
            if not d.label then d.label = d.name .. ':' end
            draw_text(d.label, d.r*0.95, d.g*0.95, d.b*0.95, 1.0, row1_h)
            imgui.SameLine(time_col, 0)
            draw_text(vana_text(), d.r, d.g, d.b, 1.0, row1_h)

            -- Map position, pushed to the far right edge of the widest row
            -- (measured last frame), but never closer than `gap` to the time.
            if show_pos then
                local ptxt   = pos_display()
                local ptw    = text_width(ptxt)
                local pw     = ptw * cfg.font_scale * scale
                imgui.SameLine(0, 0)
                local cx     = imgui.GetCursorScreenPos()
                local gap    = 14 * scale
                local target = math.max(cx + gap, win_x0 + _pos_right_edge - pw)
                imgui.SameLine(0, target - cx)
                draw_text(ptxt, 0.80, 0.84, 0.92, 1.0, row1_h, true)
            end
        end

        if cfg.show_earth_time then
            if icon_col_w > 0 then
                _dummy[1] = icon_col_w; _dummy[2] = fs
                imgui.Dummy(_dummy)
                imgui.SameLine(0, 0)
            end
            draw_text('Earth Time:', 0.65, 0.78, 0.92, 1.0)
            imgui.SameLine(time_col, 0)
            draw_text(earth_text(), 0.55, 0.70, 0.85, 1.0)
        end

        if cfg.show_weather then
            local wid  = vt.weather
            local wstr, wc = weather_display(wid)
            if icon_col_w > 0 then
                _dummy[1] = icon_col_w; _dummy[2] = fs
                imgui.Dummy(_dummy)
                imgui.SameLine(0, 0)
            end
            draw_text('Weather:', wc[1], wc[2], wc[3], 1.0)
            imgui.SameLine(time_col, 0)
            draw_text(wstr, wc[1], wc[2], wc[3], 1.0)
        end

        if cfg.show_moon then
            local row3_h = math.max(cfg.show_moon_icon and moon_size or 0, fs)
            if cfg.show_moon_icon then
                local mx, my = imgui.GetCursorScreenPos()
                _dummy[1] = moon_size; _dummy[2] = row3_h
                imgui.Dummy(_dummy)
                if moon_tex ~= nil then
                    local icon_oy = math.max(0, (row3_h - moon_size) * 0.5)
                    dl:AddImage(moon_tex.ptr, {mx, my+icon_oy}, {mx+moon_size, my+icon_oy+moon_size})
                end
                imgui.SameLine(0, 4)
            elseif icon_col_w > 0 then
                _dummy[1] = icon_col_w; _dummy[2] = row3_h
                imgui.Dummy(_dummy)
                imgui.SameLine(0, 0)
            end
            draw_text('Moon Phase:', 0.88, 0.84, 0.72, 1.0, row3_h)
            imgui.SameLine(time_col, 0)
            draw_text(moon_text(), 0.88, 0.84, 0.72, 1.0, row3_h)
        end

        imgui.EndGroup()

        imgui.PushStyleColor(ImGuiCol_Separator, _K[6])
        imgui.Separator()
        imgui.PopStyleColor(1)

        -- Day strip
        if cfg.show_strip then
            imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,   _K[7])
            imgui.PushStyleVar(ImGuiStyleVar_FrameRounding, 10.0)
            imgui.PushStyleVar(ImGuiStyleVar_FramePadding,  _K[8])

            local drawList = imgui.GetWindowDrawList()
            if not draw_strip_fast(drawList, style, ICON_SIZE_SM) then
            local _p1  = { 0, 0 }
            local _p2  = { 0, 0 }
            local _col = { 0, 0, 0, 0 }
            local _uv0 = { 0, 0 }
            local _uv1 = { 1, 1 }

            for i = 0, 7 do
                local day    = DAYS[i]
                local active = (i == vt.day_index)
                local alpha  = active and 1.0 or 0.28

                if i > 0 then imgui.SameLine(0, 4) end

                local stex   = vt.textures[i]
                local bgR    = active and day.r*0.30 or day.r*0.10
                local bgG    = active and day.g*0.30 or day.g*0.10
                local bgB    = active and day.b*0.30 or day.b*0.10
                local bgA    = active and 0.90 or 0.40

                if active then
                    imgui.PushStyleVar(ImGuiStyleVar_FrameBorderSize, 1.5)
                    imgui.PushStyleColor(ImGuiCol_Border, { day.r, day.g, day.b, 0.85 })
                end
                imgui.PushStyleColor(ImGuiCol_Button,        { bgR, bgG, bgB, bgA })
                imgui.PushStyleColor(ImGuiCol_ButtonHovered, { day.r*0.35, day.g*0.35, day.b*0.35, 0.9 })
                imgui.PushStyleColor(ImGuiCol_ButtonActive,  { day.r*0.45, day.g*0.45, day.b*0.45, 1.0 })

                local cx, cy = imgui.GetCursorScreenPos()
                _p1[1]=cx; _p1[2]=cy
                _p2[1]=cx+ICON_SIZE_SM; _p2[2]=cy+ICON_SIZE_SM
                _col[1]=day.r; _col[2]=day.g; _col[3]=day.b; _col[4]=alpha
                imgui.Button(STRIP_IDS[i], { ICON_SIZE_SM, ICON_SIZE_SM })
                imgui.PopStyleColor(3)

                if active then
                    imgui.PopStyleColor(1)
                    imgui.PopStyleVar(1)
                    drawList:AddRectFilled(_p1, _p2, imgui.GetColorU32(_col), 6)
                end

                if stex ~= nil and drawList ~= nil then
                    drawList:AddImage(stex.ptr, _p1, _p2, _uv0, _uv1, imgui.GetColorU32(_col))
                elseif stex == nil then
                    imgui.SameLine(0, 0)
                    imgui.SetCursorPosX(imgui.GetCursorPosX() - ICON_SIZE_SM)
                    imgui.PushStyleColor(ImGuiCol_Text, { day.r, day.g, day.b, alpha })
                    imgui.Text(day.short:sub(1,2))
                    imgui.PopStyleColor(1)
                end

                if imgui.IsItemHovered() then
                    imgui.BeginTooltip()
                    imgui.PushStyleColor(ImGuiCol_Text, { day.r, day.g, day.b, 1.0 })
                    imgui.Text(day.name)
                    imgui.PopStyleColor(1)
                    imgui.EndTooltip()
                end
            end
            end -- draw_strip_fast

            imgui.PopStyleVar(3)

            local strip_r = padding[1] + 8 * ICON_SIZE_SM + 7 * 4
            if strip_r > wt_dt.frame_right then wt_dt.frame_right = strip_r end
        end
        _pos_right_edge = wt_dt.frame_right

        if not cfg.lock_ui then
            local px, py = imgui.GetWindowPos()
            if px and py and (math.abs(px - cfg.win_x) > 0.5 or math.abs(py - cfg.win_y) > 0.5) then
                cfg.win_x = px
                cfg.win_y = py
                save_soon()
            end
        end
    end

    imgui.End()
    imgui.PopStyleVar(4)
    imgui.PopStyleColor(8)
end

------------------------------------------------------------
-- M.render_weather_popup -- center-screen "weather changed" banner.
-- Runs every frame independently of the World Time window so it still
-- fires when that window is closed. Detects changes off vt.weather (the
-- host refreshes this once per second), announces on an actual change,
-- and stays silent on the first read after load/zone-in (so entering a
-- zone doesn't spam a popup). Holds for WW_HOLD_SECS then fades over
-- WW_FADE_SECS. Rendered with ImGui draw-list text, centered near the top
-- of the screen, mirroring weatherwatch's popup.
------------------------------------------------------------
function M.render_weather_popup()
    if not cfg or not vt then return end

    -- Two independent notifications share one change detector:
    --   banner_on -> the center-screen "weather changed" popup
    --   sound_on  -> the audible cue (cfg.weather_sound_file)
    local banner_on = (cfg.show_weather_change ~= false)
    local sound_on  = (cfg.weather_sound_enabled ~= false)

    if not banner_on and not sound_on then
        -- Both off: keep the baseline synced so toggling either back on (or a
        -- test ending) doesn't misfire on a change that happened meanwhile.
        _ww_prev = vt.weather
        -- A Test-button popup is allowed to show even when both are off.
        if not _ww_force then
            _ww_active = false
            return
        end
    else
        -- Change detection (shared by banner + sound).
        local wid = vt.weather

        -- Keep the grace armed for the whole zoning span so it always extends
        -- WW_ZONE_GRACE_SECS past the moment zoning ends, however long the
        -- load takes.
        if vt.zoning then
            _ww_zone_grace = os.clock() + WW_ZONE_GRACE_SECS
        end

        if _ww_prev == nil then
            _ww_prev = wid                     -- first sync: silent
        elseif wid ~= _ww_prev then
            _ww_prev = wid
            -- Never play on a zone transition, nor during the brief settle
            -- window just after it: the new zone's weather differs from the
            -- old one, which would otherwise fire an alert on zone-in.
            if sound_on and not vt.zoning and os.clock() >= _ww_zone_grace then
                play_weather_sound()           -- audible cue on every real change
            end
            if banner_on then
                local _, wcol = weather_display(wid)
                _ww_text  = weather_popup_text(wid)
                _ww_r     = wcol[1]
                _ww_g     = wcol[2]
                _ww_b     = wcol[3]
                _ww_start = os.clock()
                _ww_active = true
                _ww_force  = false             -- a real change supersedes any test popup
            end
        end
    end

    if not _ww_active then return end

    -- Always shown, even while an in-game menu is open ("Hide in game
    -- menus" only applies to the World Time window itself).

    local elapsed = os.clock() - _ww_start
    local total   = WW_HOLD_SECS + WW_FADE_SECS
    if elapsed >= total then
        _ww_active = false
        _ww_force  = false
        return
    end

    local alpha = 1.0
    if elapsed > WW_HOLD_SECS then
        alpha = 1.0 - (elapsed - WW_HOLD_SECS) / WW_FADE_SECS
        if alpha < 0.0 then alpha = 0.0 end
    end

    local font = imgui.GetFont()
    local base = imgui.GetTextLineHeight()
    local fs   = base * WW_TEXT_SCALE

    -- Size the window to the scaled text plus a margin so the auto-resized
    -- window doesn't clip the last glyph. We center the text inside that
    -- margin ourselves (keeps the banner visually centered on screen).
    local tw, th = imgui.CalcTextSize(_ww_text)
    local textw  = tw * WW_TEXT_SCALE
    local pad_x  = math.ceil(fs * 0.6)
    local sfw    = textw + pad_x * 2
    local sfh    = math.ceil(fs * 1.2)

    local sw = (scaling and scaling.window and scaling.window.w) or 1920
    local sh = (scaling and scaling.window and scaling.window.h) or 1080
    local pos_x = (sw * 0.5) - (sfw * 0.5)
    local pos_y = (sh * 0.5) - 220 - (sfh * 0.5)

    imgui.SetNextWindowPos({ pos_x, pos_y }, ImGuiCond_Always)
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

    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding, _K[9])
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 0.0)
    if imgui.Begin('##codex_weather_popup', true, flags) then
        local dl = imgui.GetWindowDrawList()
        local ox, oy = imgui.GetCursorScreenPos()

        local col = imgui.GetColorU32({ _ww_r, _ww_g, _ww_b, alpha })
        dl:AddText(font, fs, { ox + pad_x, oy }, col, _ww_text)

        _dummy[1] = sfw; _dummy[2] = sfh
        imgui.Dummy(_dummy)
    end
    imgui.End()
    imgui.PopStyleVar(2)
end

------------------------------------------------------------
-- M.test_popup -- force a preview of the weather-change banner. Each call
-- advances through the 20 weather ids so repeated Test-button presses let
-- you eyeball every one. Works even when show_weather_change is off, and is
-- prefixed [TEST] so it's clearly not a real change. Returns the id and
-- the (unprefixed) weather text so the caller can echo it to chat.
------------------------------------------------------------
function M.test_popup()
    _ww_test_idx = (_ww_test_idx + 1) % 20
    local _, wcol = weather_display(_ww_test_idx)
    local label   = weather_popup_text(_ww_test_idx)
    _ww_text   = '[TEST] ' .. label
    _ww_r      = wcol[1]
    _ww_g      = wcol[2]
    _ww_b      = wcol[3]
    _ww_start  = os.clock()
    _ww_active = true
    _ww_force  = true
    play_weather_sound()   -- preview the sound + current volume via the Test button
    return _ww_test_idx, label
end

------------------------------------------------------------
-- DAY CHANGE POPUP
-- Center-screen announcement shown when the Vana'diel day changes
-- (Firesday -> Earthsday -> ...). Deliberately built as a mirror of the
-- weather-change popup above so the two behave and read identically: same
-- hold/fade timing, same draw-list centered text, same zone-grace rules,
-- same silent first-sync. Only three things differ: it watches
-- vt.day_index instead of vt.weather, it colors the banner with the day's
-- own element color (matching the World Time day row), and it renders a
-- little higher on screen so a simultaneous day+weather change (which is
-- common at the day boundary) shows two stacked banners instead of one on
-- top of the other. Its sound is cfg.day_sound_file.
------------------------------------------------------------

-- Same look/feel constants as the weather popup; kept separate so either
-- banner can be tuned without touching the other.
local DC_HOLD_SECS       = 3.0
local DC_FADE_SECS       = 1.0
local DC_TEXT_SCALE      = 2.2   -- popup text size relative to the base font
local DC_ZONE_GRACE_SECS = 3.0

-- Popup runtime state (module-private), mirroring the _ww_* set.
local _dc_prev    = nil     -- last seen day index (nil = not yet synced)
local _dc_active  = false
local _dc_start   = 0
local _dc_text    = ''
local _dc_r, _dc_g, _dc_b = 1, 1, 1
local _dc_force    = false
local _dc_test_idx = -1
local _dc_zone_grace = 0

-- Banner text for a day index: just the day name (e.g. "Watersday"),
-- shown big and in that day's element color.
local function day_popup_text(idx)
    local d = DAYS[idx]
    return (d and d.name) or 'Unknown Day'
end

------------------------------------------------------------
-- M.render_day_popup -- center-screen "day changed" banner. Runs every
-- frame independently of the World Time window (so it fires even when that
-- window is closed) and independently of the weather popup. Detects
-- changes off vt.day_index (the host refreshes this once per second),
-- announces on an actual change, and stays silent on the first read after
-- load/zone-in. Holds for DC_HOLD_SECS then fades over DC_FADE_SECS.
------------------------------------------------------------
function M.render_day_popup()
    if not cfg or not vt then return end

    -- Two independent notifications share one change detector:
    --   banner_on -> the center-screen "day changed" popup
    --   sound_on  -> the audible cue (cfg.day_sound_file)
    local banner_on = (cfg.show_day_change ~= false)
    local sound_on  = (cfg.day_sound_enabled ~= false)

    if not banner_on and not sound_on then
        -- Both off: keep the baseline synced so toggling either back on (or a
        -- test ending) doesn't misfire on a change that happened meanwhile.
        _dc_prev = vt.day_index
        if not _dc_force then
            _dc_active = false
            return
        end
    else
        local idx = vt.day_index

        -- Keep the grace armed for the whole zoning span so it always extends
        -- DC_ZONE_GRACE_SECS past the moment zoning ends.
        if vt.zoning then
            _dc_zone_grace = os.clock() + DC_ZONE_GRACE_SECS
        end

        if _dc_prev == nil then
            _dc_prev = idx                     -- first sync: silent
        elseif idx ~= _dc_prev then
            _dc_prev = idx
            -- Never play on a zone transition, nor during the brief settle
            -- window just after it.
            if sound_on and not vt.zoning and os.clock() >= _dc_zone_grace then
                play_day_sound()               -- audible cue on every real change
            end
            if banner_on then
                local d = DAYS[idx]
                _dc_text  = day_popup_text(idx)
                _dc_r     = (d and d.r) or 1.0
                _dc_g     = (d and d.g) or 1.0
                _dc_b     = (d and d.b) or 1.0
                _dc_start = os.clock()
                _dc_active = true
                _dc_force  = false             -- a real change supersedes any test popup
            end
        end
    end

    if not _dc_active then return end

    -- Always shown, even while an in-game menu is open ("Hide in game
    -- menus" only applies to the World Time window itself).

    local elapsed = os.clock() - _dc_start
    local total   = DC_HOLD_SECS + DC_FADE_SECS
    if elapsed >= total then
        _dc_active = false
        _dc_force  = false
        return
    end

    local alpha = 1.0
    if elapsed > DC_HOLD_SECS then
        alpha = 1.0 - (elapsed - DC_HOLD_SECS) / DC_FADE_SECS
        if alpha < 0.0 then alpha = 0.0 end
    end

    local font = imgui.GetFont()
    local base = imgui.GetTextLineHeight()
    local fs   = base * DC_TEXT_SCALE

    local tw, th = imgui.CalcTextSize(_dc_text)
    local textw  = tw * DC_TEXT_SCALE
    local pad_x  = math.ceil(fs * 0.6)
    local sfw    = textw + pad_x * 2
    local sfh    = math.ceil(fs * 1.2)

    local sw = (scaling and scaling.window and scaling.window.w) or 1920
    local sh = (scaling and scaling.window and scaling.window.h) or 1080
    local pos_x = (sw * 0.5) - (sfw * 0.5)
    -- Sit ~80px above the weather banner (which uses -220) so a simultaneous
    -- day + weather change stacks instead of overlapping.
    local pos_y = (sh * 0.5) - 300 - (sfh * 0.5)

    imgui.SetNextWindowPos({ pos_x, pos_y }, ImGuiCond_Always)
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

    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding, _K[9])
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 0.0)
    if imgui.Begin('##codex_day_popup', true, flags) then
        local dl = imgui.GetWindowDrawList()
        local ox, oy = imgui.GetCursorScreenPos()

        local col = imgui.GetColorU32({ _dc_r, _dc_g, _dc_b, alpha })
        dl:AddText(font, fs, { ox + pad_x, oy }, col, _dc_text)

        _dummy[1] = sfw; _dummy[2] = sfh
        imgui.Dummy(_dummy)
    end
    imgui.End()
    imgui.PopStyleVar(2)
end

------------------------------------------------------------
-- M.test_day_popup -- force a preview of the day-change banner. Each call
-- advances through the 8 days so repeated Test-button presses let you see
-- every one, prefixed [TEST]. Works even when show_day_change is off.
------------------------------------------------------------
function M.test_day_popup()
    _dc_test_idx = (_dc_test_idx + 1) % 8
    local d     = DAYS[_dc_test_idx]
    local label = day_popup_text(_dc_test_idx)
    _dc_text   = '[TEST] ' .. label
    _dc_r      = (d and d.r) or 1.0
    _dc_g      = (d and d.g) or 1.0
    _dc_b      = (d and d.b) or 1.0
    _dc_start  = os.clock()
    _dc_active = true
    _dc_force  = true
    play_day_sound()   -- preview the sound + current volume via the Test button
    return _dc_test_idx, label
end

------------------------------------------------------------
-- LIGHT DAY WARNING
-- Warns when Lightsday has one REAL minute left (Vana 23:35:00 onward:
-- 25 Vana seconds pass per Earth second, so 1500 Vana s = 60 real s).
-- A center-screen banner + sound, fired once when the last minute starts
-- (cfg.light_warn_banner / light_warn_sound / light_warn_volume).
-- Fires once per Lightsday: _lw_fired is only cleared once the clock is
-- outside the window again, so zoning mid-minute never repeats it. If the
-- minute starts while zoning, it fires after the zone settles (still inside
-- the minute) and the banner shows the seconds actually left.
-- Sound: cfg.light_warn_file at light_warn_volume.
------------------------------------------------------------
local LW_DAY_INDEX       = 6      -- Lightsday in M.DAYS
local LW_WINDOW_SECS     = 60     -- real seconds before the day ends
local LW_HOLD_SECS       = 4.0
local LW_FADE_SECS       = 1.0
local LW_TEXT_SCALE      = 2.2
local LW_OFFSET_Y        = 380    -- above day (-300), weather (-220), vortex (-140)
local LW_ZONE_GRACE_SECS = 3.0
local LW_R, LW_G, LW_B   = 1.00, 0.85, 0.35   -- warm gold, reads as a warning

local _lw_fired      = false   -- already announced this Lightsday
local _lw_active     = false
local _lw_start      = 0
local _lw_text       = ''
local _lw_force      = false   -- test banner (shows even with the banner off)
local _lw_zone_grace = 0

local function play_light_warn_sound()
    if not cfg then return end
    play_sound_file(cfg.light_warn_file, cfg.light_warn_volume)
end

-- Whole real seconds left in Lightsday while inside the last minute,
-- else nil. Uses the host's once-a-second vt clock (same as the window).
local function light_remaining()
    if not vt or vt.day_index ~= LW_DAY_INDEX or not vt.hh then return nil end
    local rem = (86400 - (vt.hh * 3600 + vt.mm * 60 + vt.ss)) / 25
    if rem > LW_WINDOW_SECS or rem <= 0 then return nil end
    return math.ceil(rem)
end

local LW_TEXT = 'Lightsday Warning'
local function light_banner_text()
    return LW_TEXT
end

------------------------------------------------------------
-- M.render_light_warning -- runs every frame from the host (independent
-- of the World Time window). Always shown, even with a menu open.
------------------------------------------------------------
function M.render_light_warning()
    if not cfg or not vt then return end

    local banner_on = (cfg.light_warn_banner ~= false)
    local sound_on  = (cfg.light_warn_sound ~= false)

    if vt.zoning then
        _lw_zone_grace = os.clock() + LW_ZONE_GRACE_SECS
    end

    local rem = light_remaining()
    if not rem then
        _lw_fired = false                    -- outside the window: re-arm
    elseif not _lw_fired and not vt.zoning and os.clock() >= _lw_zone_grace then
        _lw_fired = true
        if sound_on then play_light_warn_sound() end
        if banner_on then
            _lw_text   = light_banner_text()
            _lw_start  = os.clock()
            _lw_active = true
            _lw_force  = false
        end
    end

    if not _lw_active then return end
    if not banner_on and not _lw_force then
        _lw_active = false
        return
    end

    local elapsed = os.clock() - _lw_start
    if elapsed >= LW_HOLD_SECS + LW_FADE_SECS then
        _lw_active = false
        _lw_force  = false
        return
    end

    local alpha = 1.0
    if elapsed > LW_HOLD_SECS then
        alpha = 1.0 - (elapsed - LW_HOLD_SECS) / LW_FADE_SECS
        if alpha < 0.0 then alpha = 0.0 end
    end

    local font = imgui.GetFont()
    local base = imgui.GetTextLineHeight()
    local fs   = base * LW_TEXT_SCALE

    local tw     = imgui.CalcTextSize(_lw_text)
    local textw  = tw * LW_TEXT_SCALE
    local pad_x  = math.ceil(fs * 0.6)
    local sfw    = textw + pad_x * 2
    local sfh    = math.ceil(fs * 1.2)

    local sw = (scaling and scaling.window and scaling.window.w) or 1920
    local sh = (scaling and scaling.window and scaling.window.h) or 1080
    local pos_x = (sw * 0.5) - (sfw * 0.5)
    local pos_y = (sh * 0.5) - LW_OFFSET_Y - (sfh * 0.5)

    imgui.SetNextWindowPos({ pos_x, pos_y }, ImGuiCond_Always)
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

    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding, _K[9])
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 0.0)
    if imgui.Begin('##codex_light_warning', true, flags) then
        local dl = imgui.GetWindowDrawList()
        local ox, oy = imgui.GetCursorScreenPos()
        local col = imgui.GetColorU32({ LW_R, LW_G, LW_B, alpha })
        dl:AddText(font, fs, { ox + pad_x, oy }, col, _lw_text)
        _dummy[1] = sfw; _dummy[2] = sfh
        imgui.Dummy(_dummy)
    end
    imgui.End()
    imgui.PopStyleVar(2)
end

------------------------------------------------------------
-- M.test_light_warning -- [TEST] banner + sound. Works even with the
-- banner/sound options off (sound still respects volume 0).
------------------------------------------------------------
function M.test_light_warning()
    _lw_text   = '[TEST] ' .. light_banner_text()
    _lw_start  = os.clock()
    _lw_active = true
    _lw_force  = true
    play_light_warn_sound()
    return _lw_text
end

-- command is a no-op stub; text_in (above) catches the <pos> echo
function M.command(e)    return false end
function M.text_in(e)
    if not e then return end
    local raw = e.message or ''
    if not raw:find(POS_TAG, 1, true) then
        raw = e.message_modified or ''
        if not raw:find(POS_TAG, 1, true) then return end
    end
    e.blocked = true
    _pos.pending_at = nil

    local s = raw:gsub('\x1e.', ''):gsub('\x1f.', ''):gsub('\x7f.', '')
    if s:find('<pos>', 1, true) then
        -- No map in this area (e.g. the Mog House), so the client left the
        -- placeholder as-is. Show (N/A) until the next zone change or retry.
        _pos.na = true
        _pos.text = nil
        return
    end
    _pos.na = false
    local after = s:sub((s:find(POS_TAG, 1, true)) + #POS_TAG)
    _pos.text = after:match('%(%s*([%a%?]+%-[%w%?]+)%s*%)')
             or after:match('([A-Z]%-%d+)')
end

-- On zone-out (0x00B) drop the weather baseline so the next zone's first
-- weather read re-syncs silently instead of firing a change popup.
function M.packet_in(e)
    if not e then return end
    if e.id == 0x00B then
        -- Zone-out: forget the baselines so the next zone's first read syncs
        -- silently, and arm the graces so nothing sounds during the load.
        _ww_prev   = nil
        _ww_active = false
        _ww_zone_grace = os.clock() + WW_ZONE_GRACE_SECS
        _dc_prev   = nil
        _dc_active = false
        _dc_zone_grace = os.clock() + DC_ZONE_GRACE_SECS
        -- Light warning: drop a showing banner but keep _lw_fired, so the
        -- same Lightsday is never announced twice.
        if not _lw_force then _lw_active = false end
        _lw_zone_grace = os.clock() + LW_ZONE_GRACE_SECS
        pos_reset(POS_ZONE_SETTLE)
    elseif e.id == 0x00A then
        pos_reset(POS_ZONE_SETTLE)
        -- Zone-in: (re)arm the graces from this exact moment so the alerts
        -- stay suppressed while the new zone settles.
        _ww_zone_grace = os.clock() + WW_ZONE_GRACE_SECS
        _dc_zone_grace = os.clock() + DC_ZONE_GRACE_SECS
        _lw_zone_grace = os.clock() + LW_ZONE_GRACE_SECS
    end
end

function M.unload()      end

------------------------------------------------------------
-- M.init -- bind to host. Must be called once before render.
-- The host hands us:
--   host.cfg      Codex's settings table
--   host.vt       Codex's transient state table
--   host.helpers  shared utilities (is_menu_open, get_vana_time, ...)
--   host.settings Ashita's settings library
------------------------------------------------------------
function M.init(host)
    cfg      = host.cfg
    vt       = host.vt
    helpers  = host.helpers
    settings = host.settings
    -- Reset font cache so first frame after a reload picks up the
    -- correct font handle.
    _cached_font      = nil
    _cached_scale_key = ''
end

return M