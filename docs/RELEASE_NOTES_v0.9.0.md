# DeepNode v0.9.0 — mud drag, smoother frames (2026-12-03)

## New
- **Bulldozing drag** (`physics.plow`): tyres and the chassis pushing through the drawn mud now feel
  the Bekker / Wong bulldozing resistance of the mud ahead. A rocking Kamaz 6x6 bogs in ~25 s in
  fresh mud (before: never); old ruts drag less than fresh mud.
- **Mud weight** (`clods.mass`): the tyre mud cake adds its mass to the tread (~55 kg per Kamaz
  tyre at coat 0.9).
- **Smooth berms** (`stamp.bermSmooth`): no more terraced, blocky berm walls.

## Fixed
- **Stutter with the fps limiter or vsync on**: rut-front uploads in fresh mud no longer pile up
  in one frame (`ring.digMsMax`, only while a frame cap is on). Limiter 60: frames over 20 ms
  roughly halved, low 1 % +4 fps, same rut lag.
- **Frame rate after BeamNG 0.40.6**: the game update stopped LuaJIT compiling the mod's ffi
  array loops (8 Percherons 39 -> 29 fps). The arrays are Lua tables now: 30.6 -> 34.3 fps.
- Plow drag no longer shakes a parked vehicle.

## Changed
- Settled ruts keep a little more depth (`stamp.relaxKeep` 0.94).
- Tread prints stamped by one compute pass (no 32 MB temp map).

## Measured (heavy physics, gridmap_v2, 2 Percherons, run 2 of 2)
| | result |
|---|---|
| uncapped (vsync / limiter off) | 89.0 fps, low 1 % 40.4 |
| fps limiter 60, cold start | frames over 20 ms 14 / 124 (before 46 / 248), low 1 % 56.3 / 53.9 (before 52.6 / 49.8) |

Vanilla physics mode was not re-benchmarked for this release.

## Known
- Under a frame cap ~4 % of frames still run 18-20 ms (mod off ~2 %): sector uploads (OPEN_ISSUES 27).
- Plow drag tuned on Kamaz / LC300 only; other vehicles and the 8-truck bench not re-checked.

Install: drop `DeepNode-v0.9.0.zip` into `mods/`, unextracted.
Want the native helper (in-place mesh updates)? Take the `v0.9.0-exotic` release instead.
