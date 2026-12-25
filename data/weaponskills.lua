local weaponskills = {

-- ======================
-- ARCHERY
-- ======================
Archery = {
    ["Flaming Arrow"] = {"Liquefaction","Transfixion"},
    ["Piercing Arrow"] = {"Reverberation","Transfixion"},
    ["Dulling Arrow"] = {"Liquefaction","Transfixion"},
    ["Sidewinder"] = {"Reverberation","Transfixion","Detonation"},
    ["Blast Arrow"] = {"Induration","Transfixion"},
    ["Arching Arrow"] = {"Fusion"},
    ["Empyreal Arrow"] = {"Fusion","Transfixion"},
    ["Namas Arrow"] = {"Light","Distortion"},
},

-- ======================
-- AXE
-- ======================
Axe = {
    ["Raging Axe"] = {"Detonation","Impaction"},
    ["Smash Axe"] = {"Induration","Reverberation"},
    ["Gale Axe"] = {"Detonation"},
    ["Avalanche Axe"] = {"Induration"},
    ["Spinning Axe"] = {"Liquefaction","Scission"},
    ["Rampage"] = {"Scission"},
    ["Calamity"] = {"Scission","Impaction"},
    ["Mistral Axe"] = {"Fusion"},
    ["Decimation"] = {"Fusion","Detonation"},
    ["Onslaught"] = {"Darkness","Gravitation"},
},

-- ======================
-- CLUB
-- ======================
Club = {
    ["Shining Strike"] = {"Transfixion"},
    ["Brainshaker"] = {"Reverberation"},
    ["Seraph Strike"] = {"Scission"},
    ["Skullbreaker"] = {"Induration","Reverberation"},
    ["True Strike"] = {"Detonation","Impaction"},
    ["Judgment"] = {"Impaction"},
    ["Hexa Strike"] = {"Fusion"},
    ["Black Halo"] = {"Fragmentation","Compression"},
    ["Randgrith"] = {"Light","Fragmentation"},
},

-- ======================
-- DAGGER
-- ======================
Dagger = {
    ["Wasp Sting"] = {"Scission"},
    ["Gust Slash"] = {"Detonation"},
    ["Shadowstitch"] = {"Reverberation"},
    ["Viper Bite"] = {"Scission"},
    ["Cyclone"] = {"Detonation","Impaction"},
    ["Dancing Edge"] = {"Scission","Detonation"},
    ["Shark Bite"] = {"Fragmentation"},
    ["Evisceration"] = {"Gravitation","Transfixion"},
    ["Mercy Stroke"] = {"Darkness","Gravitation"},
},

-- ======================
-- GREAT AXE
-- ======================
GreatAxe = {
    ["Shield Break"] = {"Impaction"},
    ["Iron Tempest"] = {"Scission"},
    ["Sturmwind"] = {"Reverberation","Scission"},
    ["Armor Break"] = {"Impaction"},
    ["Keen Edge"] = {"Compression"},
    ["Weapon Break"] = {"Impaction"},
    ["Raging Rush"] = {"Induration","Reverberation"},
    ["Full Break"] = {"Distortion"},
    ["Steel Cyclone"] = {"Distortion","Detonation"},
    ["Metatron Torment"] = {"Light","Fusion"},
},

-- ======================
-- GREAT KATANA
-- ======================
GreatKatana = {
    ["Tachi: Enpi"] = {"Transfixion","Scission"},
    ["Tachi: Hobaku"] = {"Induration"},
    ["Tachi: Goten"] = {"Transfixion","Impaction"},
    ["Tachi: Kagero"] = {"Liquefaction"},
    ["Tachi: Jinpu"] = {"Scission","Detonation"},
    ["Tachi: Koki"] = {"Reverberation","Impaction"},
    ["Tachi: Yukikaze"] = {"Induration","Detonation"},
    ["Tachi: Gekko"] = {"Distortion","Reverberation"},
    ["Tachi: Kasha"] = {"Fusion","Compression"},
    ["Tachi: Kaiten"] = {"Light","Fragmentation"},
},

-- ======================
-- GREAT SWORD
-- ======================
GreatSword = {
    ["Hard Slash"] = {"Scission"},
    ["Power Slash"] = {"Transfixion"},
    ["Frostbite"] = {"Induration"},
    ["Freezebite"] = {"Induration","Detonation"},
    ["Shockwave"] = {"Reverberation"},
    ["Crescent Moon"] = {"Scission","Compression"},
    ["Sickle Moon"] = {"Scission","Reverberation"},
    ["Spinning Slash"] = {"Fragmentation"},
    ["Ground Strike"] = {"Fragmentation","Distortion"},
    ["Scourge"] = {"Light","Fusion"},
},

-- ======================
-- HAND TO HAND
-- ======================
HandToHand = {
    ["Combo"] = {"Impaction"},
    ["Shoulder Tackle"] = {"Reverberation","Impaction"},
    ["One Inch Punch"] = {"Compression"},
    ["Backhand Blow"] = {"Detonation"},
    ["Raging Fists"] = {"Impaction"},
    ["Spinning Attack"] = {"Liquefaction","Impaction"},
    ["Howling Fist"] = {"Transfixion","Impaction"},
    ["Dragon Kick"] = {"Fragmentation"},
    ["Asuran Fists"] = {"Gravitation","Liquefaction"},
    ["Final Heaven"] = {"Light","Fusion"},
},

-- ======================
-- KATANA
-- ======================
Katana = {
    ["Blade: Rin"] = {"Transfixion"},
    ["Blade: Retsu"] = {"Scission"},
    ["Blade: Teki"] = {"Reverberation"},
    ["Blade: To"] = {"Induration","Detonation"},
    ["Blade: Chi"] = {"Transfixion","Impaction"},
    ["Blade: Ei"] = {"Compression"},
    ["Blade: Jin"] = {"Detonation","Impaction"},
    ["Blade: Ten"] = {"Gravitation"},
    ["Blade: Ku"] = {"Gravitation","Transfixion"},
    ["Blade: Metsu"] = {"Darkness","Fragmentation"},
},

-- ======================
-- MARKSMANSHIP
-- ======================
Marksmanship = {
    ["Hot Shot"] = {"Liquefaction","Transfixion"},
    ["Split Shot"] = {"Reverberation","Transfixion"},
    ["Sniper Shot"] = {"Liquefaction","Transfixion"},
    ["Slug Shot"] = {"Reverberation","Transfixion","Detonation"},
    ["Blast Shot"] = {"Induration","Transfixion"},
    ["Heavy Shot"] = {"Fusion"},
    ["Detonator"] = {"Fusion","Transfixion"},
    ["Coronach"] = {"Darkness","Fragmentation"},
},

-- ======================
-- POLEARM
-- ======================
Polearm = {
    ["Double Thrust"] = {"Transfixion"},
    ["Thunder Thrust"] = {"Transfixion","Impaction"},
    ["Raiden Thrust"] = {"Transfixion","Impaction"},
    ["Leg Sweep"] = {"Impaction"},
    ["Penta Thrust"] = {"Compression"},
    ["Vorpal Thrust"] = {"Reverberation","Transfixion"},
    ["Skewer"] = {"Transfixion","Induration"},
    ["Wheeling Thrust"] = {"Fusion"},
    ["Impulse Drive"] = {"Gravitation","Induration"},
    ["Geirskogul"] = {"Light","Distortion"},
},

-- ======================
-- SCYTHE
-- ======================
Scythe = {
    ["Slice"] = {"Scission"},
    ["Dark Harvest"] = {"Compression"},
    ["Shadow of Death"] = {"Induration","Reverberation"},
    ["Nightmare Scythe"] = {"Compression","Scission"},
    ["Spinning Scythe"] = {"Reverberation","Scission"},
    ["Vorpal Scythe"] = {"Transfixion","Scission"},
    ["Guillotine"] = {"Induration"},
    ["Cross Reaper"] = {"Distortion"},
    ["Spiral Hell"] = {"Gravitation","Compression"},
    ["Catastrophe"] = {"Darkness","Gravitation"},
},

-- ======================
-- STAFF
-- ======================
Staff = {
    ["Heavy Swing"] = {"Impaction"},
    ["Rock Crusher"] = {"Impaction"},
    ["Earth Crusher"] = {"Detonation","Impaction"},
    ["Starburst"] = {"Compression","Transfixion"},
    ["Sunburst"] = {"Transfixion","Reverberation"},
    ["Shell Crusher"] = {"Detonation"},
    ["Full Swing"] = {"Liquefaction","Impaction"},
    ["Retribution"] = {"Gravitation","Reverberation"},
    ["Gate of Tartarus"] = {"Darkness","Distortion"},
},

-- ======================
-- SWORD
-- ======================
Sword = {
    ["Fast Blade"] = {"Scission"},
    ["Burning Blade"] = {"Liquefaction"},
    ["Red Lotus Blade"] = {"Liquefaction","Detonation"},
    ["Flat Blade"] = {"Impaction"},
    ["Shining Blade"] = {"Scission"},
    ["Seraph Blade"] = {"Scission","Transfixion"},
    ["Circle Blade"] = {"Reverberation","Impaction"},
    ["Vorpal Blade"] = {"Scission","Impaction"},
    ["Swift Blade"] = {"Gravitation"},
    ["Savage Blade"] = {"Fragmentation","Scission"},
    ["Knights of Round"] = {"Light","Fusion"},
},


-- ======================
-- SUMMONER (Avatar TP Moves)
-- ======================
["Blood Pact"] = {
    -- Carbuncle
    ["Poison Nails"]    = {"Transfixion"},
    -- Fenrir
    ["Moonlit Charge"]  = {"Compression"},
    ["Crescent Fang"]   = {"Transfixion"},
    -- Ifrit
    ["Punch"]           = {"Liquefaction"},
    ["Burning Strike"]  = {"Impaction"},
    ["Double Punch"]    = {"Compression"},
    -- Titan
    ["Rock Buster"]     = {"Reverberation"},
    ["Megalith Throw"]  = {"Induration"},
    -- Leviathan
    ["Tail Whip"]       = {"Detonation"},
    -- Shiva
    ["Double Slap"]     = {"Scission"},
    -- Garuda
    -- Ramuh
    -- Diabolos
},

}

return weaponskills