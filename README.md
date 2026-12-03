<p align="center"><img src="docs/icon/deepnode-icon.svg" alt="DeepNode logo" width="160"></p>

# DeepNode Exotic

> **Exotic edition** (branch `exotic`): DeepNode plus a native helper DLL (`native/`, installed as
> `Bin64\mswsock.dll`) that updates mud meshes in place instead of rebuilding them and runs the tile
> build in C. Experimental, Windows only, BeamNG 0.40.6 (the helper turns itself off on a game build
> it does not recognise). The Lua-only edition is the `main` / `test` branch.
> Enable only ONE of the two editions in the mod manager: they share every Lua path.
> **Install step by step (mod zip + DLL): [docs/INSTALL_NATIVE.md](docs/INSTALL_NATIVE.md).**
> How the helper works: [docs/NATIVE_DLL.md](docs/NATIVE_DLL.md).

Terrain deformation for BeamNG.drive 0.40: deep mud and sand that sink, rut and remember every tyre.

**Install:** download `DeepNode-Exotic-v0.9.0.zip` and `mswsock.dll` from the `v0.9.0-exotic` release on
[Releases](../../releases). The zip goes, unextracted, into `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\mods\`,
the DLL into the game's `Bin64` folder ([docs/INSTALL_NATIVE.md](docs/INSTALL_NATIVE.md)). *Physics* **HEAVY** is the default (DeepNode
window, Run tab); decal roads on the mud and sand are under **Decal roads on mud** (default: shader, the roads
drawn on the dug mud; pre-rutted roads off). To set the mod UI keybinds: Search for DeepNode under Controls

## Clean-room build

DeepNode is written from scratch. It uses only BeamNG's public Lua interface. How that interface
behaves was learned from the game's shipped Lua scripts and from measurements in the running game MCP server. The engine facts it relies
on are documented in [docs/ENGINE_FINDINGS.md](docs/ENGINE_FINDINGS.md). The post-effect technique behind the
experimental tread prints (own HLSL passes fed by shader constants, a world-space map in a named render target) was
learned by reading the Dynamic Scratch mod; none of its code, shaders or textures are used.

## Features

- Mud, sand and snow deformation from the level's own terrain layers; Run tab tick list picks which ground models deform
- Tyre ruts at 0.2 m resolution with berms and slumping walls, chassis dents, dual wheels
- Ruts carved ahead of each wheel, so they appear under the tyre (front latency ~0.1 s)
- Pre-rutted decal roads: the level's mud / sand tyre-track decals start as real ruts (up to 0.3 m in mud) with a wet floor and pooled water, on by default (GUI **Experimental pre-rutted roads**)
- Heavy physics: customized physic for deeper ground models and a terrain rut floor affect how tyres behave (its very subtle)
- Mud and sand buildup on the tyres, built up gradually, with falloff and chunks particles that fly off when driving; the coat colour blends over ~1 s (after a 1 s delay) between mud, sand and clean ground
- Experimental screen-space ground look (after MudRunner): universal tyre prints, wet churned mud, crumbs on the berms, water pooled in the rut hollows, wet trenches, mud splats from spinning wheels, mud carried onto hard ground, grass / dirt tracks, wet tracks that dry, wet glossy tyres, all drawn by GPU post effects (no mesh uploads), on by default (GUI **Experimental tread prints**)
- Big maps over 8 x 8 km: the mod works in a 2 km x 2 km region around the player that moves with them, with a short stutter at each move (`region`); 8 km maps like hw550 stay whole
- Simple UI with live settings and performance stats
  
## Benchmarks included

Two repeatable tests with 8 Percheron 8x8 trucks (`tools/benchmark`, see [docs/BENCHMARK.md](docs/BENCHMARK.md)):

- **gridmap_v2 straight run** — 4 trucks through the mud pit, 4 through the sand pit, reset and repeat
- **johnson_valley circles** — each truck on its own 100 m circle at 40 km/h in mud zones


## Open issues

Details and measurements: [docs/OPEN_ISSUES.md](docs/OPEN_ISSUES.md). Contributions welcome on the `test` branch.

1. Frame rate: ~45 fps with 8 trucks in vanilla physic mode (75–79 with the mod off); every mesh upload also costs engine shadow and reflection time (~0.6 ms per `createMesh`, linear in uploads per frame: measured 2026-10-31).
2. Ruts deepened by the axles behind the front wheel can lag under heavy load (deadline-first queue 2026-10-31: worst ~1 s with 4 trucks, 8 trucks not re-measured).
3. Rut updates are 30–40 Hz for fresh ruts in view, not for every wheel.
4. Sand: terrain-first in heavy mode since 2026-10-31; vanilla physics mode still meshes all sand.
5. Vanilla physics mode: full mud mesh, high memory growth; the experimental decal overlay looks duller than the engine decals (alpha clip).
6. Decal roads over ruts: the road shader (`roads.mode` 'shader', beta) draws them on the dug surface lit with the engine's light; mud_large draws darker than the engine's decal and road ends clip at 25 cm map texels (see docs/OPEN_ISSUES.md 26).
7. Tyre mud costs ~1.6 ms per frame with 8 trucks.
8. Heavy physics slows Percherons to ~3–4 m/s in deep mud.
9. johnson_valley benchmark not yet achieve internal goals.
10. Vehicle reports are Lua strings compiled by the game (~160 per second): measured 0.06 ms per frame, not worth changing.
12. Research follow-ups still open (layer-map rut material, engine tread decals, ground-model speed calibration, rut persistence): see docs/OPEN_ISSUES.md §13.
11. Tyre coat colour from the ground: tuned on puresands (sand) and gridmap_v2 (mud, wet); johnson_valley and other tyre models not checked yet.
13. Experimental ground look: GPU cost not measured exactly, night/rain unchecked; pooled water only on print texels: see docs/OPEN_ISSUES.md §14.
14. Heavy mode grass blink fixed in v0.6.0 (`grassLowDraw`); not checked on maps whose grass layer is itself soft (johnson_valley): docs/OPEN_ISSUES.md §15.
18. Pre-rutted roads cost ~4-5 fps with 2 trucks; with "Experimental decal road" on, flat squares beside a rut can show plain mud: docs/OPEN_ISSUES.md §14, §22.
15. Crossing ruts merge on the 1 m terrain grid (ridge between a truck's rut lines is 0.8 m); a 2-7 cm settle when a vehicle stops (was up to 19 cm before 2026-11-08): docs/OPEN_ISSUES.md §17, §28.
19. The game's terrain physics takes a height change ~0.55 s after the last update, so rut walls are felt ~1 s after they are dug (the axles of the same truck ride the soft layer): docs/OPEN_ISSUES.md §28.
17. Snow: first values (berms, coat, prints) tuned on one map only (polish_roads_winter); automation_test_track snow is fragmented (59 % of snow vertices are interior): docs/OPEN_ISSUES.md §21.
16. Region mode on big maps: ruts outside the overlap are dropped when the region moves, not yet tried on a BeamNG.earth map: docs/OPEN_ISSUES.md §19.

## Contributing and forking

Fork freely (MIT). To contribute: fork, branch from `test`, run `bash tools/dev/luacheck.sh`
(needs LuaJIT; CI runs it on every pull request), and open the pull request against `test`.
Full workflow, benchmark rules and the mistakes to avoid are in [CONTRIBUTING.md](CONTRIBUTING.md).
Look for issues labelled `good first issue` and `help wanted`. Please follow the
[Code of Conduct](CODE_OF_CONDUCT.md).

To build on DeepNode: the mod lives in `lua/` (runtime), `shaders/` (tread print post effects) and `scripts/` (game hooks); config keys are in
[docs/REFERENCE.md](docs/REFERENCE.md), engine facts in [docs/ENGINE_FINDINGS.md](docs/ENGINE_FINDINGS.md).

## License

MIT — see [LICENSE](LICENSE).
