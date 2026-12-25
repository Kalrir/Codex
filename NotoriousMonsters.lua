--[[
* NotoriousMonsters - Timed-spawn NM tracker for HorizonXI.
*
* Listens for "<player> defeats <NM>." chat lines and, on match against
* the NM database (data/notorious_monsters.lua), records Time of Death.
* Renders a window listing each NM's current status:
*
*   --       no ToD recorded yet (dim grey)
*   Dead     in cooldown before the window opens (red; yellow in the
*            last 30 min before the window)
*   Window   inside the spawn window, shown as 10-min slot N/M (green)
*   Open     past max for lottery NMs where min == max (green)
*   Forced   past max window, definitely up if not killed (red)
*   ???      no respawn timer encoded for this NM (dim white)
*   (Colors/labels come from status_for().)
*
* The database is stored in cfg.nm_tods (shared across characters --
* server-side spawn timers are server-wide). Window/lock/scale config
* mirrors DynaSea's tab.
*
* Slash command: /nm
--]]

local imgui = require 'imgui'

-- Constant colors/sizes passed to ImGui calls, built once instead of
-- as fresh tables every frame (read-only; ImGui copies the values).
local _K = {
    { 0.22, 0.20, 0.28, 0.85 },  -- 1
    { 0.16, 0.18, 0.26, 1.00 },  -- 2
    { 0.24, 0.28, 0.42, 1.00 },  -- 3
    { 0.32, 0.38, 0.58, 1.00 },  -- 4
    { 0.18, 0.50, 0.30, 1.00 },  -- 5
    { 0.26, 0.70, 0.42, 1.00 },  -- 6
    { 0.14, 0.40, 0.24, 1.00 },  -- 7
    { 1.00, 1.00, 1.00, 1.00 },  -- 8
    { 0.70, 0.42, 0.16, 1.00 },  -- 9
    { 0.88, 0.55, 0.22, 1.00 },  -- 10
    { 0.58, 0.34, 0.12, 1.00 },  -- 11
    { 0.20, 0.20, 0.28, 1.0 },  -- 12
    { 0.92, 0.94, 0.98, 1.0 },  -- 13
    { 0.65, 0.78, 0.92, 1.0 },  -- 14
    { 0.85, 0.80, 0.55, 1.0 },  -- 15
    { 1.00, 0.55, 0.45, 1.0 },  -- 16
}
local ffi   = require 'ffi'
local DB    = require('data/notorious_monsters')

------------------------------------------------------------
-- WINDOWS KERNEL32 FFI BINDINGS
------------------------------------------------------------
-- Used to spawn curl.exe directly via CreateProcessA, skipping the
-- start.exe + cmd.exe wrapping that io.popen would force. Net effect:
-- one process spawned per HTTP call instead of three, no pipe setup
-- (which is what io.popen actually blocks on), no shell quoting bugs
-- (cmd.exe is bypassed entirely). Spawn cost drops from ~10-200ms
-- to typically <1ms.
--
-- Bindings wrapped in pcall so an FFI/kernel32 load failure doesn't
-- crash the addon at require-time; we degrade to "HTTP disabled with
-- an error message" instead.
local kernel32, kernel32_err = nil, nil
do
    local ok, err = pcall(function()
        ffi.cdef[[
            typedef void* HANDLE;
            // DWORD/WORD on Windows are fixed-size regardless of bitness
            // (Windows is LLP64). Using fixed-width types here guarantees
            // the struct layout matches the kernel's expectation even on
            // LuaJIT builds where `unsigned long` would be 8 bytes.
            typedef uint32_t DWORD;
            typedef uint16_t WORD;
            typedef int      BOOL;
            typedef uint8_t  BYTE;
            typedef const char* LPCSTR;
            typedef char*       LPSTR;
            typedef BYTE*       LPBYTE;
            typedef void*       LPVOID;

            typedef struct _STARTUPINFOA {
                DWORD  cb;
                LPSTR  lpReserved;
                LPSTR  lpDesktop;
                LPSTR  lpTitle;
                DWORD  dwX;        DWORD dwY;
                DWORD  dwXSize;    DWORD dwYSize;
                DWORD  dwXCountChars; DWORD dwYCountChars;
                DWORD  dwFillAttribute;
                DWORD  dwFlags;
                WORD   wShowWindow;
                WORD   cbReserved2;
                LPBYTE lpReserved2;
                HANDLE hStdInput;
                HANDLE hStdOutput;
                HANDLE hStdError;
            } STARTUPINFOA;

            typedef struct _PROCESS_INFORMATION {
                HANDLE hProcess;
                HANDLE hThread;
                DWORD  dwProcessId;
                DWORD  dwThreadId;
            } PROCESS_INFORMATION;

            BOOL  CreateProcessA(LPCSTR lpApplicationName, LPSTR lpCommandLine,
                                 LPVOID lpProcessAttributes, LPVOID lpThreadAttributes,
                                 BOOL bInheritHandles, DWORD dwCreationFlags,
                                 LPVOID lpEnvironment, LPCSTR lpCurrentDirectory,
                                 STARTUPINFOA* lpStartupInfo,
                                 PROCESS_INFORMATION* lpProcessInformation);
            BOOL  CloseHandle(HANDLE hObject);
            DWORD WaitForSingleObject(HANDLE hHandle, DWORD dwMilliseconds);
            BOOL  TerminateProcess(HANDLE hProcess, unsigned int uExitCode);
            DWORD GetLastError(void);
        ]]
        kernel32 = ffi.load('kernel32')
    end)
    if not ok then kernel32_err = tostring(err) end
end

-- Creation flag: child has no console, no inherited handles, no parent
-- console attached. Suitable for headless curl.
local DETACHED_PROCESS = 0x00000008
local WAIT_OBJECT_0    = 0x00000000
local WAIT_TIMEOUT     = 0x00000102

local M = {}

------------------------------------------------------------
-- HOST BINDINGS
------------------------------------------------------------
-- Hoisted to the top of the file so every local function below this point
-- can see them as upvalues. (Previously these were declared lower down,
-- which silently broke any function defined above the declaration --
-- those functions resolved `cfg` to a nil global. Spot the bug: a guard
-- like `if not cfg then return end` would short-circuit on every call.)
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
-- JSON EXPORT (for Discord bot integration)
------------------------------------------------------------
-- Minimal hand-rolled JSON encoder for our flat status structure.
-- Avoids a third-party dep; we only emit the shapes we need below.
local function json_escape(s)
    return s:gsub('\\', '\\\\')
            :gsub('"',  '\\"')
            :gsub('\n', '\\n')
            :gsub('\r', '\\r')
            :gsub('\t', '\\t')
end

