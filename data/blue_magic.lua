--[[
* Physical Blue Magic that can CLOSE a skillchain (HorizonXI, level 75 cap).
* Used by Renkei as extra closer moves (step 2 or 3) for BLU members.
* Blue magic never opens a chain, so these are never offered as openers.
*
* Each record: { name, level, props }
*   name   in-game spell name (as it appears in chat / resources)
*   level  BLU level the spell becomes castable (from blutracker's
*          bluemage_spells.lua; matches the HorizonXI wiki Blue Magic list)
*   props  skillchain properties in priority order (from the Chains addon
*          skills[4] table), except where HorizonXI differs:
*            Vanity Dive          Scission              (retail: Transfixion/Scission)
*            Quad. Continuum      Reverberation/Scission (retail: Distortion/Scission)
*          Both checked against horizonffxi.wiki Category:Blue_Magic (Sep 2026).
*
* Only spells learnable on HorizonXI are listed. Seedspray, Asuran Claws,
* Sub-zero Smash and the post-75 spells in Chains are left out.
* Blue magic only skillchains under Chain Affinity (or Azure Lore); Renkei
* applies that level floor itself (CHAIN_AFFINITY_LEVEL).
--]]

return {
    { 'Foot Kick',          1, { 'Detonation' } },
    { 'Power Attack',       4, { 'Reverberation' } },
    { 'Sprout Smack',       4, { 'Reverberation' } },
    { 'Wild Oats',          4, { 'Transfixion' } },
    { 'Queasyshroom',       8, { 'Compression' } },
    { 'Battle Dance',      12, { 'Impaction' } },
    { 'Feather Storm',     12, { 'Transfixion' } },
    { 'Head Butt',         12, { 'Impaction' } },
    { 'Helldive',          16, { 'Transfixion' } },
    { 'Bludgeon',          18, { 'Liquefaction' } },
    { 'Claw Cyclone',      20, { 'Scission' } },
    { 'Screwdriver',       26, { 'Transfixion', 'Scission' } },
    { 'Vanity Dive',       28, { 'Scission' } },                      -- HorizonXI
    { 'Grand Slam',        30, { 'Induration' } },
    { 'Empty Thrash',      34, { 'Compression', 'Scission' } },
    { 'Smite of Rage',     34, { 'Detonation' } },
    { 'Pinecone Bomb',     36, { 'Liquefaction' } },
    { 'Jet Stream',        38, { 'Impaction' } },
    { 'Uppercut',          38, { 'Liquefaction', 'Impaction' } },
    { 'Terror Touch',      40, { 'Compression', 'Reverberation' } },
    { 'Mandibular Bite',   44, { 'Induration' } },
    { 'Sickle Slash',      48, { 'Compression' } },
    { 'Quad. Continuum',   54, { 'Reverberation', 'Scission' } },     -- HorizonXI
    { 'Death Scissors',    60, { 'Compression', 'Reverberation' } },
    { 'Dimensional Death', 60, { 'Transfixion', 'Impaction' } },
    { 'Body Slam',         62, { 'Impaction' } },
    { 'Frenetic Rip',      63, { 'Induration' } },
    { 'Frypan',            63, { 'Impaction' } },
    { 'Hydro Shot',        63, { 'Reverberation' } },
    { 'Spinal Cleave',     63, { 'Scission', 'Detonation' } },
    { 'Hysteric Barrage',  69, { 'Detonation' } },
    { 'Tail Slap',         69, { 'Reverberation' } },
    { 'Cannonball',        70, { 'Fusion' } },
    { 'Disseverment',      72, { 'Distortion' } },
    { 'Ram Charge',        73, { 'Fragmentation' } },
    { 'Vertical Cleave',   75, { 'Gravitation' } },
}
