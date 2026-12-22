# DeepNode v0.10.0 — GPU ruts, BeamNG 0.41 fixes (2026-12-23)

## New
- **GPU ruts** (experimental, on by default, needs Direct3D 12): the graphics card draws fresh ruts, so
  the mod no longer rebuilds a mesh for every change. More fps with several trucks, and ruts appear
  right behind the wheel. Switch it with **GPU ruts (experimental)** in the DeepNode window, Run tab.
  Where it cannot run, the mod uses the old mesh ruts and the window says why.

## Fixed
- **Freezes of 0.2-3.3 s on snowy_mountain** since BeamNG 0.41. The terrain pass at start there also went from
  ~24 to ~6.5 s.
- **Trucks bogging in sand** within 2-4 m (since v0.9.0). 8x8 Percheron, full throttle, 9 s, gridmap_v2 sand
  pit: 3.8 -> 42.2 m (53.1 m with the mod off). Mud drag is unchanged.
- **Wheels stuck on the ploughed road** of snowy_mountain: packed snow is hard ground now.
- **Snow and sand that did not match the terrain** around them (too rough, too bright, wrong up close or
  from above; seen on snowy_mountain and cliff).
- Square patches of plain snow showing through the ruts near grass on 0.41.
- A vehicle reset right after loading could disable the vehicle with a Lua error.

## Measured (heavy physics, gridmap_v2, 4 Percherons, run 2 of 2, vsync and limiter off)
| | fps | low 1 % | rut lag |
|---|---|---|---|
| mesh ruts | 47-52 | 23-26 | ~0.2 s |
| GPU ruts | 63-66 | 46-49 | ~0.03 s |

Measured on one PC, before the last small changes for this release. The gain is processor time: a PC limited by its
graphics card should gain little. Vanilla physics mode was not benchmarked.

## Known
- GPU ruts: lamp light at night looks smoother on fresh ruts, and mirrors and reflections do not show them.
  Starting or switching them on freezes the game for 2-3 s.
- On Vulkan the mod uses the mesh ruts.
- snowy_mountain: white patches can show at the edges of snowy roads.

Install: drop `DeepNode-v0.10.0.zip` into `mods/`, unextracted, and remove the older DeepNode zip.
The native helper edition (`v0.9.0-exotic`) has no new release and does not have these changes.