-- Write the current NM status snapshot to <addon.path>/nm_status.json
-- so an external Discord bot can read it. Includes static respawn data
-- inline so the bot is fully self-sufficient (no need to duplicate the DB).
local function export_status_json()
    if not DB or not DB.LIST then return end
    local out_path = (addon and addon.path or '') .. 'nm_status.json'

    local parts = {}
    parts[#parts+1] = '{'
    parts[#parts+1] = string.format('"exported_at":%d,', os.time())
    parts[#parts+1] = '"monsters":['
    local rows = {}
    local tods = (cfg and cfg.nm_tods) or {}
    for _, rec in ipairs(DB.LIST) do
        local rmin = rec.respawn_min_s and tostring(rec.respawn_min_s) or 'null'
        local rmax = rec.respawn_max_s and tostring(rec.respawn_max_s) or 'null'
        local tod  = tods[rec.name]
        local tods_str = (tod and tod > 0) and tostring(tod) or 'null'
        rows[#rows+1] = string.format(
            '{"name":"%s","zone":"%s","respawn_min_s":%s,"respawn_max_s":%s,"tod":%s}',
            json_escape(rec.name or ''),
            json_escape(rec.zone or ''),
            rmin, rmax, tods_str)
    end
    parts[#parts+1] = table.concat(rows, ',')
    parts[#parts+1] = ']}'

    local f = io.open(out_path, 'w')
    if f then
        f:write(table.concat(parts))
        f:close()
    end
end

------------------------------------------------------------
-- STALE ToD AUTO-CLEANUP
------------------------------------------------------------
-- Grace period (in seconds) past an NM's max respawn window before
-- we consider the ToD stale and drop it. Stops the panel from carrying
-- around overdue timers nobody refreshed (someone else killed it,
-- addon was offline during the kill, server data went bad, etc.).
local STALE_GRACE_SEC = 30 * 60

-- Stale = past max respawn + grace, AND we have a max respawn to compare
-- against. NMs without respawn_max_s (the "???"-status rows) have no
-- ground truth for staleness, so they're left alone.
local function is_stale_tod(rec, tod, now)
    if not rec or not rec.respawn_max_s then return false end
    if not tod or tod <= 0 then return false end
    return (now - tod) > (rec.respawn_max_s + STALE_GRACE_SEC)
end

-- Walk cfg.nm_tods and clear stale entries. Persists settings + re-exports
-- the bot-readable JSON if anything changed. Returns count pruned.
local function prune_stale_tods()
    if not cfg or not cfg.nm_tods then return 0 end
    local now = os.time()
    local pruned = 0
    for name, tod in pairs(cfg.nm_tods) do
        local rec = DB.BY_NAME[name]
        if is_stale_tod(rec, tod, now) then
            cfg.nm_tods[name] = nil
            pruned = pruned + 1
        end
    end
    if pruned > 0 then
        if settings and settings.save then settings.save() end
        export_status_json()
    end
    return pruned
end

-- Throttle prune_stale_tods to once per minute when called from render
-- (every-frame call is cheap but pointless; clock only advances by seconds).
local last_prune_at = 0

------------------------------------------------------------
-- POP-ITEM DROPS
------------------------------------------------------------
-- When an NM dies, one alliance member receives the pop item it dropped.
-- The chat broadcast that fires for every alliance member is:
--     "<player> obtains an autumnstone."
-- (or "a winterstone", "a gem of the north", "Curtana", etc.)
--
-- We detect these and report player+item to the bot, which announces in
-- Discord so the alliance knows who's carrying the next-tier trigger.
--
-- Key is the lowercased item name with article ("a "/"an "/"the ") stripped,
-- matching what try_parse_pop normalizes the chat capture to. The bot has
-- the same table for NM/zone lookup, so normally we only send player + item
-- over the wire and let the bot stay the source of truth for the mapping.
--
-- EXCEPTION: Limbus chips. Every Apollyon sub-area (NW/SW/NE/SE/CS/Central)
-- is the single game zone "Apollyon"; every Temenos sub-area is "Temenos".
-- The same chip can therefore be picked up in more than one battlefield —
-- e.g. a colored chip obtained on a Proto-Omega (Central Apollyon) or
-- Proto-Ultima (Central Temenos) run does NOT come from the corner/tower the
-- bot's table assumes. The client can't see the sub-area, but it can see the
-- parent zone, so for Limbus pops we attach the real zone ("Apollyon" /
-- "Temenos") and the bot uses it instead of its per-chip guess. Sky/Sea pops
-- are unchanged (no zone sent -> bot keeps its own defaults). See
-- get_limbus_zone_name / queue_pop_for_upload.
local POP_ITEMS = {
    ['autumnstone']      = true,
    ['winterstone']      = true,
    ['summerstone']      = true,
    ['springstone']      = true,
    ['gem of the north'] = true,
    ['gem of the east']  = true,
    ['gem of the south'] = true,
    ['gem of the west']  = true,
    ['curtana']          = true,
    -- Aura-mob drops in The Shrine of Ru'Avitau. The Flask key uses
    -- double-quoted string syntax so the apostrophe in "ro'maeve"
    -- doesn't have to be escaped — Lua treats ['...'] and ["..."]
    -- identically for table keys.
    ["flask of ro'maeve spring water"] = true,
    ['diorite']                        = true,
    -- Sky god seals: dropped by the four Shijin (Byakko, Genbu, Seiryu,
    -- Suzaku) in Ru'Aun Gardens. Trading all four spawns Kirin, so these
    -- are the top-tier trigger — broadcasting who holds each one lets the
    -- alliance track progress toward a Kirin pop. Keys are lowercased with
    -- the article stripped, exactly as try_parse_pop normalizes the chat
    -- capture ("Kalrir obtains a Seal of Byakko." -> "seal of byakko").
    ['seal of byakko']                 = true,
    ['seal of genbu']                  = true,
    ['seal of seiryu']                 = true,
    ['seal of suzaku']                 = true,
    -- Sea (Al'Taieu) Jailer trigger items. These drop from Sea NMs across
    -- the three connected zones (Al'Taieu, Grand Palace of Hu'Xzoi, The
    -- Garden of Ru'Hmet) and are traded to spawn the Jailers up to Jailer
    -- of Love, so broadcasting who holds each lets the alliance track pop
    -- progress. NM itself isn't ToD-tracked; this is drop broadcast only.
    -- Base triggers (organs / chip / deeds from the lesser Sea NMs):
    ['high-quality xzomit organ']      = true,   -- Xzomit
    ['high-quality phuabo organ']      = true,   -- Phuabo
    ['high-quality aern organ']        = true,   -- Eo'aern
    ['high-quality euvhi organ']       = true,   -- Aw'euvhi
    ['high-quality hpemde organ']      = true,   -- Hpemde
    ['ghrah m chip']                   = true,   -- Ghrah (12 needed for Fortitude)
    ['deed of moderation']             = true,   -- Ix'aern (Dark Knight)
    ['deed of placidity']              = true,   -- Ix'aern (Monk)
    ['deed of sensibility']            = true,   -- Ix'aern (Dragoon)
    -- Virtue triggers (dropped by mid-tier Jailers, pop the next tier):
    ['first virtue']                   = true,   -- Jailer of Temperance
    ['second virtue']                  = true,   -- Jailer of Fortitude
    ['third virtue']                   = true,   -- Jailer of Faith
    ['fourth virtue']                  = true,   -- Jailer of Justice
    ['fifth virtue']                   = true,   -- Jailer of Hope
    ['sixth virtue']                   = true,   -- Jailer of Prudence
    -- Limbus chips. Awarded from the final Armoury Crate of each Limbus
    -- area and traded to the Swirling Vortex (Apollyon) / Matter Diffusion
    -- Module (Temenos) to unlock the deeper floors, so tracking who holds
    -- which chip tells the alliance what it can actually open next.
    -- Apollyon:
    ['magenta chip']                   = true,   -- NW Apollyon
    ['charcoal chip']                  = true,   -- SW Apollyon
    ['smoky chip']                     = true,   -- NE Apollyon
    ['smalt chip']                     = true,   -- SE Apollyon
    -- Temenos:
    ['emerald chip']                   = true,   -- Temenos - Western Tower
    ['ivory chip']                     = true,   -- Temenos - Northern Tower
    ['scarlet chip']                   = true,   -- Temenos - Eastern Tower
    ['orchid chip']                    = true,   -- Central Temenos - 1st Floor
    ['cerulean chip']                  = true,   -- Central Temenos - 2nd Floor
    ['silver chip']                    = true,   -- Central Temenos - 3rd Floor
    -- Bought from Sagheera for 75 Ancient Beastcoins rather than dropped;
    -- included for completeness since it opens CS Apollyon / Temenos B1.
    ['metal chip']                     = true,
}

-- Crafting materials. Reported like the pop items above, but the bot never
-- announces them live (summary_only): they only appear in the nightly
-- summary. Each report carries the zone it dropped in (any zone, see
-- pop_zone_for) so the bot can file it under Sky / Sea / Limbus. Keep in
-- sync with the bot's POP_ITEMS (entries marked "material").
local MATERIAL_ITEMS = {
    ['adaman ore']        = true,
    ['adaman ingot']      = true,
    ['adamantoise shell'] = true,
    ['behemoth hide']     = true,
    ['clot plasma']       = true,
    ['darksteel ore']     = true,
    ['darksteel ingot']   = true,
    ['darksteel sheet']   = true,
    ['damascene cloth']   = true,
    ['damascus ingot']    = true,
    ['divine log']        = true,
    ['dragon blood']      = true,
    ['dragon heart']      = true,
    ['dragon meat']       = true,
    ['dragon talon']      = true,
    ['light steel ingot'] = true,
    ['malboro fiber']     = true,
    ['orichalcum ingot']  = true,
    ['oxblood']           = true,
    ['rainbow thread']    = true,
    ['shell powder']      = true,
    ['shining cloth']     = true,
    ["siren's hair"]      = true,
    ['venomous claw']     = true,
}
for k in pairs(MATERIAL_ITEMS) do POP_ITEMS[k] = true end

-- Some items are worded in chat differently from their POP_ITEMS key / the
-- bot's key. Diorite appears as "a chunk of diorite" ("Kalrir obtains a chunk
-- of diorite."), but the table (and the bot) key it as plain "diorite". Map
-- the chat wording (article already stripped, lowercased) to the canonical
-- key here. Applied to both the "obtains" and "Obtained:" lines.
local ITEM_ALIASES = {
    ['chunk of diorite'] = 'diorite',
}

-- Chat item name ("an autumnstone", "a chunk of adaman ore") -> POP_ITEMS
-- key, or nil when it isn't tracked. Strips the article, applies
-- ITEM_ALIASES, then, if that isn't a key, tries the name after a leading
-- measure word ("chunk of", "bolt of", "spool of", ...), which is how chat
-- names many materials. Full names are tried first, so keys that contain
-- "of" ("gem of the north", "seal of byakko") still match as they are.
local function pop_item_key(raw)
    local item = raw:gsub('^[Aa]n? ', ''):gsub('^[Tt]he ', ''):lower()
    item = ITEM_ALIASES[item] or item
    if POP_ITEMS[item] then return item end
    local rest = item:match('^%a+ of (.+)$')
    if rest and POP_ITEMS[rest] then return rest end
    return nil
end

-- No local dedup. Every alliance member's addon reports the same
-- "<player> obtains ..." line, and each report carries the reporting
-- character's name (`reporter`). Each client sees exactly one line per real
-- item (a chest's three beastcoins are three lines), so the bot counts
-- reports per reporter: one reporter's 2nd report of the same player + item
-- is a 2nd drop, while other reporters' copies (even late ones) are not.
-- A time-window dedup here would drop real repeats.


M.default_window = {
    show_nm           = false,
    nm_win_x          = 200,
    nm_win_y          = 200,
    nm_win_w          = 480,
    nm_win_h          = 220,
    nm_lock_ui        = false,
    nm_hide_on_menu   = false,
    nm_font_scale     = 1.0,
    nm_bg_color_r     = 0.06,
    nm_bg_color_g     = 0.07,
    nm_bg_color_b     = 0.10,
    nm_bg_color_a     = 0.90,
    nm_tods           = {},   -- ["NM Name"] = unix_epoch_seconds
    nm_remote_enabled = false,
    nm_remote_url     = '',   -- e.g. https://your-bot.onrender.com
    nm_remote_key     = '',   -- shared API key
}

------------------------------------------------------------
-- REMOTE SYNC (Discord bot HTTPS API)
------------------------------------------------------------
-- Tiny JSON parser sufficient for our well-shaped server responses:
--   { "exported_at": <int>,
--     "monsters": [ { "name":"X","zone":"Y","tod":<int|null>,
--                     "respawn_min_s":<int>,"respawn_max_s":<int>, ... }, ... ] }
-- Returns nil on parse failure rather than throwing.
local function json_decode(s)
    if not s or s == '' then return nil end
    local i = 1
    local len = #s
    local skip_ws

    local function err() return nil end

    skip_ws = function()
        while i <= len do
            local c = s:byte(i)
            if c ~= 32 and c ~= 9 and c ~= 10 and c ~= 13 then return end
            i = i + 1
        end
    end

    local parse_value
    local function parse_string()
        if s:sub(i,i) ~= '"' then return err() end
        i = i + 1
        local out = {}
        while i <= len do
            local c = s:sub(i,i)
            if c == '"' then i = i + 1; return table.concat(out) end
            if c == '\\' then
                local esc = s:sub(i+1,i+1)
                if     esc == 'n' then out[#out+1] = '\n'
                elseif esc == 't' then out[#out+1] = '\t'
                elseif esc == 'r' then out[#out+1] = '\r'
                elseif esc == '"' then out[#out+1] = '"'
                elseif esc == '\\' then out[#out+1] = '\\'
                elseif esc == '/' then out[#out+1] = '/'
                elseif esc == 'u' then
                    -- Don't bother decoding unicode escapes; just emit ?
                    out[#out+1] = '?'; i = i + 4
                else
                    out[#out+1] = esc
                end
                i = i + 2
            else
                out[#out+1] = c; i = i + 1
            end
        end
        return err()
    end
    local function parse_number()
        local start = i
        while i <= len do
            local c = s:byte(i)
            -- digits, sign, decimal, exponent
            if (c >= 48 and c <= 57) or c == 45 or c == 43 or c == 46
                or c == 69 or c == 101 then
                i = i + 1
            else break end
        end
        return tonumber(s:sub(start, i-1))
    end
    local function parse_literal(word, value)
        if s:sub(i, i + #word - 1) == word then
            i = i + #word; return value
        end
        return err()
    end
    local function parse_array()
        if s:sub(i,i) ~= '[' then return err() end
        i = i + 1; skip_ws()
        local arr = {}
        if s:sub(i,i) == ']' then i = i + 1; return arr end
        while true do
            local v = parse_value()
            if v == nil and s:sub(i-1,i-1) ~= 'l' then -- crude null tolerance
                -- value may be null, which json_decode returns as nil; treat as JSON null
            end
            arr[#arr+1] = v
            skip_ws()
            local c = s:sub(i,i)
            if c == ',' then i = i + 1; skip_ws()
            elseif c == ']' then i = i + 1; return arr
            else return err() end
        end
    end
    local function parse_object()
        if s:sub(i,i) ~= '{' then return err() end
        i = i + 1; skip_ws()
        local obj = {}
        if s:sub(i,i) == '}' then i = i + 1; return obj end
        while true do
            skip_ws()
            local k = parse_string(); if k == nil then return err() end
            skip_ws()
            if s:sub(i,i) ~= ':' then return err() end
            i = i + 1; skip_ws()
            obj[k] = parse_value()
            skip_ws()
            local c = s:sub(i,i)
            if c == ',' then i = i + 1
            elseif c == '}' then i = i + 1; return obj
            else return err() end
        end
    end
    parse_value = function()
        skip_ws()
        local c = s:sub(i,i)
        if c == '{' then return parse_object()
        elseif c == '[' then return parse_array()
        elseif c == '"' then return parse_string()
        elseif c == 't' then return parse_literal('true', true)
        elseif c == 'f' then return parse_literal('false', false)
        elseif c == 'n' then return parse_literal('null', nil)
        else return parse_number() end
    end
    local ok, result = pcall(parse_value)
    if not ok then return nil end
    return result
end

-- Last-sync metadata for the UI
local sync_status = { last_sync_at = 0, last_sync_msg = '' }

local function build_url(base, path)
    base = (base or ''):gsub('/+$', '')
    return base .. path
end

-- Async curl: launches via 'start "" /b' so the call returns to caller
-- immediately. We discard the response (no UI feedback for a single kill —
-- if the server rejects something the user can recover via Update Server).
-- JSON body is inlined into the command line with cmd-style "" escaping
-- so we don't need a temp file (small bodies fit easily in cmd's ~8KB limit).
-- In-flight fire-and-forget uploads. Each entry: { h_process, h_thread,
-- req_body_path }. We can't free the request body file or close the
-- kernel handles until curl exits, so we sweep this list from render
-- and reap finished processes. List stays small (typically 0-2 entries)
-- because uploads are short-lived (~1-2s round trip).
local pending_uploads = {}

local function reap_finished_uploads()
    if not kernel32 or #pending_uploads == 0 then return end
    local i = 1
    while i <= #pending_uploads do
        local u = pending_uploads[i]
        local result = tonumber(kernel32.WaitForSingleObject(u.h_process, 0))
        if result == WAIT_OBJECT_0 then
            -- Curl exited; close handles and delete its body file.
            kernel32.CloseHandle(u.h_process)
            kernel32.CloseHandle(u.h_thread)
            if u.req_body_path then pcall(os.remove, u.req_body_path) end
            table.remove(pending_uploads, i)
        else
            -- Still running (or wait failed). If it's stuck longer than
            -- 60 seconds, kill it — curl's own -m 30 should have caught
            -- this already, but defense in depth.
            if u.started_at and os.time() - u.started_at > 60 then
                kernel32.TerminateProcess(u.h_process, 1)
                -- Loop will pick it up next sweep as WAIT_OBJECT_0.
            end
            i = i + 1
        end
    end
end

local function curl_request_async(method, url, body_str)
    if not kernel32 then return end
    if not cfg or not cfg.nm_remote_key or not cfg.nm_remote_url then return end

    -- Write the request body to a temp file. Same rationale as the
    -- response-tracking spawner above (avoid cmd.exe quote mangling
    -- of inline JSON). Cleanup happens in reap_finished_uploads once
    -- curl exits — we no longer have cmd's `& del` for that, since
    -- we're not going through cmd anymore.
    local req_body_path = nil
    if body_str then
        local addon_dir = (addon and addon.path or '.'):gsub('[/\\]+$', '')
        req_body_path = string.format('%s\\nm_upload_%d_%d.req',
            addon_dir, os.time(), math.random(100000, 999999))
        local bf = io.open(req_body_path, 'wb')
        if not bf then return end  -- can't write temp file; drop the upload
        bf:write(body_str); bf:close()
    end

    local args = {
        'curl.exe',
        '-sS',
        '--ssl-no-revoke',
        '--connect-timeout', '5',
        -- Render free tier cold-starts can take 30s+ after idle.
        '-m', '30',
        '-X', method,
        '-H', '"Authorization: Bearer ' .. cfg.nm_remote_key .. '"',
        '-H', '"User-Agent: Codex-NM/1.0"',
        '-o', 'NUL',                                -- discard response body
    }
    if body_str then
        args[#args+1] = '-H'
        args[#args+1] = '"Content-Type: application/json"'
        args[#args+1] = '--data-binary'
        args[#args+1] = '"@' .. req_body_path .. '"'
    end
    args[#args+1] = '"' .. url .. '"'

    local cmdline = table.concat(args, ' ')
    local cmd_buf = ffi.new('char[?]', #cmdline + 1)
    ffi.copy(cmd_buf, cmdline)

    local si = ffi.new('STARTUPINFOA')
    si.cb = ffi.sizeof('STARTUPINFOA')
    local pi = ffi.new('PROCESS_INFORMATION')

    local ok = kernel32.CreateProcessA(
        nil, cmd_buf, nil, nil, false,
        DETACHED_PROCESS, nil, nil, si, pi)

    if ok == 0 then
        -- Spawn failed; clean up the body file we wrote.
        if req_body_path then pcall(os.remove, req_body_path) end
        return
    end

    -- Track for later reaping.
    pending_uploads[#pending_uploads+1] = {
        h_process     = pi.hProcess,
        h_thread      = pi.hThread,
        req_body_path = req_body_path,
        started_at    = os.time(),
    }
end

------------------------------------------------------------
-- DEBOUNCED BATCH UPLOAD QUEUE
------------------------------------------------------------
-- Kills detected by chat parsing get appended to a queue rather than
-- triggering an immediate upload. A flush check on each render frame
-- sends the whole batch as a single bulk POST after a short idle window.
-- Net effect: zero UI hitch even during multi-NM runs.
local pending_kills        = {}
local pending_changed_at   = nil
local PENDING_FLUSH_DELAY  = 2  -- seconds

local function queue_kill_for_upload(nm_name, tod)
    if not cfg or not cfg.nm_remote_enabled then return end
    if not cfg.nm_remote_url or cfg.nm_remote_url == '' then return end
    if not cfg.nm_remote_key or cfg.nm_remote_key == '' then return end

    -- If this NM is already pending, just update its tod (use the most
    -- recent recording, which is more accurate post-correction).
    for _, k in ipairs(pending_kills) do
        if k.name == nm_name then
            k.tod = tod
            pending_changed_at = os.time()
            return
        end
    end
    pending_kills[#pending_kills+1] = { name = nm_name, tod = tod }
    pending_changed_at = os.time()
end

-- Pop-item reports are queued here and dispatched from the render loop
-- (maybe_flush_pops), NOT spawned synchronously from text_in. Spawning
-- curl via io.popen takes 10-200ms on Windows (process creation + AV
-- scan of curl.exe), and text_in runs on the game thread BEFORE the
-- chat message is rendered. Blocking text_in that long can desync the
-- client from the server: incoming packets pile up, the server stops
-- getting keepalives, and the player sees HP/MP go to 0 and disappear
-- from /sea results while still being technically logged in.
-- Same fire-and-forget shape — response is discarded; an old bot that
-- 404s the endpoint is silently no-op'd.
local pending_pops = {}   -- list of {player=, item=, zone=, reporter=}, dispatched in render

local function queue_pop_for_upload(player, item, zone, reporter)
    if not cfg or not cfg.nm_remote_enabled then return end
    if not cfg.nm_remote_url or cfg.nm_remote_url == '' then return end
    if not cfg.nm_remote_key or cfg.nm_remote_key == '' then return end

    -- Append to render-time queue. No I/O, no process spawn here. `zone` is
    -- set only for Limbus chips and materials (see pop_zone_for); nil for everything else,
    -- in which case the flush omits it and the bot uses its own default.
    pending_pops[#pending_pops+1] = { player = player, item = item, zone = zone, reporter = reporter }
end

-- Drain pending_pops one entry per frame. Called from M.render(), where
-- a brief stall is much safer than in text_in (render runs after packet
-- processing has completed for the frame). At most one curl spawn per
-- render frame so a burst of multiple pops (rare — alliance dedup mostly
-- prevents this — but possible if dedup window has already expired)
-- doesn't multiply the stall.
local function maybe_flush_pops()
    if #pending_pops == 0 then return end
    if not cfg or not cfg.nm_remote_enabled then
        pending_pops = {}; return
    end
    if not cfg.nm_remote_url or cfg.nm_remote_url == '' then
        pending_pops = {}; return
    end
    if not cfg.nm_remote_key or cfg.nm_remote_key == '' then
        pending_pops = {}; return
    end
    -- Pull the oldest pending; leave the rest for subsequent frames.
    local p = table.remove(pending_pops, 1)
    local body = string.format('{"player":"%s","item":"%s"',
        json_escape(p.player), json_escape(p.item))
    if p.zone and p.zone ~= '' then
        -- Limbus chip or material: send the real zone so the bot overrides its per-chip
        -- default (which is wrong for Proto-Omega / Proto-Ultima runs).
        body = body .. string.format(',"zone":"%s"', json_escape(p.zone))
    end
    if p.reporter and p.reporter ~= '' then
        -- Who saw the line; the bot counts drops per reporter.
        body = body .. string.format(',"reporter":"%s"', json_escape(p.reporter))
    end
    body = body .. '}'
    curl_request_async('POST',
        build_url(cfg.nm_remote_url, '/api/nm/pop'), body)
end

local function maybe_flush_pending()
    if not pending_changed_at then return end
    if #pending_kills == 0 then return end
    if os.time() - pending_changed_at < PENDING_FLUSH_DELAY then return end
    if not cfg or not cfg.nm_remote_enabled then
        -- Sync got disabled while items were queued; drop the queue.
        pending_kills = {}; pending_changed_at = nil; return
    end

    local entries = {}
    for _, k in ipairs(pending_kills) do
        entries[#entries+1] = string.format(
            '{"name":"%s","tod":%d}', json_escape(k.name), k.tod)
    end
    local body = '{"kills":[' .. table.concat(entries, ',') .. ']}'

    curl_request_async('POST',
        build_url(cfg.nm_remote_url, '/api/nm/kills'), body)

    pending_kills = {}
    pending_changed_at = nil
end

------------------------------------------------------------
-- ASYNC HTTP REQUEST INFRASTRUCTURE
------------------------------------------------------------
-- One slot for user-driven calls (Refresh button, Update Server button,
-- kill uploads). 5s curl timeout, 7s watchdog. Single-flight: a second
-- click is rejected with "Request already in flight".
--
-- Spawns curl.exe directly via the Windows API (CreateProcessA) rather
-- than through Lua's io.popen. This matters because:
--
--   * io.popen("start /b cmd /c ...") spawns three nested processes
--     (start.exe → cmd.exe → curl.exe), and blocks the calling thread
--     for the entire setup. On Windows with AV, that's 10-200ms.
--   * CreateProcessA spawns one process directly with no pipe setup,
--     no shell, no AV scan of three executables. Typically <1ms.
--   * Ashita addons run on the game thread; that 10-200ms stall was
--     enough to delay incoming packet processing and trigger client
--     desyncs (HP/MP showing as 0, /sea showing offline, party state
--     stalling). The 1ms spawn is well under one frame and invisible.
--
-- Process tracking: we keep the Windows process HANDLE in the descriptor
-- and check WaitForSingleObject(handle, 0) once per ~10 frames to see
-- if curl has exited. No more polling for a .done marker file.

local pending_request = nil  -- in-flight short request, or nil

-- Build a unique temp-file prefix for one request. Same shape as before
-- so manual cleanup of left-behind files (rare; only after a crash) is
-- easy to recognize.
local function make_temp_prefix()
    local addon_dir = (addon and addon.path or '.'):gsub('[/\\]+$', '')
    return string.format('%s\\nm_async_%d_%d',
        addon_dir, os.time(), math.random(100000, 999999))
end

local function async_cleanup(p)
    -- Close Windows process/thread handles if we have them. Leaking
    -- these is a real kernel-object leak (not just memory) so we're
    -- defensive about closing them even if cleanup is called twice.
    if p.h_process and kernel32 then
        kernel32.CloseHandle(p.h_process); p.h_process = nil
    end
    if p.h_thread and kernel32 then
        kernel32.CloseHandle(p.h_thread);  p.h_thread  = nil
    end
    pcall(os.remove, p.body_path)
    pcall(os.remove, p.headers_path)
    if p.req_body_path then pcall(os.remove, p.req_body_path) end
end

-- Spawn one detached curl via CreateProcessA. Returns a descriptor table
-- on success, or (nil, error_string) on failure. The descriptor does NOT
-- include on_complete — callers attach that and stash the descriptor in
-- whichever slot they own.
local function spawn_curl_request(method, url, body_str, max_time_s)
    if not kernel32 then
        return nil, 'kernel32 FFI unavailable: ' .. (kernel32_err or '?')
    end
    if not cfg or not cfg.nm_remote_key or cfg.nm_remote_key == '' then
        return nil, 'No API key configured'
    end

    local prefix = make_temp_prefix()
    local body_path     = prefix .. '.body'
    local headers_path  = prefix .. '.headers'
    local req_body_path = nil

    if body_str then
        req_body_path = prefix .. '.req'
        local bf = io.open(req_body_path, 'wb')
        if not bf then return nil, 'cannot write request body file' end
        bf:write(body_str); bf:close()
    end

    -- Build the argv-style command line. CreateProcessA's lpCommandLine
    -- is parsed by the receiving process's argv parser (Microsoft CRT),
    -- not by a shell. So our existing quoting (each arg wrapped in
    -- double-quotes where needed) works the same way — the CRT parser
    -- strips outer quotes and preserves the quoted content as one arg.
    -- Key difference from the old cmd-based path: we no longer prepend
    -- `start "" /b cmd /c "..."` because we ARE the spawner now.
    local args = {
        'curl.exe',
        '-sS',
        '--ssl-no-revoke',
        '--connect-timeout', '2',
        '-m', tostring(max_time_s),
        '-X', method,
        '-H', '"Authorization: Bearer ' .. cfg.nm_remote_key .. '"',
        '-H', '"User-Agent: Codex-NM/1.0"',
        '-H', '"Accept: application/json"',
        '-o', '"' .. body_path .. '"',
        '-D', '"' .. headers_path .. '"',
    }
    if body_str then
        args[#args+1] = '-H'
        args[#args+1] = '"Content-Type: application/json"'
        args[#args+1] = '--data-binary'
        args[#args+1] = '"@' .. req_body_path .. '"'
    end
    args[#args+1] = '"' .. url .. '"'

    local cmdline = table.concat(args, ' ')

    -- CreateProcessA may modify lpCommandLine in place, so it has to be
    -- a mutable buffer rather than a Lua string. The +1 leaves room for
    -- the trailing NUL.
    local cmd_buf = ffi.new('char[?]', #cmdline + 1)
    ffi.copy(cmd_buf, cmdline)

    local si = ffi.new('STARTUPINFOA')
    si.cb = ffi.sizeof('STARTUPINFOA')
    local pi = ffi.new('PROCESS_INFORMATION')

    local ok = kernel32.CreateProcessA(
        nil,        -- lpApplicationName: let Windows resolve curl.exe
                    -- on PATH (curl ships in C:\Windows\System32 on
                    -- Windows 10 1803+ and 11).
        cmd_buf,    -- lpCommandLine
        nil, nil,   -- security attrs
        false,      -- bInheritHandles
        DETACHED_PROCESS,
        nil,        -- environment (inherit from parent)
        nil,        -- working directory (inherit from parent)
        si, pi)

    if ok == 0 then
        local err = kernel32.GetLastError()
        -- Most common cause: curl.exe missing (older Windows). Clean
        -- up the request body file we wrote so we don't leak it.
        if req_body_path then pcall(os.remove, req_body_path) end
        return nil, string.format('CreateProcessA failed (err=%d); curl.exe missing?', tonumber(err) or -1)
    end

    return {
        body_path     = body_path,
        headers_path  = headers_path,
        req_body_path = req_body_path,
        started_at    = os.time(),
        h_process     = pi.hProcess,
        h_thread      = pi.hThread,
    }
end

local function start_async_curl(method, url, body_str, on_complete)
    if pending_request then return false, 'busy' end
    local p, err = spawn_curl_request(method, url, body_str, 5)
    if not p then return false, err end
    p.on_complete = on_complete
    pending_request = p
    return true
end

-- Returns (true, code, body, errmsg) if the request finished (success or
-- failure), or (false) if still in flight. Does NOT touch the slot — the
-- caller is responsible for clearing its slot and calling async_cleanup.
local function check_curl_response(p, watchdog_s)
    -- Throttle the wait probe. At 60fps an unthrottled check is 60
    -- WaitForSingleObject syscalls per second for the request's lifetime.
    -- Probing every 10 frames is ~6Hz at 60fps / ~3Hz at 30fps. Adds
    -- ≤150ms latency for snappy 5s button requests (imperceptible).
    p.frames_since_check = (p.frames_since_check or 999) + 1
    if p.frames_since_check < 10 then
        return false
    end
    p.frames_since_check = 0

    if not p.h_process or not kernel32 then
        -- Defensive: shouldn't happen, but if the handle is gone treat
        -- as a failed request rather than looping forever.
        return true, 0, '', 'no process handle'
    end

    -- WaitForSingleObject with timeout=0 is a non-blocking poll.
    -- WAIT_OBJECT_0 means the process exited; WAIT_TIMEOUT means it's
    -- still running.
    local result = tonumber(kernel32.WaitForSingleObject(p.h_process, 0))

    if result == WAIT_TIMEOUT then
        if os.time() - p.started_at > watchdog_s then
            -- Curl hung past the watchdog. Force-kill it; the call
            -- itself is asynchronous (returns immediately, kernel does
            -- the termination on its own thread).
            kernel32.TerminateProcess(p.h_process, 1)
            return true, 0, '', 'Request timed out'
        end
        return false
    end

    if result ~= WAIT_OBJECT_0 then
        -- WAIT_FAILED or some other unexpected state. Treat as done
        -- with error so we don't loop forever.
        return true, 0, '', string.format('WaitForSingleObject -> 0x%x', result)
    end

    -- Process exited. Read the response files curl wrote.
    local hf = io.open(p.headers_path, 'rb')
    local headers = (hf and hf:read('*a')) or ''
    if hf then hf:close() end

    local bf = io.open(p.body_path, 'rb')
    local body = (bf and bf:read('*a')) or ''
    if bf then bf:close() end

    -- Parse status code from first response line "HTTP/x.x NNN ..."
    local code = tonumber(headers:match('HTTP/[%d.]+%s+(%d+)') or '0') or 0
    return true, code, body, nil
end

-- Called from M.render() each frame. Cheap when nothing's pending.
local function poll_pending_request()
    if not pending_request then return end
    local done, code, body, err = check_curl_response(pending_request, 7)
    if not done then return end
    local p = pending_request
    pending_request = nil
    async_cleanup(p)
    if p.on_complete then p.on_complete(code, body, err) end
end

-- GET the current crowdsourced ToDs and merge into cfg.nm_tods.
-- "Merge" rule: server tod overrides local only if (a) we have no local tod,
-- or (b) server tod is more recent (i.e. someone killed it again after
-- our last record). This keeps the in-game window self-correcting if
-- another raid kills the NM while we're not online to see the chat.
-- Returns (ok, message) for the UI. Fires the request asynchronously and
-- updates sync_status when the response lands; UI will see "Fetching..."
-- briefly, then the result.
-- Apply a parsed /api/nm/status response body to cfg.nm_tods.
-- Used by both the manual Refresh button (fetch_remote_tods) and the
-- periodic auto-fetch loop; one merge path keeps behavior consistent.
local function apply_status_response(body)
    local data = json_decode(body)
    if not data or type(data.monsters) ~= 'table' then
        return false, 'Bad response from server'
    end
    local applied = 0
    local skipped_stale = 0
    local fetch_now = os.time()
    cfg.nm_tods = cfg.nm_tods or {}
    for _, m in ipairs(data.monsters) do
        if type(m) == 'table' and m.name and type(m.tod) == 'number' and m.tod > 0 then
            local rec = DB.BY_NAME[m.name]
            if is_stale_tod(rec, m.tod, fetch_now) then
                -- Server still has stale data; drop it on the floor.
                -- Bot should be doing the same cleanup server-side; this
                -- is just defensive.
                skipped_stale = skipped_stale + 1
            else
                local local_tod = cfg.nm_tods[m.name] or 0
                if m.tod > local_tod then
                    cfg.nm_tods[m.name] = m.tod
                    applied = applied + 1
                end
            end
        end
    end
    -- Also prune any local entries that aged out while we were away.
    -- prune_stale_tods does its own settings.save() + export_status_json
    -- when it actually prunes something; we only need to handle the
    -- "no prune but new applies" case here so we don't end up with two
    -- back-to-back synchronous file writes on the same merge.
    local pruned = prune_stale_tods()
    if applied > 0 and pruned == 0 then
        settings.save()
        export_status_json()
    elseif applied > 0 and pruned > 0 then
        -- prune_stale_tods already saved + exported; cfg.nm_tods we
        -- mutated for the apply path is part of the same table prune
        -- walked, so the save it did includes our new ToDs too.
    end
    local msg = string.format('OK — %d update%s applied',
        applied, applied == 1 and '' or 's')
    if skipped_stale > 0 then
        msg = msg .. string.format(' (%d stale skipped)', skipped_stale)
    end
    if pruned > 0 then
        msg = msg .. string.format(' (%d local pruned)', pruned)
    end
    return true, msg
end

local function fetch_remote_tods()
    local function set_status(msg)
        sync_status.last_sync_at  = os.time()
        sync_status.last_sync_msg = msg or ''
    end

    if not cfg then set_status('Codex still loading; try again'); return false end
    if not cfg.nm_remote_url or cfg.nm_remote_url == '' then
        set_status('No remote URL configured'); return false
    end
    if not cfg.nm_remote_key or cfg.nm_remote_key == '' then
        set_status('No API key configured'); return false
    end
    if pending_request then
        set_status('Request already in flight; please wait')
        return false
    end

    set_status('Fetching...')

    local url = build_url(cfg.nm_remote_url, '/api/nm/status')
    local ok, err = start_async_curl('GET', url, nil, function(code, body, errmsg)
        if errmsg then
            set_status('curl: ' .. errmsg); return
        end
        if code ~= 200 then
            set_status(string.format('Server returned HTTP %d', code)); return
        end
        local ok2, msg = apply_status_response(body)
        if not ok2 then set_status(msg); return end
        set_status(msg)
    end)
    if not ok then set_status('Failed to start: ' .. (err or '?')); return false end
    return true
end
M.fetch_remote_tods = fetch_remote_tods

------------------------------------------------------------
-- AUTO-FETCH FROM SERVER
------------------------------------------------------------
-- Periodically pulls fresh ToDs from the bot so kills made by other
-- addon users propagate to this client. Fires once on load, then every
-- 5 minutes after. Gated identically to the manual Refresh button: only
-- runs when URL+key are configured.
--
-- 5-minute cadence is chosen as a balance: short enough that NM-camp
-- info feels live (sky NMs have 2-3 hour respawn windows, so a few
-- minutes of staleness is meaningless), long enough that we're only
-- spawning one curl every 5 minutes — minimal background work, no
-- continuous HTTP traffic, no client/server desync risk from frequent
-- spawns. Manual Refresh remains available for on-demand updates.
local AUTO_FETCH_INTERVAL_S = 5 * 60    -- 5 min between scheduled pulls
local AUTO_FETCH_RETRY_S    = 60        -- short retry if fetch couldn't start
                                        -- (not configured / request in flight)
local next_auto_fetch_at    = 0         -- 0 -> fire on first render after load

local function maybe_auto_fetch()
    if not cfg then return end
    if not cfg.nm_remote_url or cfg.nm_remote_url == '' then return end
    if not cfg.nm_remote_key or cfg.nm_remote_key == '' then return end

    local now = os.time()
    if now < next_auto_fetch_at then return end

    -- fetch_remote_tods returns true if a request actually started.
    -- Failed-to-start (single-flight collision, missing config) -> short
    -- retry; started -> wait the full interval before the next pull.
    local started = fetch_remote_tods()
    next_auto_fetch_at = now + (started and AUTO_FETCH_INTERVAL_S
                                         or AUTO_FETCH_RETRY_S)
end

-- Push every local ToD up to the server. Useful when auto-upload was off
-- when kills happened, or to manually re-sync after the server's persistent
-- storage was wiped (e.g. Render free tier redeploy). Returns (ok, msg).
local function push_all_tods()
    local function set_status(msg)
        sync_status.last_sync_at  = os.time()
        sync_status.last_sync_msg = msg or ''
    end

    if not cfg then set_status('Codex still loading; try again'); return false end
    if not cfg.nm_remote_url or cfg.nm_remote_url == '' then
        set_status('No remote URL configured'); return false
    end
    if not cfg.nm_remote_key or cfg.nm_remote_key == '' then
        set_status('No API key configured'); return false
    end
    if pending_request then
        set_status('Request already in flight; please wait'); return false
    end

    -- Build a single bulk-upload body: {"kills":[{"name":"X","tod":N}, ...]}
    -- Stale entries (past max + 30 min) are skipped so we don't repopulate
    -- server-side data the bot just cleaned up.
    cfg.nm_tods = cfg.nm_tods or {}
    local entries = {}
    local push_now = os.time()
    for name, tod in pairs(cfg.nm_tods) do
        if type(tod) == 'number' and tod > 0 then
            local rec = DB.BY_NAME[name]
            if not is_stale_tod(rec, tod, push_now) then
                entries[#entries+1] = string.format(
                    '{"name":"%s","tod":%d}', json_escape(name), tod)
            end
        end
    end
    if #entries == 0 then
        set_status('No local ToDs to push'); return false
    end
    local body = '{"kills":[' .. table.concat(entries, ',') .. ']}'
    local entry_count = #entries

    set_status('Pushing...')
    local ok, err = start_async_curl(
        'POST', build_url(cfg.nm_remote_url, '/api/nm/kills'), body,
        function(code, resp_body, errmsg)
            if errmsg then
                set_status('curl: ' .. errmsg); return
            end
            if code ~= 200 then
                set_status(string.format('Server returned HTTP %d', code)); return
            end
            local data = json_decode(resp_body or '')
            if type(data) == 'table' and type(data.accepted) == 'number' then
                local rej = data.rejected or 0
                if rej > 0 then
                    set_status(string.format('Pushed %d, %d rejected',
                        data.accepted, rej)); return
                end
                set_status(string.format('Pushed %d ToD%s to server',
                    data.accepted, data.accepted == 1 and '' or 's'))
                return
            end
            set_status(string.format('Pushed %d ToD%s to server',
                entry_count, entry_count == 1 and '' or 's'))
        end)
    if not ok then set_status('Failed to start: ' .. (err or '?')); return false end
    return true
end
M.push_all_tods     = push_all_tods
M.sync_status       = sync_status
M.DB                = DB    -- expose for UI code that needs the NM list


------------------------------------------------------------
-- HELPERS
------------------------------------------------------------
-- Format a duration in seconds as "Xh Ym" / "Xm Ys" / "Xs"
local function fmt_dur(sec)
    sec = math.floor(sec)
    if sec < 0 then sec = 0 end
    local d = math.floor(sec / 86400)
    local h = math.floor((sec % 86400) / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if d > 0 then return string.format('%dd %02dh', d, h) end
    if h > 0 then return string.format('%dh %02dm', h, m) end
    if m > 0 then return string.format('%dm %02ds', m, s) end
    return string.format('%ds', s)
end

-- Compute status for a single NM. Returns:
--   status_str   the text to show (e.g. "Window 1h 23m")
--   r,g,b        the row's text color
--   sort_key     used to sort rows: lower = higher priority
local function status_for(rec, tod, now)
    -- No ToD recorded yet -> dim grey
    if tod == nil or tod == 0 then
        return '--', 0.55, 0.58, 0.65, 9000000  -- sort to bottom
    end

    -- ToD recorded but no respawn data -> "??? Hh Mm"
    if rec.respawn_min_s == nil or rec.respawn_max_s == nil then
        local since = now - tod
        return string.format('??? %s', fmt_dur(since)), 0.75, 0.78, 0.82, 8000000 + since
    end

    local since         = now - tod
    local until_window  = rec.respawn_min_s - since
    local past_max      = since - rec.respawn_max_s

    if until_window > 0 then
        -- Cooldown. Red until 30 minutes out, yellow inside the 30-min
        -- pre-warning band so users know to start watching.
        if until_window <= 30 * 60 then
            return string.format('Dead %s', fmt_dur(until_window)),
                   1.00, 0.85, 0.30,                 -- yellow
                   2000000 + until_window
        end
        return string.format('Dead %s', fmt_dur(until_window)),
               1.00, 0.40, 0.40,                     -- red
               2000000 + until_window
    elseif past_max <= 0 then
        -- Inside the spawn window. Show the 10-minute lottery slot
        -- progression: every 10 min the game rolls for a pop, so the
        -- relevant countdown is "time until the next 10-min boundary".
        --   slot index    = how many 10-min ticks have passed
        --   slot total    = number of slots in the entire window
        --   secs_to_next  = time remaining in the current slot
        local secs_into_window = since - rec.respawn_min_s
        local slot_idx = math.floor(secs_into_window / 600) + 1
        local total    = math.max(1, math.floor((rec.respawn_max_s - rec.respawn_min_s) / 600))
        local secs_to_next = 600 - (secs_into_window % 600)
        local label
        if total > 1 then
            label = string.format('Window %d/%d (%s)', slot_idx, total, fmt_dur(secs_to_next))
        else
            label = string.format('Window (%s)', fmt_dur(secs_to_next))
        end
        return label,
               0.45, 0.95, 0.45,                     -- green (in window = go now)
               1000000 - secs_into_window  -- bigger time-in-window = lower sort key = higher priority
    else
        -- Past max window. For NMs with min == max (lottery spawns: Despot,
        -- Steam Cleaner), this means the NM is simply Open — available to
        -- pop on the next lottery roll, not "overdue". For NMs with a
        -- distinct max (fixed window), it means the window has elapsed
        -- and the spawn is forced/guaranteed.
        if rec.respawn_min_s == rec.respawn_max_s then
            return string.format('Open %s', fmt_dur(past_max)),
                   0.45, 0.95, 0.45,                 -- green (lottery still actionable)
                   1000000 - past_max                -- sort high but below window-state NMs
        end
        return string.format('Forced %s', fmt_dur(past_max)),
               1.00, 0.40, 0.40,                     -- red (overdue / camp now)
               -past_max                             -- most overdue floats highest
    end
end

------------------------------------------------------------
-- KILL DETECTION
------------------------------------------------------------
-- Strip color/control codes (FFXI auto-translate brackets etc.)
local function sanitize(line)
    if not line then return '' end
    line = line:gsub('\x1e.', ''):gsub('\x1f.', ''):gsub('\x7f.', '')
    line = line:gsub('%c', '')
    return line
end

-- When set, the next render frame should call settings.save() and
-- export_status_json() to persist recent record_kill/prune changes.
-- We can't do that synchronously from text_in (game thread blocking
-- on disk I/O can desync the client from the server), so we mark a
-- flag and let M.render() do the writes.
local pending_settings_save = false

-- Called from M.render(). Cheap when nothing's dirty.
local function maybe_persist_pending()
    if not pending_settings_save then return end
    pending_settings_save = false
    settings.save()
    export_status_json()
end

-- Record a NM kill. Writes ToD for the named NM and any shared partner.
-- ToD = chat-line time + 18s, since FFXI's actual server-side death
-- happens roughly 18 seconds after the death line appears in chat
-- (the chat is delayed relative to the server's spawn timer base).
local function record_kill(nm_name)
    local rec = DB.BY_NAME[nm_name]
    if rec == nil then return end
    -- Pop-item NMs (e.g. Curtana via "Obtained: Curtana"): the message
    -- fires at item pickup time, no server lag offset needed.
    -- Standard kills: chat death line lags ~18s behind the server's
    -- actual ToD that the spawn timer keys off of.
    local now = os.time() + (rec.pop_item and 0 or 18)
    cfg.nm_tods = cfg.nm_tods or {}
    cfg.nm_tods[rec.name] = now
    if rec.shares_with and DB.BY_NAME[rec.shares_with] then
        cfg.nm_tods[rec.shares_with] = now
    end
    -- Defer disk writes to the render loop. We're called from text_in
    -- (the chat callback, which runs on the game thread before the
    -- message is rendered); blocking it on synchronous settings.save +
    -- export_status_json can stall packet processing long enough to
    -- desync the player from the server. The flag is processed by
    -- maybe_persist_pending in M.render().
    pending_settings_save = true
    queue_kill_for_upload(rec.name, now)
    if rec.shares_with then queue_kill_for_upload(rec.shares_with, now) end
end

-- Try to extract an NM name from a chat line, then record if it matches.
-- Handles three formats:
--   "<player> defeats <NM>."           -- standard kill line
--   "[The] <NM> falls to the ground."  -- alternate kill line (Faust, Steam Cleaner)
--   "Obtained: <item>"                 -- pop-item NMs: time-of-pickup is what
--                                         starts the respawn timer
local function try_parse_kill(line)
    -- 1) Pop-item / "Obtained: X" branch (e.g. Curtana ???).
    --    The item name itself is the NM name in our DB.
    local obtained = line:match('Obtained: ([^%.]+)%.?')
    if obtained then
        obtained = obtained:gsub('%s+$', '')
        if DB.BY_NAME[obtained] then
            record_kill(obtained)
            return
        end
    end

    -- 2) Alternate kill line: "<NM> falls to the ground." Proper-named NMs
    --    have no article ("Faust falls to the ground."), others do ("The
    --    Steam Cleaner falls ..."), so "The" is optional and stripped after.
    --    The name must start with a letter, so a timestamp or other prefix
    --    never becomes part of it. Safe to match generically since we only
    --    record_kill when the captured name is in our DB.
    local fallen = line:match("(%a[%w' %-]*) falls to the ground")
    if fallen then
        fallen = fallen:gsub('^[Tt]he%s+', '')
        if DB.BY_NAME[fallen] then
            record_kill(fallen)
            return
        end
    end

    -- 3) Standard "<player> defeats <NM>." / "...defeats the <NM>." branch.
    local captured = line:match('defeats? ([^%.]+)%.')
    if not captured then return end

    -- Trim trailing whitespace just in case
    captured = captured:gsub('%s+$', '')

    if DB.BY_NAME[captured] then
        record_kill(captured)
        return
    end
    -- Try with leading "the " removed (for generic mobs: "defeats the X")
    -- This intentionally still matches NMs that don't start with "the".
    local stripped = captured:gsub('^[Tt]he%s+', '')
    if stripped ~= captured and DB.BY_NAME[stripped] then
        record_kill(stripped)
    end
end

-- Best-effort local player name lookup via Ashita's party memory manager.
-- Index 0 is always self. Returns nil if Ashita isn't available (e.g.
-- during unit-test runs without the game) or if we're at the title screen
-- and the party slot hasn't been populated yet. Cheap; called only when
-- we see an "Obtained: <pop-item>." line, which is rare.
local function get_local_player_name()
    if not AshitaCore then return nil end
    local mm = AshitaCore:GetMemoryManager()
    if not mm then return nil end
    local party = mm:GetParty()
    if not party then return nil end
    local name = party:GetMemberName(0)
    if not name then return nil end
    name = name:gsub('\0', '')
    -- A '' or null-only string means "not logged in yet". Treat as missing.
    if name == '' then return nil end
    return name
end

-- Limbus is only ever two game zones: every corner, tower, central, and boss
-- battlefield of Apollyon reports as "Apollyon", and likewise the whole of
-- Temenos reports as "Temenos" (the sub-areas are battlefields inside a single
-- zone, not distinct zones). So the specific sub-area a chip "normally" comes
-- from can't be read from the client — but the parent zone can, and that's the
-- honest, always-correct zone for a chip drop regardless of which battlefield
-- (corner/tower vs a Proto-Omega/Proto-Ultima run) it dropped in.
local LIMBUS_ZONES = { ['apollyon'] = true, ['temenos'] = true }

-- Current zone name via Ashita's memory + resource managers, mirroring
-- get_local_player_name's defensive nil-checks. Returns nil when Ashita isn't
-- available or we're not logged in (GetMemberZone(0) == 0 at the title screen).
local function get_current_zone_name()
    if not AshitaCore then return nil end
    local mm = AshitaCore:GetMemoryManager()
    if not mm then return nil end
    local party = mm:GetParty()
    if not party then return nil end
    local zone_id = party:GetMemberZone(0)
    if not zone_id or zone_id == 0 then return nil end
    local rm = AshitaCore:GetResourceManager()
    if not rm then return nil end
    local name = rm:GetString('zones.names', zone_id)
    if not name then return nil end
    name = name:gsub('\0', ''):gsub('^%s+', ''):gsub('%s+$', '')
    if name == '' then return nil end
    return name
end

-- Return the current zone name ONLY when it's a Limbus zone; nil otherwise.
-- Attaching a zone only for Limbus keeps Sky/Sea pop reports byte-for-byte
-- identical to before (the bot keeps its own zone defaults for those), so this
-- change is scoped entirely to the Limbus chip mislabeling it fixes.
local function get_limbus_zone_name()
    local z = get_current_zone_name()
    if z and LIMBUS_ZONES[z:lower()] then return z end
    return nil
end

-- Materials only count when they drop in an event zone (Sky / Sea / Limbus /
-- the six HorizonXI HENM zones);
-- anywhere else (a quest reward in Tavnazian Safehold, a field drop) is
-- ignored. Matched on a distinctive part of the zone name, since the game's
-- names vary ("The Celestial Nexus", "Grand Palace of Hu'Xzoi"). The bot
-- applies the same rule.
local MATERIAL_ZONE_PARTS = {
    "ru'aun", "ve'lugannon", "ru'avitau", 'celestial nexus',        -- Sky
    "al'taieu", "hu'xzoi", "ru'hmet", 'empyreal paradox',           -- Sea
    'apollyon', 'temenos',                                          -- Limbus
    'jugner forest', 'rolanberry fields', 'sauromugue champaign',   -- HENM tier 1
    'misareaux coast', 'yhoator jungle', 'lufaise meadows',         -- HENM tier 2
}

local function material_zone_ok(zone)
    if not zone then return false end
    local z = zone:lower()
    for i = 1, #MATERIAL_ZONE_PARTS do
        if z:find(MATERIAL_ZONE_PARTS[i], 1, true) then return true end
    end
    return false
end

-- Zone to send with a pop report: the current zone for materials (the bot
-- files them under Sky / Sea / Limbus by it), the Limbus zone for chips,
-- nil otherwise (the bot keeps its own default).
local function pop_zone_for(item)
    if MATERIAL_ITEMS[item] then return get_current_zone_name() end
    return get_limbus_zone_name()
end

-- Match "<player> obtains <article> <item>." for the pop-item allowlist
-- and report it to the bot. This is the alliance-wide broadcast every
-- member sees when one of them receives the drop — distinct from the
-- recipient-only "Obtained: <item>" message try_parse_kill handles for
-- Curtana ToD tracking. Both paths can fire on the same drop; they
-- update different state and the bot dedups pop reports across
-- alliance members.
--
-- Recipient-only "Obtained: <item>." is also handled here so that a
-- solo player (or a player whose alliance-mates aren't running the
-- addon) still gets their drop announced. We look up our own player
-- name via the party memory manager for that path.
local function try_parse_pop(line)
    -- Third-person alliance broadcast: "Kalrir obtains an autumnstone."
    -- FFXI player names are alphabetic, 3-15 chars, first letter cap.
    -- NOT anchored at line start: chat-mod addons (or some Ashita configs)
    -- prepend "[HH:MM:SS] " to message_modified before text_in handlers
    -- see it, which would defeat a `^` anchor. The trailing `%.` is our
    -- boundary marker for the item name; we keep that so we don't slurp
    -- past the period into anything that follows.
    local player, raw_item = line:match('(%a+) obtains ([^%.]+)%.')
    if player and raw_item then
        -- pop_item_key strips the article so "an autumnstone" / "a
        -- winterstone" / "the gem of the north" / "Curtana" all key the same
        -- table entry.
        local item = pop_item_key(raw_item)
        if item then
            -- For Limbus chips, attach the real parent zone ("Apollyon" /
            -- "Temenos") so the bot doesn't mislabel a Proto-Omega/Ultima-run
            -- drop with the corner/tower it assumes from the item name; for
            -- materials, the current zone. nil (non-Limbus zone, or Ashita
            -- unavailable) -> bot keeps its default.
            local zone = pop_zone_for(item)
            if MATERIAL_ITEMS[item] and not material_zone_ok(zone) then return end
            queue_pop_for_upload(player, item, zone, get_local_player_name())
        end
        return
    end

    -- First-person recipient-only message: "Obtained: gem of the east."
    -- This line fires for the player who actually got the drop and is
    -- NOT shown to anyone else, so the third-person branch above can't
    -- cover this case if no other alliance member is running the addon.
    -- Same anchor reasoning as above.
    local self_item = line:match('Obtained: ([^%.]+)%.')
    if self_item then
        local item = pop_item_key(self_item)
        -- Materials only count from "obtains" lines (treasure pool drops);
        -- "Obtained:" is how quest and NPC rewards show up (a quest's
        -- Behemoth hide is not a drop).
        if item and not MATERIAL_ITEMS[item] then
            local me = get_local_player_name()
            if me then
                queue_pop_for_upload(me, item, pop_zone_for(item), me)
            end
            -- If we couldn't resolve our own name (e.g. logged out, addon
            -- loaded mid-zone), drop silently. The drop is still in our
            -- inventory; the bot will just miss the announcement.
        end
        return
    end

    -- NOTE: "You find <item> on the Aura Pot/Statue." is deliberately NOT
    -- reported. It is the ordinary treasure-pool drop line ("Aura Pot" /
    -- "Aura Statue" are the mobs), shown to EVERY alliance member, and it
    -- never says who will get the item. Reporting it under our own name made
    -- every Codex user claim each drop (and the later "<player> obtains" line
    -- arrives minutes after, outside every dedup window), so one Flask showed
    -- up 3+ times in Discord. Diorite / Flask drops are reported from the
    -- "<player> obtains" / "Obtained:" lines above, like every other pop item.
end

------------------------------------------------------------
-- M.text_in -- listen for kill messages
------------------------------------------------------------
function M.text_in(e)
    if not cfg then return end
    local raw = e.message_modified or e.message or ''
    -- Same cleaning as sanitize(), done once per line by the host.
    local line = (helpers and helpers.chat_clean) and helpers.chat_clean(raw) or sanitize(raw)
    if line == '' then return end
    -- Fast path: only run regex if a relevant distinctive substring is
    -- present. These substrings are chosen to be specific to the lines
    -- we actually parse, not just words that *appear* in them:
    --
    --   'defeats'             — kill line "X defeats Y." (note the 's':
    --                           tight match rejects "is defeated", etc.)
    --   ' falls to the ground'— alternate kill line (Steam Cleaner & co).
    --                           NOT just 'falls' — that matched Utsusemi
    --                           "The shadows fall behind <player>." which
    --                           fires constantly during combat and made
    --                           us run the kill regex on every shadow loss.
    --   'Obtained:'           — first-person item pickup
    --   ' obtains '           — third-person item pickup; bookended with
    --                           spaces so partial words don't trip it.
    --   (Aura Pot/Statue "You find ..." pool lines are intentionally not
    --    matched; see the note at the end of try_parse_pop.)
    --
    -- We always run detection (even when the window is hidden) so ToDs
    -- and pop reports happen regardless of UI state.
    if not (line:find('defeats',              1, true)
         or line:find(' falls to the ground', 1, true)
         or line:find('Obtained:',            1, true)
         or line:find(' obtains ',            1, true)) then
        return
    end
    try_parse_kill(line)
    try_parse_pop(line)
end

------------------------------------------------------------
-- M.render -- main NM list window
------------------------------------------------------------
-- Cached NM window rows (see the row build in M.render).
local nm_rows, nm_rows_sec, nm_rows_sig = {}, nil, nil

-- Window text helper, defined once instead of as a new closure every frame.
-- M.render sets nm_dt (draw list, font, size, scale ratio) before use.
local nm_dt = { dl = nil, font = nil, fs = 0, ratio = 1 }
local nm_dt_p, nm_dt_c, nm_dt_d = { 0, 0 }, { 0, 0, 0, 0 }, { 0, 0 }
local function nm_draw_text(text, cr, cg, cb, ca)
    local st = nm_dt
    local tx, ty = imgui.GetCursorScreenPos()
    nm_dt_p[1] = tx; nm_dt_p[2] = ty
    nm_dt_c[1] = cr; nm_dt_c[2] = cg; nm_dt_c[3] = cb; nm_dt_c[4] = ca
    st.dl:AddText(st.font, st.fs, nm_dt_p, imgui.GetColorU32(nm_dt_c), text)
    local tw = imgui.CalcTextSize(text)
    nm_dt_d[1] = tw * st.ratio; nm_dt_d[2] = st.fs
    imgui.Dummy(nm_dt_d)
end

-- Table layout state for the NM window, kept at file level so M.render
-- builds no tables per frame.
--   tbl_sz   : outer size passed to BeginTable ({0, 0} = fill the window)
--   tflags   : table flags, resolved on first use (constants vary by client)
--   head_u32 : header row tint, converted once
--   gap_d    : spacer between the server buttons and the table
local NMW = { tbl_sz = { 0, 0 }, gap_d = { 0, 2 }, tflags = nil, head_u32 = nil }

-- Table colors: transparent rows with a faint alternate stripe, border
-- lines in the Codex border color. Never mutate these tables.
local NM_TBL_COL = {
    head   = { 0.17, 0.16, 0.24, 1.00 },
    row    = { 0.00, 0.00, 0.00, 0.00 },
    alt    = { 1.00, 1.00, 1.00, 0.035 },
    border = { 0.28, 0.26, 0.38, 0.90 },
}

local function nm_table_flags()
    if not NMW.tflags then
        NMW.tflags = bit.bor(ImGuiTableFlags_RowBg or 0,
                             ImGuiTableFlags_BordersInnerH or 0,
                             ImGuiTableFlags_SizingFixedFit or 0)
    end
    return NMW.tflags
end

-- Pushes the table colors this client defines; returns the count pushed.
local function nm_table_colors_push()
    local n = 0
    if ImGuiCol_TableRowBg ~= nil then
        imgui.PushStyleColor(ImGuiCol_TableRowBg, NM_TBL_COL.row); n = n + 1
    end
    if ImGuiCol_TableRowBgAlt ~= nil then
        imgui.PushStyleColor(ImGuiCol_TableRowBgAlt, NM_TBL_COL.alt); n = n + 1
    end
    if ImGuiCol_TableBorderLight ~= nil then
        imgui.PushStyleColor(ImGuiCol_TableBorderLight, NM_TBL_COL.border); n = n + 1
    end
    return n
end

-- Tints the current (header) row. Optional: skipped if unsupported.
local function nm_header_bg()
    if not imgui.TableSetBgColor or ImGuiTableBgTarget_RowBg0 == nil then return end
    if not NMW.head_u32 then NMW.head_u32 = imgui.GetColorU32(NM_TBL_COL.head) end
    pcall(imgui.TableSetBgColor, ImGuiTableBgTarget_RowBg0, NMW.head_u32)
end

-- Hover details for one monster (name cell).
local function nm_row_tooltip(rec)
    imgui.BeginTooltip()
    imgui.PushStyleColor(ImGuiCol_Text, _K[13])
    imgui.Text(rec.name)
    imgui.PopStyleColor(1)
    imgui.PushStyleColor(ImGuiCol_Text, _K[14])
    imgui.Text(string.format('Zone: %s', rec.zone or '?'))
    imgui.Text(string.format('Level: %s', rec.level or '?'))
    if rec.respawn_min_s and rec.respawn_max_s then
        if rec.respawn_min_s == rec.respawn_max_s then
            imgui.Text(string.format('Respawn: %s', fmt_dur(rec.respawn_min_s)))
        else
            imgui.Text(string.format('Respawn: %s - %s',
                fmt_dur(rec.respawn_min_s), fmt_dur(rec.respawn_max_s)))
        end
    else
        imgui.Text('Respawn: Unknown')
    end
    imgui.PopStyleColor(1)
    if rec.notes then
        imgui.PushStyleColor(ImGuiCol_Text, _K[15])
        imgui.Text(rec.notes)
        imgui.PopStyleColor(1)
    end
    if rec.verify then
        imgui.PushStyleColor(ImGuiCol_Text, _K[16])
        imgui.Text('Timer marked "Verification Needed".')
        imgui.PopStyleColor(1)
    end
    imgui.EndTooltip()
end

function M.render()
    if not cfg then return end

    -- Auto-clear ToDs that are 30+ minutes past their max respawn window.
    -- Throttled to once per minute since the granularity of staleness is
    -- in minutes, not frames. Runs before show_nm gate so cleanup happens
    -- even with the panel hidden.
    local _now = os.time()
    if _now - last_prune_at >= 60 then
        last_prune_at = _now
        prune_stale_tods()
    end

    -- Auto-pull latest ToDs from the bot (once on load, then every 5 min).
    -- Cheap when nothing is due; only fires the actual fetch when the
    -- next-scheduled timestamp has been reached.
    maybe_auto_fetch()

    -- Persist any pending record_kill state to disk + JSON export.
    -- record_kill defers these writes out of text_in to avoid stalling
    -- the game thread on synchronous I/O (which can cause HP/MP desync,
    -- /sea-offline, and other "client thinks the server doesn't see me"
    -- symptoms). Cheap when nothing's dirty.
    maybe_persist_pending()

    -- Flush any pending kill uploads (cheap, frame-rate-friendly check —
    -- only does real work after the debounce window has elapsed). Run
    -- this BEFORE the show_nm check so uploads happen even with the
    -- window hidden.
    maybe_flush_pending()

    -- Flush at most one pending pop-item report per frame. Pop reports
    -- are queued (not spawned) from text_in to keep the game thread
    -- responsive; this dispatches one curl spawn per render frame.
    maybe_flush_pops()

    -- Poll for any in-flight Refresh/Update Server response. Cheap when
    -- nothing's pending; reads files only when the curl process has finished.
    poll_pending_request()

    -- Reap any finished fire-and-forget uploads (kill batches, pop reports).
    -- Throttled internally and walks an O(n) list that's typically empty or
    -- has 1-2 entries. Closes kernel handles and deletes the body temp file.
    reap_finished_uploads()

    if not cfg.show_nm then return end
    if cfg.nm_hide_on_menu and helpers.is_menu_open() then return end

    if vt.nm_first_draw then
        imgui.SetNextWindowPos({ cfg.nm_win_x, cfg.nm_win_y }, ImGuiCond_Always)
        imgui.SetNextWindowSize({ cfg.nm_win_w or 480, cfg.nm_win_h or 220 }, ImGuiCond_Always)
        vt.nm_first_draw = false
    end

    local scale   = 1.0  -- UI scale removed; nm_font_scale handles all sizing now
    local padding = { 10.0 * scale, 8.0 * scale }
    local spacing = { 6.0 * scale, 4.0 * scale }

    imgui.PushStyleColor(ImGuiCol_WindowBg,  { cfg.nm_bg_color_r, cfg.nm_bg_color_g, cfg.nm_bg_color_b, cfg.nm_bg_color_a })
    imgui.PushStyleColor(ImGuiCol_Border,    _K[1])
    -- Same title bar color in all three states (active/inactive/collapsed)
    -- so the bar looks consistent whether the window is open or collapsed.
    local title_col = { 0.18, 0.16, 0.24, 1.0 }
    imgui.PushStyleColor(ImGuiCol_TitleBg,          title_col)
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,    title_col)
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed, title_col)
    -- Button colors (also style the X close button's hover circle).
    imgui.PushStyleColor(ImGuiCol_Button,           _K[2])
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,    _K[3])
    imgui.PushStyleColor(ImGuiCol_ButtonActive,     _K[4])
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,   5.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, 1.0)
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,    padding)
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,      spacing)

    local flags = bit.bor(
        ImGuiWindowFlags_NoFocusOnAppearing,
        cfg.nm_lock_ui and ImGuiWindowFlags_NoMove or 0
    )

    local begin_ok = imgui.Begin('Notorious Monsters###NotoriousMonsters_codex', vt.nm_open, flags)

    -- ImGui's native X close button writes vt.nm_open[1] = false when clicked.
    -- Sync that back to cfg.show_nm so the choice persists across zones/reloads.
    -- Skip when vt.zoning is true (zone transitions can transiently hide).
    if not vt.zoning and not vt.nm_open[1] and cfg.show_nm then
        cfg.show_nm = false
        settings.save()
    end

    -- Title-bar gear icon: drawn just left of the native X close button.
    -- Drawn AFTER Begin (so it lands on top of the title bar's own drawing),
    -- and OUTSIDE the begin_ok branch (so it remains visible/clickable when
    -- the window is collapsed).
    helpers.draw_titlebar_gear('nm', scale, function()
        vt.config_open[1] = not vt.config_open[1]
        vt.cfg_tab = 3
    end)

    if begin_ok then
        local ok_inner, inner_err = pcall(function()
        local font      = imgui.GetFont()
        local base_font = imgui.GetTextLineHeight()
        local fs        = cfg.nm_font_scale * base_font * scale
        local fs_ratio  = fs / base_font
        local dl        = imgui.GetWindowDrawList()

        nm_dt.dl, nm_dt.font, nm_dt.fs, nm_dt.ratio = dl, font, fs, fs_ratio
        local draw_nm_text = nm_draw_text

        local now = os.time()
        cfg.nm_tods = cfg.nm_tods or {}

        -- Build display list with sort keys -- ONLY NMs with a recorded
        -- ToD. The unrecorded ones are intentionally hidden so the
        -- window is empty until the user actually kills something.
        -- Statuses change at most once a second, so the list is rebuilt
        -- only when the second or any recorded ToD changes (nm_rows_sig).
        local sig = 0
        for i, rec in ipairs(DB.LIST) do
            local tod = cfg.nm_tods[rec.name]
            if tod and tod > 0 then sig = sig + tod * i + i end
        end
        local rows = nm_rows
        if now ~= nm_rows_sec or sig ~= nm_rows_sig then
            nm_rows_sec, nm_rows_sig = now, sig
            rows = {}
            for _, rec in ipairs(DB.LIST) do
                local tod = cfg.nm_tods[rec.name]
                if tod and tod > 0 then
                    local s, r, g, b, sort_key = status_for(rec, tod, now)
                    rows[#rows+1] = { rec=rec, status=s, r=r, g=g, b=b, sort=sort_key,
                                      tod_str = os.date('%H:%M:%S', tod) }
                end
            end
            table.sort(rows, function(a, b) return a.sort < b.sort end)
            nm_rows = rows
        end

        -- Server buttons at the top, side by side on the left (the sync
        -- status is drawn at the very bottom, under the table).
        if cfg.nm_remote_url and cfg.nm_remote_url ~= ''
           and cfg.nm_remote_key and cfg.nm_remote_key ~= '' then
            -- Brighten the two server-action buttons so they're easy to find
            -- against the dark window. The default window button style
            -- (dark slate) makes them blend in; these accent colors give
            -- each a distinct identity: green for "pull from server" reads
            -- as safe/inbound, amber-orange for "push to server" reads as
            -- "your data is going out" — useful because Update Server
            -- overwrites the bot's view of every NM you have a ToD for.
            -- Bright text on top so the labels stay legible at small sizes.
            imgui.PushStyleColor(ImGuiCol_Button,        _K[5]) -- green
            imgui.PushStyleColor(ImGuiCol_ButtonHovered, _K[6])
            imgui.PushStyleColor(ImGuiCol_ButtonActive,  _K[7])
            imgui.PushStyleColor(ImGuiCol_Text,          _K[8])
            if imgui.SmallButton('Refresh Server##nmrefresh') then
                fetch_remote_tods()
            end
            imgui.PopStyleColor(4)

            imgui.SameLine(0, 4)

            imgui.PushStyleColor(ImGuiCol_Button,        _K[9]) -- amber
            imgui.PushStyleColor(ImGuiCol_ButtonHovered, _K[10])
            imgui.PushStyleColor(ImGuiCol_ButtonActive,  _K[11])
            imgui.PushStyleColor(ImGuiCol_Text,          _K[8])
            if imgui.SmallButton('Update Server##nmupdate') then
                push_all_tods()
            end
            imgui.PopStyleColor(4)

            -- A little space between the buttons and the table.
            imgui.Dummy(NMW.gap_d)
        end

        if #rows == 0 then
            -- Friendly placeholder so the window has something to show.
            draw_nm_text('No Recent Times Recorded.', 0.55, 0.58, 0.65, 1.0)
        else
            local status_w = math.floor(140 * scale * cfg.nm_font_scale)
            local tod_w    = math.floor(imgui.CalcTextSize('00:00:00') * fs_ratio) + 2
            local npush    = nm_table_colors_push()
            if imgui.BeginTable('##nm_timers', 3, nm_table_flags(), NMW.tbl_sz) then
                imgui.TableSetupColumn('Name',   ImGuiTableColumnFlags_WidthStretch or 0, 1.0)
                imgui.TableSetupColumn('Status', ImGuiTableColumnFlags_WidthFixed or 0, status_w)
                imgui.TableSetupColumn('ToD',    ImGuiTableColumnFlags_WidthFixed or 0, tod_w)

                -- Header row, drawn at the window's font scale.
                imgui.TableNextRow(ImGuiTableRowFlags_Headers or 0)
                nm_header_bg()
                imgui.TableSetColumnIndex(0); draw_nm_text('Name',   0.62, 0.66, 0.78, 1.0)
                imgui.TableSetColumnIndex(1); draw_nm_text('Status', 0.62, 0.66, 0.78, 1.0)
                imgui.TableSetColumnIndex(2); draw_nm_text('ToD',    0.62, 0.66, 0.78, 1.0)

                for _, row in ipairs(rows) do
                    local rec = row.rec
                    imgui.TableNextRow()
                    imgui.TableSetColumnIndex(0)
                    draw_nm_text(rec.name, row.r, row.g, row.b, 1.0)
                    -- Hover the name (the Dummy from draw_nm_text) for details.
                    if imgui.IsItemHovered() then nm_row_tooltip(rec) end
                    imgui.TableSetColumnIndex(1)
                    draw_nm_text(row.status, row.r, row.g, row.b, 1.0)
                    imgui.TableSetColumnIndex(2)
                    draw_nm_text(row.tod_str or '--', 0.78, 0.82, 0.90, 1.0)
                end
                imgui.EndTable()
            end
            if npush > 0 then imgui.PopStyleColor(npush) end
        end

        -- Sync status at the very bottom of the window, under the table.
        if cfg.nm_remote_url and cfg.nm_remote_url ~= ''
           and cfg.nm_remote_key and cfg.nm_remote_key ~= ''
           and sync_status.last_sync_at > 0 then
            local age = os.time() - sync_status.last_sync_at
            -- Hide after 10s of staleness so the message doesn't sit there
            -- forever, but keep it visible while a request is still in
            -- flight (slow fetch/push shouldn't blank its own status).
            if age < 10 or pending_request then
                local txt = string.format('(%s ago — %s)',
                    age < 60 and string.format('%ds', age) or string.format('%dm', math.floor(age/60)),
                    sync_status.last_sync_msg or '')
                imgui.TextDisabled(txt)
            end
        end

        local px, py = imgui.GetWindowPos()
        local pw, ph = imgui.GetWindowSize()
        if not cfg.nm_lock_ui and px and py then
            local dirty = false
            if math.abs(px - cfg.nm_win_x) > 0.5 or math.abs(py - cfg.nm_win_y) > 0.5 then
                cfg.nm_win_x = px
                cfg.nm_win_y = py
                dirty = true
            end
            if pw and ph and (math.abs(pw - (cfg.nm_win_w or 0)) > 0.5
                              or math.abs(ph - (cfg.nm_win_h or 0)) > 0.5) then
                cfg.nm_win_w = pw
                cfg.nm_win_h = ph
                dirty = true
            end
            if dirty then save_soon() end
        end
        end)  -- close inner pcall function
        if not ok_inner then
            print('[Codex/NM] inner render error: ' .. tostring(inner_err))
        end
    end

    imgui.End()
    imgui.PopStyleVar(4)
    imgui.PopStyleColor(8)
end

------------------------------------------------------------
-- M.command -- /nm
------------------------------------------------------------
function M.command(e)
    local args = e.command:lower():args()
    if #args == 0 then return false end
    if args[1] ~= '/nm' then return false end
    e.blocked = true
    cfg.show_nm = not cfg.show_nm
    if vt.nm_open then vt.nm_open[1] = cfg.show_nm end
    if cfg.show_nm then vt.nm_first_draw = true end
    settings.save()
    return true
end

------------------------------------------------------------
-- M.reset_settings -- restore window-config defaults from defaults
-- (called by Codex's Notorious Monsters config tab Reset button)
-- Note: we do NOT clear cfg.nm_tods on reset; that's intentional --
-- ToDs are content data, not display state.
------------------------------------------------------------
function M.reset_settings(default_config)
    if not cfg or not default_config then return end
    cfg.show_nm         = default_config.show_nm
    cfg.nm_lock_ui      = default_config.nm_lock_ui
    cfg.nm_hide_on_menu = default_config.nm_hide_on_menu
    cfg.nm_font_scale   = default_config.nm_font_scale
    cfg.nm_bg_color_r   = default_config.nm_bg_color_r
    cfg.nm_bg_color_g   = default_config.nm_bg_color_g
    cfg.nm_bg_color_b   = default_config.nm_bg_color_b
    cfg.nm_bg_color_a   = default_config.nm_bg_color_a
end

-- Stubs
function M.packet_in(e)  end
function M.packet_out(e) end
function M.unload()
    -- Close any kernel HANDLEs we hold for in-flight curl processes,
    -- and delete any leftover temp files. Without this, /addon unload
    -- /addon load would leak process+thread handles every cycle.
    -- We don't try to wait for the curls to finish — they'll keep
    -- running in the background and tidy themselves up; we just stop
    -- caring about their results.
    if pending_request then
        async_cleanup(pending_request)
        pending_request = nil
    end
    if kernel32 then
        for _, u in ipairs(pending_uploads) do
            if u.h_process then kernel32.CloseHandle(u.h_process) end
            if u.h_thread  then kernel32.CloseHandle(u.h_thread)  end
            if u.req_body_path then pcall(os.remove, u.req_body_path) end
        end
    end
    pending_uploads = {}
end

function M.init(host)
    cfg      = host.cfg
    vt       = host.vt
    helpers  = host.helpers
    settings = host.settings
    cfg.nm_tods = cfg.nm_tods or {}
    vt.nm_open  = vt.nm_open or { cfg.show_nm }
    vt.nm_first_draw = true
    -- Prune any ToDs that aged out while the addon was unloaded /
    -- the client was off, so the panel opens already-clean.
    prune_stale_tods()
    export_status_json()
end

return M