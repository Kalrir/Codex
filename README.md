# Codex

An all-in-one toolkit addon for Final Fantasy XI on [Ashita v4](https://www.ashitaxi.com/), made for the [HorizonXI](https://horizonxi.com/) private server.

Eight modules share one settings window (`/codex`). All of them start off: untick **Disable Module** on a module's tab to turn it on.

| Module | What it does |
|---|---|
| **World Time** | Vana'diel clock, day strip, moon phase, weather and your map grid position. Optional on-screen alerts for weather changes, day changes and the last minute of Lightsday. |
| **Limbus** | Zone and Omega pod timers, a payout calculator that records /random rolls and splits coins over two runs, a paid checklist that ticks itself after a trade, and an Apollyon / Temenos chip reference. |
| **Sky Tracker** | Time-of-death tracker for the Sky NMs, filled in from your chat log, with respawn windows. Can sync with a server you run yourself. |
| **Fishing** | Skill, restock time and inventory at a glance, plus a stamina bar for the fishing mini-game that identifies the hooked fish and learns from your catches. Session stats count casts, bites, catches, bait and gil per hour, and tell you whether another zone did better. |
| **Schedules** | Airships, ferries, Manaclipper, Carpenters' Landing barges, guild hours and holidays, and the current RSE race and location. |
| **DynaSea** | One-click `/sea` for the Dynamis zones, with player counts and estimated exit times. |
| **Renkei** | Skillchain planner for your party or alliance. Detects weapons, lists 2- and 3-step chains, supports Blue Magic closers, shows magic burst elements and can post a chain to party chat. |
| **AutoLockStyle** | Applies a saved lockstyle set when you change jobs at a Moogle, then checks that it took and retries if it didn't. |

## Install

1. Download `Codex-V1.0.zip` from the [latest release](../../releases/latest).
2. Extract it into your Ashita `addons` folder, so you have `addons/Codex/Codex.lua`.
3. In game, type `/addon load codex`.
4. Type `/codex` and untick **Disable Module** on the tab of each module you want.

To load it every time, add `/addon load codex` to your Ashita startup script (`scripts/default.txt`, or the script your launcher uses).

If you get the code with the green **Code** button instead, rename the extracted folder to `Codex`.

## Commands

While a module is off, its commands print a reminder in chat instead.

| Command | Effect |
|---|---|
| `/codex` | Open or close the settings window |
| `/world` | World Time window |
| `/limbus` | Limbus window |
| `/sky` | Sky Tracker window |
| `/fsh` | Fishing window (`reset` clears the session stats) |
| `/schedules`, `/sch` | Schedules window |
| `/dynasea`, `/ds` | DynaSea window |
| `/renkei`, `/ren` | Renkei window (`show`, `hide`, `preview`) |
| `/als` | AutoLockStyle settings (`on`, `off`, `blink`, `status`) |
| `/codex perf` | Print how much frame time each module uses |

## Good to know

- **Server rules:** check that your server allows an addon before you use it, and turn off any module it doesn't allow.
- **AutoLockStyle** also sends `/sl blink`, a command from the separate Stylist addon, to refresh your appearance.
- **Sky Tracker sync** is optional and off by default. It needs your own server address and API key, and uses `curl.exe`, which Windows 10 and 11 include. On Linux, put a copy in the `windows` folder of your Wine or Proton prefix.
- **Alert sounds** are off by default. Turn them on in `/codex` → World Time, and pick a sound for each alert or [add your own](sounds/README.md).
- Game data is for HorizonXI's level 75 era. Timers, schedules and skillchain data may be wrong on other servers.

## Credits

- [LandSandBoat](https://github.com/LandSandBoat/server): item data
- [HorizonXI Wiki](https://horizonffxi.wiki/): NM timers, schedules, skillchain and job data
- Xyrel's `tradelog` addon: basis for the Limbus trade check
- [floos](https://github.com/Olennahxi/floos) by Olennahxi: idea and counting rules for the fishing session stats
- The Chains addon: Blue Magic skillchain properties

## License

[GPL-3.0](LICENSE)
