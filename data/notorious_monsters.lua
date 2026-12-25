--[[
* Named Monsters database for Codex's NotoriousMonsters module.
*
* Source: HorizonXI wiki. HorizonXI-specific
* timers are used where the wiki notes a difference from retail.
*
* Each record:
*   name           string -- exact in-game NM name (case-sensitive match
*                            against chat-parsed kill messages)
*   zone           string -- spawn zone
*   level          string -- "min-max" or single level (display only)
*   respawn_min_s  number|nil -- min respawn cooldown in seconds; nil for "Unknown"
*   respawn_max_s  number|nil -- max respawn cooldown in seconds; nil for "Unknown"
*   shares_with    string|nil -- if set, killing this NM also resets the
*                                ToD of the partner. (Only the linked NM
*                                spawns per cycle, but we don't know which,
*                                so the timer applies to both.)
*   notes          string|nil -- conditional spawn rules / extras shown in tooltip
*   verify         bool|nil   -- timer marked "Verification Needed" on wiki
--]]

local M = {}

local H = 3600     -- one hour in seconds
local Mn = 60      -- one minute in seconds
local D = 24 * H   -- one day in seconds

M.LIST = {
    -- SKY (Tu'Lia) NMs
    -- Sky pop-item NMs (HorizonXI normalized to 2-3h windows in patch
    -- 1.1, April 14 2023). Note: Despot and Steam Cleaner are LOTTERY
    -- spawns (the 2h is the cooldown before the lottery re-opens, not
    -- a fixed respawn). The min_s value here is the cooldown; max_s is
    -- left equal because the actual pop is lottery-driven.
    { name='Mother Globe',            zone='Shrine of Ru\'Avitau', level='?',
      respawn_min_s=2*H,  respawn_max_s=3*H,
      notes='HorizonXI 2-3h respawn. Drops Springstone.' },

    { name='Faust',                   zone='Shrine of Ru\'Avitau', level='?',
      respawn_min_s=2*H,  respawn_max_s=3*H,
      notes='HorizonXI 2-3h respawn. Drops Summerstone.' },

    { name='Zipacna',                 zone='Ve\'Lugannon Palace',  level='?',
      respawn_min_s=2*H,  respawn_max_s=3*H,
      notes='HorizonXI 2-3h respawn. Drops Gem of the North.' },

    { name='Despot',                  zone='Ru\'Aun Gardens',      level='?',
      respawn_min_s=2*H,  respawn_max_s=2*H,
      notes='Lottery spawn from Groundskeepers. 2h cooldown, then open until killed (HorizonXI). Drops Gem of the West.' },

    { name='Steam Cleaner',           zone='Ve\'Lugannon Palace',  level='?',
      respawn_min_s=2*H,  respawn_max_s=2*H,
      notes='Lottery spawn from Detectors in basement. 2h cooldown before lottery opens (HorizonXI). Drops Gem of the East.' },

    -- Curtana ??? popper (Ve'Lugannon Palace). Pop-item style: tracker
    -- listens for the "Obtained: Curtana" message rather than a kill line.
    { name='Curtana',                 zone='Ve\'Lugannon Palace',  level='?',
      respawn_min_s=2*H,  respawn_max_s=3*H,
      pop_item=true,
      notes='Triggered by "Obtained: Curtana" message. 2h min repop, 3h forced (1h window).' },
}

------------------------------------------------------------
-- BY_NAME: { ["Argus"] = record, ... } for O(1) lookup at parse time.
-- Built once at require time so the module just reads it.
------------------------------------------------------------
M.BY_NAME = {}
for _, rec in ipairs(M.LIST) do
    M.BY_NAME[rec.name] = rec
end

return M