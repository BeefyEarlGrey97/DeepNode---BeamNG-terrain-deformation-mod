# Changelog

## [Unreleased] — BeamNG 0.41, snowy_mountain, cliff

### Fixed
- Trucks bogged in sand within 2-4 m (every map, since 0.9.0): the bulldozing drag used the factors of
  dense soil and also counted the soft layer the game's own sand already drags on. Loose sand now uses
  local-shear factors, and a tyre plows only what stands above that layer (`stamp.kinds.<kind>.loose`,
  `plowFree`). 8x8 Percheron, full throttle, 9 s from standstill: gridmap_v2 sand pit 3.8 -> 42.2 m
  (mod off 53.1), cliff beach uphill 2.0 -> 5.2 m (mod off 9.9). Mud drag is unchanged.
- The mod's ground did not match the terrain where the level fades its detail over a short distance
  (cliff's beach: smooth close up, rippled from above). The mesh now fades the detail texture with
  distance, per pixel, as the terrain does (uses 0.41's opacity detail map), and its textures are no
  longer half a terrain square off. Sand drawn fully by the mesh against the native terrain, shading
  correlation near / mid / far: cliff 0.04 / 0.05 / 0.75 -> 0.72 / 0.91 / 0.86, gridmap_v2 sand 0.89 / 0.95 / 0.94.
- Freezes of 0.2-3.3 s on snowy_mountain with every rut floor write: since 0.41 a terrain update
  (`updateGrid`) whose box touches a draped decal road (1784 on this map) makes the engine drape it
  again. On 0.41 every floor write now uses one small far box, which 0.41 draws everywhere. Percheron,
  packed road and open snow, 14 s each: frames over 50 ms 0 in both editions (worst 44 ms). The
  terrain pass at start went from ~24 to ~6.5 s.
- Ruts drawn low near grass no longer worked on 0.41 (an update redraws the whole terrain): native snow
  showed through the mud mesh as square patches. Rut vertices are now set low for the update call only.
- Wheels stuck on the ploughed road of snowy_mountain: SNOW_PACKED was dug as 0.2 m deep snow. It is
  hard ground now.
- A vehicle reset before the mod had configured it raised a Lua error and the game disabled the vehicle.
- The mod's ground looked rougher and brighter than the terrain around it: normal maps now use the
  terrain shader's own weights (snow was 2.9 x too bumpy), macro and detail strengths are taken at
  `materials.viewDistance` (10 m; the detail fades since the cliff fix above), and the macro map is no longer shifted (16 m on snowy_mountain).
  Snow drawn fully by the mesh against the native terrain: colour within 3 of 255, shading
  correlation 0.92 / 0.98 (mid / far view), 0.74 close up.

## [0.9.0] — 2026-12-03 — mud drag, smoother frames (Exotic: helper v10)

### Fixed
- Stutter with the fps limiter or vsync on: driving into fresh mud uploaded up to six first
  meshes of rut-front tiles in one frame (8-11 ms of uploads), which a 60 fps cap shows as a
  dropped frame. With vsync or the limiter on, dig uploads now stop for the frame after
  `ring.digMsMax` (4) ms (uncapped play is unchanged). Limiter 60, 2 Percherons, gridmap_v2,
  cold start: Exotic frames over 20 ms 800 -> 43, low 1 % 43.4 -> 52.0 fps; Lua-only 46 / 248
  -> 14 / 124; rut lag unchanged.

### Added (DeepNode Exotic only)
- docs/INSTALL_NATIVE.md: step-by-step install, check, uninstall and build of the helper DLL.

### Added
- Bulldozing drag (`physics.plow`): tyres and chassis nodes pushing through the drawn mud (which
  has no collision) now feel the Bekker / Wong bulldozing resistance of the mud ahead of them,
  from per-kind soil cohesion, friction angle and weight (`stamp.kinds.<kind>.c/phi/gamma`). A
  rocking Kamaz 6x6 now bogs in ~25 s in fresh mud (before: never); old ruts drag less than
  fresh mud. See docs/REFERENCE.md "Mud drag and weight".
- Mud weight (`clods.mass`): the tyre mud cake adds its mass to the tread nodes (~55 kg per
  Kamaz tyre at coat 0.9, ~150 kg at full cake).

### Fixed
- Plow drag shook vehicles (wiggle): its direction came from report-to-report hub / node
  positions, which lag and jitter with the suspension, and was held up to 0.35 s, so a parked
  LC300 kept creeping at 0.05-0.1 m/s under 1-3 kN pushing in random directions. GE now sends
  only the force size; the vehicle applies it each frame against its current velocity (a
  damper, at most half the speed per frame), and the mud ahead is sampled along the vehicle's
  velocity / the tyre heading. Parked: stops dead; driving: frame-to-frame yaw jitter equal to
  plow off (0.0047 vs 0.0041 rad/s fresh mud, 0.0053 vs 0.0051 old ruts).

### Changed
- `stamp.relaxKeep` 0.88 -> 0.94: settled ruts keep the paper elastic rebound (~0.02 R) instead
  of a hand value, ~7 % deeper.

### Fixed
- Blocky berm walls: berm crests capped flat with single-cell notches drew as terraced facets. Berm
  vertices are now smoothed toward their 3 x 3 neighbourhood when drawn (`stamp.bermSmooth`, 1; render
  only, tile edges exact, no measurable cost).
- Frame rate after BeamNG 0.40.6: the game's fix for CVE-2026-133528 stops LuaJIT compiling any loop
  that indexes ffi arrays, and the mod's Lua ran about twice as long (8 Percherons 39 -> 29 fps). The
  liquid flow window, tile arrays, tile emitter scratch, pre-rut offsets and overlay pools are now Lua
  tables, which still compile: 30.6 -> 34.3 fps (Lua only), liquid 3.2 -> 0.4 ms, onMudReport 3.7 ->
  1.5 ms. LuaGC +0.3 ms.

### Added (DeepNode Exotic only)
- Native tile build (`native.cTile`, on): rutted tiles without road copies are built in C
  (`dnNative.tileCells`: heights, jitter, crumble noise, normals, UVs, merged plain squares) straight into
  the builder's flat copies. Byte-identical to the Lua emitter (in-game check: 1397 builds, 0 differences;
  hash / noise vs LuaJIT on 20000 inputs, JIT on and off). gridmap_v2, 8 Percherons, interleaved: buildTile
  0.84 -> 0.046 ms per call, rebuildTiles 3.77 -> 2.1..2.4 ms per frame, fps run 2 31.6 / 33.3 vs 28.6.
- Native slump scan (`native.cSlump`, on): `dnNative.slumpScan` finds the next vertex of a row segment that
  the slump pass would write; Lua runs its per-vertex code only there (all side effects stay in Lua). Same
  writes (in-game check: 2.0 M skipped vertices re-checked, 0 differences). slump 1.76 -> 0.93 ms per frame,
  onMudReport 3.52 -> 2.76 ms.
- The helper finds its engine addresses by signature scan at load (helper v5+): the 2026-11-21 game update
  had silently turned native features off (hardcoded addresses, build gate). `native/sigmap.py` derives
  the table from the last known exe.
- Injection hardened against the next game update (helper v10): address resolution is split so the Lua
  injection bridge installs on its own critical symbols alone, and a mesh symbol that moves after an update
  disables only the call that needs it instead of all native features. The sandbox gate and ffi.load call
  site also have a signature-free fallback anchored on the stable `"sandbox: ffi.load denied"` string, so a
  recompiled neighbour no longer breaks the injection. No change on the current build (all signatures still
  resolve); verified offline (`test_sigs.exe`: 17 sigs 0 mismatches, fallback recovers the same gate/site).
- In-place mesh updates (`native.inPlace`, on): with the native helper installed
  (`native/`, `Bin64\mswsock.dll`), a tile or sector rebuild whose buffer sizes and materials did not
  change is written into its existing vertex buffer (`dnNative.writeVerts`) instead of a new
  `createMesh`. No shadow-pass rebuild per update, no new buffers. Each `createMesh` stretches the
  bounds to the whole tile (sector) rectangle + `native.boxMargin` (0.5 m), so spreading and
  deepening ruts stay in place. gridmap_v2, 8 Percherons: createMesh -65 %, RenderShadows -1.0..-2.0
  ms, RenderReflections -0.8 ms, total frame work -1.1..-1.6 ms (Lua +0.8..+1.7 ms), same rut-front
  latency, picture identical to createMesh (screenshot diff below noise). Without the helper
  nothing changes.
- C mesh packing (`native.cMesh`, on): the builder keeps flat double / uint16 copies of each
  submesh; the helper computes present's change hash + bounds (`dnNative.scan`) and packs the
  vertices straight into the locked buffer (`dnNative.writeGroup`). Bytes and hash identical to the
  Lua path (in-game check). 8 Percherons, gridmap_v2, interleaved: fps run 2 36.4 / 35.0 vs
  35.0 / 33.0, GE Lua -0.9..-1.0 ms, LuaGC -0.3 ms, 0 failed writes.
- Helper calls never raise a Lua error (an error raised from the DLL crashed the game while
  unwinding): they return false, message, and every entry point runs under a SEH guard.
- In place whenever the mesh fits: a rebuilt tile or sector is written in place when its
  submeshes and materials match the shown object and no submesh has more corners than its buffer
  (a smaller size class is padded up to the buffer), not only on an exact size-class match. A tile
  that outgrows its buffer gets `native.growClasses` (2) classes of headroom. Counters per present
  (`inPlaceStats`: writes, fallbacks, outside, new, mat, grow). gridmap_v2, 8 Percherons, per 2-run
  bench: createMesh 1560-1576 -> 1251-1361 (fits) -> 985-1041 (+ headroom), -34 %; in-place writes
  2259-2444 -> 2775-3458; fps inside run-to-run noise (old 38.7-39.0, new 37.9-42.9).
- Lazy builder tables: with `native.cMesh` the tile and sector builders write only the flat copies;
  the Lua vertex / normal / uv / face tables are filled from them only when read (createMesh, decal
  and road copies via `Sub:tables()`). buildTile 0.267 -> 0.167-0.187 ms per call (-30..-37 %).
  Offline check: tests/inplace_test.lua.
- Helper v4: buffer checks walk every memory region (a large ffi array spanning two regions was
  refused, ~1 fallback per 1000 writes). In game: 3307 writes, 0 fallbacks.

### Changed
- Tread-print map (`#deepnode_rut`) is stamped by one compute pass in place
  (`rutStampC.cs.hlsl`) instead of a pixel stamp into a temp map plus a copy back. Only the
  texels in the box round the frame's prints are read and written, the temp map (32 MB of video
  memory) is gone, and the map wraps (texel = world position modulo 128 m), so a window move
  clears the strip that enters it instead of copying the whole map. Same prints, texel for
  texel (stroke test byte-identical; a 4-truck run 97 % overlap, as two runs of the old code).
  No fps change measurable on the 4-truck bench (CPU-bound).
- `tools/dev/shadercheck.sh` also compiles the `*.cs.hlsl` compute shaders.

## [0.8.1] — 2026-11-12 — physics tune-up

### Added
- Slick tyres (`clods.grip`): a mud-coated tyre grips less. wheelMud sends each wheel's factor
  1 - 0.45 x min(1, coat) (mud) to the vehicle, which scales its tread nodes' jbeam friction
  with `obj:setNodeFrictionSlidingCoefs` (vanilla's deflated-tyre path; deflated tyres are
  skipped, reset / unload / mod stop restore). Verified: obj:getStaticFrictionCoef 0.367 ->
  0.234 at coat 0.7. Rocking Ural 150 s: barely any effect on bogging (end speed fwd/rev 1.8/0.6
  m/s with it, 1.7/0.4 without, 2.0/0.7 at loss 0.7): in deep mud the traction comes from
  the ground model's drag on the submerged tread nodes, not friction.
- Belly support (`stamp.bellySupport`, default on): the physics floor follows what the
  tyres carved (new per-tile `sup` codes), not body / hull dents. Dents are still drawn
  (terrain drawn low there) but hold the floor, so a truck that digs its wheels down
  rests on the mud between them instead of carving its own way down. From a real Ural
  6x6 bog-down video (2026-11-11).
- Mud rut span 0.35 -> 0.65 m in heavy mode (`physics.heavy.sinkDepth.mud`, floorLift mud
  0.3 -> 0.6: undug floor stays 5 cm down as before) and `kinds.mud.spinDigMax` 0.3, so
  repeated passes / rocking dig belly-deep. Ural on gridmap_v2, rocking 4 s fwd / 4 s rev
  at full throttle on fresh mud, 60 s: tyre sink 0.22 -> 0.54 m (old span capped ~0.38);
  belly support on vs off 0.537 vs 0.548 m at the end (up to 6 cm higher mid-run). First
  pass unchanged (0.22-0.28 m). The truck still never gets stuck (see OPEN_ISSUES 33).
- DeepNode logo (docs/icon/deepnode-icon.svg): shown at the top of the README and in the
  DeepNode window header (art/deepnode/deepnode_logo.png, 128 px).

## [0.8.0] — 2026-11-09 — road shader, liquid mud, shader tyre coat, SnowRunner ruts

### Changed
- Sector auto-size counts the soft ground the sink pass draws low near grass
  (`physics.heavy.grassLowDraw`): it is meshed, but counted as 0 m2, so johnson_valley kept 10 m
  sectors (~150-230 shown objects). `sectors.autoMaxObjects` 200 -> 50, sizing moved after the
  physics start. johnson_valley now 21 m sectors: fullsuv circling the mud zones at 40-55 km/h,
  fresh ground, 4 interleaved runs each: 81.7 vs 76.5 fps, RenderShadows -0.35 ms, Lua -0.4 ms,
  same urgent sector wait (0.29-0.34 s). Same geometry, only fewer objects.
- A tile's first rut no longer forces an urgent sector rebuild when that sector drew nothing
  for the tile (terrain-first ground: the terrain draws untouched squares).
- Mud balance between the firm (bearing) and the soft (pre-bearing) setups, against a SnowRunner
  reference (deep truck, firm sculpted rut walls, broad torn berms): liquid `yield` 0.45,
  `flowBack` 0.15, `relaxKeep` 0.88 / 0.9, sink limit mud 0.45 / sand 0.25, soft layer mud 0.22 /
  sand 0.12, `floorSoftShare` 0.5, `spinDigMax` 0.16, berm crumble 0.9 / 0.16, `rutCrumble`
  0.3 / 0.04, mud `bermWidthFactor` 1.8 (crest was one vertex wide: rows of teeth on a track
  across the grid). Ural, gridmap_v2 mud pit, throttle 0.7 from standstill: 12 km/h, 40 m in
  15 s, body 0.33 m down; rut 0.24 m, berms 0.09 m with a 0.25 m wide crest.
- Rut mesh: each cell quad splits along the diagonal whose corners lie closer in height (ridges
  across the grid stay ridges); berm / rut crumble use smooth value noise (0.6 / 0.3 m and 0.5 /
  0.25 m) instead of a per-vertex hash (one-vertex spikes).
- Mud depth and look back to the state before the bearing model (e1362a0), keeping the floor
  timing fixes (`floorGap`, floor written outside the upload budget): `stamp.bearing` false (rut
  carved to the tyre bottom), `physics.heavy.floorSoftShare` 0 (floor just under the rut: tyres
  sink a soft layer into it), soft-layer depth mud 0.25 / sand 0.14, sink limit mud 0.35 /
  sand 0.2, liquid `yield` 0.15, `flowBack` 0.22, `relaxKeep` 0.75 / 0.8, `spinDigMax` 0.12,
  berm crumble 0.6 / 0.12, `rutCrumble` 0 (the rut clump noise made the ruts jaggy).
  gridmap_v2 mud pit, Ural-4320, throttle 0.7 from a standstill after 8 s parked: crawls at
  10-12 km/h, 40 m in 15 s, body 0.40 m down (before: 22 km/h, 66 m, 0.32 m); rolling in at
  23 km/h it holds 20 km/h (before 23).
- Tyre coat builds slower: `clods.buildPerMeter` 0.02 -> 0.01 (`looseShare` 0.55,
  `looseShedPerMeter` 0.1), and the shader's coverage is linear in the coat (`coat x 0.6`, was
  `sqrt(coat) x 1.3`, which covered the whole tread at coat 0.4, ~30 m of mud).
- Tyre coat colour: the shader coat no longer multiplies the ground colour by the kind's
  `groundGain` (1.3-1.4, tuned for the textured skin); with the dried lift it drew dried arcs
  ~2x the ground's brightness.
- `pool.tileClasses` 6 -> 24: tile meshes padded to 1/24 steps of the largest tile (padding 13-15 %
  of corners instead of 20-29 %; ~8 % less createMesh time per upload, JV 6 trucks, BENCHMARK 22).
- Tyre mud is drawn by the tyre shader (`overlay.tyreCoat` on by default; MudRunner-style build-up).
  wheelMud keeps 32 perimeter arcs per wheel (`W.bins`): the wheel's one coat model (kind, colour,
  loose layer, fling, wash) hands its gain per tick to the arcs that swept through the contact
  patch (by contact weight x free room) and takes losses by share (wash from the arcs under the
  water line). A tyre rolling into mud gets a coat that starts at the ground, creeps round as it
  turns (half a turn = half the tyre) and thickens per pass. tyreWetP.hlsl interpolates the arcs
  (Catmull-Rom, ragged front from a jittered lookup) against a stick order (tread, shoulders, the
  sidewall band that sank below the mud = sink depth / sidewall height, blotches to the rim):
  first pass = translucent stain, then opaque, then a cake that fills the tread (lug relief
  fades), blob relief + sparse lumps, contact shadow at its edge. Fresh arcs (picked mud in the
  last `tyreMudDry` s) are darker and wet-glossy, smeared round a fast tyre; dried mud is lighter,
  thick dried cake cracks (Voronoi edges). Lit like an engine material from the light pack
  (`#deepnode_roadLit`: diffuse light + sky SH9 x AO): the rubber is no longer the light probe
  (the Ural's dark rubber made the mud ~5x too dark). Wheels the shader draws (nearest 32 in
  `tyreRange`) show no skin mesh and need no material flushes; further ones keep the skin with
  one material. `clods.tyreLayer` is off with it (a shared tyre material cannot show one wheel's
  perimeter). New: `overlay.tyreCoatDryLift`, `tyreCoatCracks`, debug views 10 / 11;
  `tyreMaxWheels` 16 -> 32.

### Fixed
- Road shader on sand (`roads.mode` 'shader', johnson_valley): the ground's detail normals
  (sand ripples) showed through every road; the engine's decal replaces them in the G-buffer.
  The relight pass now reads the G-buffer normal (`#prepass[RT0]`) and blends it towards the
  road's normal by opacity, and runs for every road key (also those without a normal map).
  JV `m_dirt_road`, one material: luminance std 16.0 vs engine 16.5 vs old shader 20.2.
- Wet tyre prints are left only once the tyre is out of the water, not on the bed under it.
- Tyre sector coats drew unevenly and late: the flush queue was rebuilt only on coat ticks and
  cleared every frame (~10-20 flushes/s for 48 arc materials, levels stuck 2.5 s, arcs up to 3
  levels apart). The queue now persists, a busy budget lets the longest-waiting entry go, the
  other arcs of a just-flushed wheel go next, and arc thresholds snap to shared levels
  (`sectorRefStep` 24): all arcs of a wheel stay within one level and step every ~0.5 s.
- Coat lost half of itself in the first metres out of the mud (loose share 0.55 -> 0.3, shed per
  metre 0.1 -> 0.04); build-up faster (buildPerMeter 0.01 -> 0.02): coverage 0.92 stays 0.92.

### Performance (backend only)
- Vehicle reports on a per-vehicle phase: trucks reset together reported in one frame (~4 ms
  bursts every 4th frame with 8 trucks).
- Visual trade-offs tried in the 8-truck bench and reverted (user rule: no visual compromise):
  digMaxPerFrame 3 (no frames over 45 ms, but rut lag +45 ms), a flush cap for far tyres, the tyre
  layer on/off only, coarser sector colour / coverage steps.

### Changed
- Deeper ruts that keep a torn structure (Ural-4320 6x6, gridmap_v2 mud, 3.5 m/s): mud Bekker
  moduli kc 2000 -> 800, kphi 250000 -> 90000, sand 30000 / 2.6e6 -> 20000 / 1.6e6; sink depth
  limit mud 0.35 -> 0.5 m, sand 0.2 -> 0.3 m; spinDigMax 0.12 -> 0.2. Rut 15 -> 22 cm below the
  surface, tyre sink while driving 0.23 -> 0.31 m, parked 0.39 m. New `stamp.rutCrumble` /
  `rutCrumbleMax` (0.6, 0.06 m): rut walls and floor get a two-scale clump noise (render only)
  instead of a smooth trough; berm crumble 0.6 / 0.12 -> 0.9 / 0.16.
- Tyre mud per perimeter sector (`clods.sectors` 8, MudRunner / SnowRunner style): the skin is
  split into 8 arcs, each with its own coat, kind (mud / sand / snow), colour, wetness and
  material. Only the arcs in the contact patch (half angle from the sinking depth, swept over the
  rotation since the last tick) pick mud up, by the distance they roll; water wets and washes
  only the arcs under the water line. With sectors the skin is drawn on top of the tyre layer,
  which stays as the dirt on the rubber (`clods.layerMaxSectors` 3: at most 36 % of its masks).
  Mud coat darker and wetter (groundGain 2.0 -> 1.4, roughness 0.6 -> 0.4) and sunk between the
  lugs (`treadInset` 0.07): the lug tops show through the cake.

- Undug soft ground is the terrain again (`physics.heavy.lowDrawAll` off, new `lowDrawRuts`
  on): only vertices under a dug rut get the terrain drawn at the full sink level (once, when
  the first rut reaches them) with the physics floor kept separately. With every soft cluster
  drawn low the mud mesh drew whole johnson_valley dunes: lighter than the terrain, no ripple
  relief, and the road shader's roads on it ended in hard straight edges where vanilla shows
  soft ones (checked side by side with the mod stopped).
- Road shader: no more rectangle cut out of the road round a vehicle and no road painted on the
  vehicle. The road's height now follows its cross slope (left to right edge): it was the centre
  line's height across the whole width, ~1 m too high on the low side of a road along a hillside
  (motorsports_playground), so a whole car there took the road. The vehicle footprint box is gone
  from the road passes: only tyres are masked (cylinders from their hub nodes, read every frame,
  any ground), and faces turned down (bumper / sill undersides) never get the road. The box (road only 0.1 m over its own height,
  then a plane under the hubs) cut the road in a rectangle wherever the ground in it stood
  higher (berms, dunes; motorsports_playground beach). `overlay.roads.vehicleAbove` removed.
- Road shader keys 60 -> 240 (road map 32-bit float): johnson_valley has 137 material /
  priority keys over soft ground, the roads of 77 were hidden and never drawn.
- Heavy physics firmer and stable when stopping (one Percheron, gridmap_v2 mud, 20 km/h then
  park): rut depth from Bekker bearing sinkage (`stamp.bearing`, load / width / diameter / slip)
  instead of the tyre bottom; floor written at most every 0.6 s (`physics.heavy.floorGap`: the
  vehicle physics took no terrain change while the floor was written every frame and all of it
  landed when the trucks stopped); terrain drawn low under all soft ground (`lowDrawAll`) with the
  floor one soft layer above the drawn rut; mud soft layer 0.25 -> 0.2 m, sand 0.14 -> 0.1 m.
  Mud: sink while driving 0.26 m, then +0.19 m after stopping -> 0.21 m, +0.03 m. Sand: 0.11-0.14
  m, +0.03 m. Rut cross-section 12-15 cm deep with 3-5 cm berms -> 17-19 cm with 6-12 cm berms
  (liquid yield 0.15 -> 0.6, flowBack 0.22 -> 0.12, relaxKeep 0.75 -> 0.9).
- Tyre mud is drawn as one more layer of the vehicle's own tyre material (`clods.tyreLayer`,
  SnowRunner-style layer of dirt) instead of the skin mesh round the tyre: coverage masks
  (tread first, then shoulders and sidewall blotches; `t_tyrelayer_*`, bake_tyrelayer.py)
  over the tyre's own normal and AO maps, so the tread relief and lettering stay visible. No
  tyre mesh uploads; one material reload (~2.6 ms) per mask level / colour step, shared per
  tyre material (vehicles with the same tyre show the muddiest one). Skin mesh kept as the
  fallback (option off, or a tyre material with 4 layers already).
- SnowRunner-style berms (`stamp.bermPeak`, `bermCap`, `bow`, `bowLen`, per kind; `bermMax` is
  now only the rut code range, 0.25 m): mud heaps against the tyre wall with no gap (kinds
  without rim sag), a rounded bow wave rides ahead of a rolling tyre (bow x sink depth), mud
  berm share 0.85 (wet mud barely compacts), band as wide as the tyre, wall slope 1.0 (rounded).
- Liquid mud more liquid (yield 0.15, damping 1.0, depthRef 0.15, life 3 s): the rut refills
  behind the tyre from its berms (gridmap_v2: -18 cm at 1.5 m behind the front axle, -5 cm at
  3.5 m).
- Tyre prints (rut overlay) lit with the engine's own light (`overlay.engineLight`): the
  relief ratio uses the light pre-pass diffuse light and the sky SH9 the engine fills in every
  post effect (as the road shader; the light pack now runs for the prints with or without
  roads), the wet glint the shadowed sun light, sheen and puddles reflect the sky SH9 instead
  of guessed sun/ambient shares, scene-brightness estimates and sky samples from the top of the
  screen.

- Performance (4 Percherons, gridmap_v2, BENCHMARK 19): liquid mud writes no longer count as
  tyre stamps (dig-rate rebuilds, big-change, under-body wait); tiles changed only by the flow
  rebuild at `liquid.rebuildHz` 1; flow minStep 1 cm, damping 2, life 1.2 s: 42.6 -> 50 fps.
  `ring.digMaxPerFrame` 16 -> 6 (dig upload bursts made 20-50 ms frames, worst under a frame
  limiter): 49.6 -> 52.5 fps, low1 27 -> 31, same rut lag. Tyre-layer reloads at most every
  `clods.layerGap` 1.5 s per material.

- Tyre layer: own dirt texture (wet/dry patches, clods, grit) and its normal map as detail
  over the tyre's relief (`clods.layerRelief`).

- Decal roads on mud no longer switch off on maps over 8 x 8 km (`roads.maxMapKm2` removed: it
  belonged to the removed road bake).

### Fixed
- Liquid mud never ran: the tyre obstacle call sat outside the block holding the axle and
  tyre locals, so `liqStep` threw every frame (80 MB log, MCP stalled). The offline check
  (tools/dev/luacheck.sh) now lists global reads outside the engine's names.
- Berms held at 2-3 cm: with `instantSettle` every berm write was clamped to relaxKeepBerm x
  its new peak; berms now keep their peak and settle once when their tile freezes.

- Pre-rutted roads: the pre-rut square flags were declared inside the vertex loop (out of
  scope where they are used), so own-mesh tiles still dropped the road's ruts.

- Defaults: decal roads on mud `roads.mode` 'shader' (was 'off'), pre-rutted roads off,
  physics heavy (unchanged).

### Added
- Road shader (`roads.mode` 'shader', GUI "Decal roads on mud" cycles off / vanilla / shader;
  replaces the copies in the GUI, 'copy' stays in the config): the decal roads over soft
  ground are drawn by post effects on whatever surface is there, so they follow ruts and berms
  with no mesh copies, uploads or submeshes. Any number of overlapping roads: a world-space map
  keeps up to `overlay.roads.layers` (4) entries per texel (gridmap_v2's pit stacks up to 7),
  and every (renderPriority, material) key draws in the engine's order (lower numbers on top).
  Each entry stores u, v and their world gradients: exact strip edges and texture derivatives,
  no filter seams. Lit with the engine's own light: the diffuse light buffer (`#lightinfo`),
  screen AO, the sky SH9 and the material's AO map, plus a relight pass from the normal map
  over the road and the ground under it (as the engine's G-buffer blend). Rig on gridmap_v2:
  albedo x this light renders seamlessly into the terrain; mud_furrows within 3 levels of
  vanilla, mud_water +12.6 vs +16.7, mud_large darker than vanilla (-26 vs -12, open). Replaces
  the old two-layer `overlay.roads` (keys `enabled`, `srgb`, `swapUV`, `flipU`, `flipV`,
  `groundAlbedo`, `wetMatch`, `wetGloss` removed).
  Fixes the same day (user screenshot): a box without road round a sunk vehicle (the mask cut
  everything above the tyre bottom + 0.15 m; now only above the road's own surface +
  `vehicleAbove` 0.1 m inside the box), and missing road layers (4 entries dropped the bottom
  ones of the pit's 7-road stack, and different roads of one material merged: `layers` 8 at
  512 texels, the duplicate test also compares the gradient directions; the draw passes stop at
  the first empty entry).
  Second fix (user: layers still missing): the opacity and AO maps read flat (SampleGrad on post
  effect slots 4 / 5 returns the smallest mip), so every mud layer was nearly opaque and buried
  the water under it; `baseColorFactor` alpha was wrongly taken as opacity (furrows 0.7); the
  duplicate test (0.1 in u, v) merged parallel furrow roads into texel blocks. Now explicit mip
  levels with 4-tap anisotropic sampling, opacity = `opacityFactor` x map, test 0.02. gridmap_v2
  pit full stack: mean level 147.5 vs vanilla 143.3, spread 37.9 vs 39.4 (was 28 vs 32 with
  visibly missing water strips); per material coverage of the engine's decal: water 99 %,
  mud_large 87 % (extra 210k -> 42k px).
- Liquid mud (`stamp.liquid`, mud only): the rut surface round every vehicle in mud flows. A
  shallow-water pipe model on the 0.2 m rut grid (gravity on the height step beyond a yield
  slope, viscous damping) with the tyres as solid obstacles: the mud the tyres push aside
  piles against them, runs round them and closes in behind, the rut walls slump into a smooth
  trough and slosh before they settle. Only dug mud gives mud away (pre-rutted and untouched mud
  only receives). gridmap_v2, Ural 6x6 at 2 m/s: the front axle's rut refills ~17 cm and its
  berms drop ~11 cm within 0.6 s. Mud kind `rimDepth` 0 (the pushed mud stays at the tyre).

### Changed
- Pre-rutted roads are procedural: the road material (normal map integration, DDS decode, FFT)
  is no longer used. Every road gets 1-3 passes of tyre-wide ruts (0.28-0.48 m) with their own
  gauge, offset, depth and wander from the road's seed, torn berms, and clumpy mud along the
  ruts; further passes fade in and out along the road. No seams between segments, no repeat.
  Obsolete keys removed: `preTexWidth`, `preHighPass`, `preSmooth*`, `preFlatRelief`,
  `preClamp*`, `preTrack*`, `preLumpShare`, `preGrooveMin`, `preOpBlur`.

### Fixed
- Pre-rutted roads lost their shape round a vehicle: a tile that got its own mesh drew its
  untouched squares as one quad from the corners (`tiles.mergePlain`) or left them to the
  terrain (terrain-first flush), both without the road's ruts. Squares carrying a pre-rut
  offset (`t.preSq`) are now never merged nor flush.

## [0.7.1] — 2026-11-07 — hotfix: safer defaults

### Changed
- Pre-rutted decal roads off by default (`roads.preRut` false; Run tab tick turns them on,
  applies on Restart).
- Decal roads on mud default to none (`roads.mode` 'off': terrain material only; docs said 'copy').

### Added
- `roads.mode` 'vanilla' (GUI button "Decal roads on mud" cycles off / vanilla / copies):
  the level's own decal roads untouched.
- Print depth shading (`overlay.shade`): rut floors darken with depth (up to 30 % at 0.4 m), berm
  tops above the ground lighten (15 %), and mud prints get a dark wet band where their coverage
  fades out (35 %, not on sand). Overlay shader only, no extra pass.

## [0.7.0] — 2026-11-07 — ruts keep up with the truck, engine memory returned

### Added
- Collision compaction (`memory.compactMB` 1000, `compactMinMB` 50, `compactStopSpeed` 1): every
  createMesh also builds a physics collision mesh, and the engine keeps every one until
  `be:reloadCollision()` (decompiled 0.40.5 + measured: the "never freed" engine memory). The mod
  hides its meshes, reloads collision and shows them in one frame while the game is paused, after
  a vehicle reset (once the process grew 50 MB), or when the player vehicle is nearly stopped
  after 1000 MB. One compaction freed 226-251 MB of test meshes, 52 MB after two 8-truck runs, in
  375-511 ms. Console `deepnode_main.compactCollision()` / `lastCompaction()`.
- `ring.bodyFreshHz` 20 / `bodyFreshDist` 20 m: the fresh rut behind the front wheel no longer
  waits under the truck body (it showed only from mid truck); it rebuilds at 20 Hz within 20 m of
  the camera. 8 trucks: front lag 0.29 -> 0.075 s, uploads 2000 -> 4100 per bench, 52 -> 46 fps.
- `ring.deepenFast` (default on): ruts deepened in view by the axles behind take the fresh-front
  fast path; in-view deepening lag 0.60 -> 0.003 s per upload, near rut lag 0.205 -> 0.16 s, same
  fps (8 trucks, gridmap_v2).
- Status light (`gui.indicator`, default on): while the DeepNode window is closed or folded a
  small box stays on screen, green dot when the mod runs, red when stopped, an amber spinner
  with "Loading terrain" while region mode loads the next area on a big map. Drag to move,
  double-click to open the window. Kept inside the game window (`SetNextWindowViewport`).
- Parallax tyre prints (after MudRunner's wheel track pass 2, `overlay.parallax` steps, default
  6, `overlay.parallaxDepth`): the overlay marches the view ray down into the print relief in
  the print's own frame (along, lat) and shades the point it hits, so streaks and ripples sit
  sunk in at low camera angles. Mud, sand and hard-ground tracks only (not pre-rutted road
  lines, stains, splats or wet tracks), print pixels within the fade distance only. Checked in
  game on gridmap_v2: screen diff on vs off sits on the print strips only; effect subtle at
  the 2.5 cm press depth. GPU cost not measured.

### Changed
- Faster rut updates (config.json): `ring.tileRebuildHz` 40 -> 60, `maxMeshBuildsPerSec` 120 ->
  400 (no longer a memory cap), `farRebuildHz` 10 -> 20, `deepenRebuildHz` 8 -> 20,
  `smallChangeWait` 0.1 -> 0.05, `digEvery` 2 -> 1, `freshWindow` 0.25 -> 0.5, `digNearDist`
  40 -> 70, `outViewMaxDefer` 4 -> 1, `perf.uploadEvery` 2 -> 1, `uploadMsMin` 2 -> 4,
  `report.rateHz` 20 -> 40, `physics.heavy.floorHz` 5 -> 20. 8 trucks: 54-55 fps (old 55-60 in
  the same session), worst near rut lag 4.0 -> 1.5-2.4 s. GUI ranges raised (tile rate 90 Hz, far
  30 Hz, uploads 600/s).
- Window in BeamNG's own UI look (options menu, toasts): dark translucent panels, rows a tone
  lighter, orange selected tab, orange Start/Stop button, orange ticked boxes with a white tick
  (drawn over: the game's ImGui fills ticked boxes blue whatever the style), plain
  left-aligned headings; the status light box has the toast's orange left edge. A status row
  with the same light on the Run tab, buttons in two equal columns, Run options grouped under
  Ground look / Physics / Deformable ground / Display, shorter labels ("Experimental ..." ->
  "... (beta)").
- Region mode (big maps) only above 8 x 8 km: `region.autoAboveKm2` 16 -> 68, so 8 km maps
  (hw550, 8192 m = 67.1 km2) stay whole with no region reloads. hw550 whole: start 4.3-4.6 s
  (sink pass 3.0 s, once), terrain arrays 148 MB; in region mode it started in 1.4-1.6 s.
- Region 1000 -> 2000 m (`region.size`), recentred every 500 m instead of 250 (`shiftAt`).
  hw550 forced into region mode: each recentre 188-208 ms (terrain update 174-192 ms), was
  85-88 ms at 1000 m; half as many recentres, each about 2.3x longer.
- Region mode warns about the stutter: a game toast at start and a line on the Run tab.

### Fixed
- Dark slivers along mud mesh edges (15-40 m away) after switching to a lower graphics
  preset while the mod runs (motorsports_playground, SteamDeck preset). The preset re-enables
  `ScreenSpaceShadowsPostFx`, which the mod had turned off at start; its contact shadows fall
  from the mesh edge that floats `terrainFirstLift` over the terrain. `onSettingsChanged` now
  turns it off again and stores the new option value for Stop. Terrain `lodScale` (1.5 vs
  0.001) changed nothing.
- Long multi-axle trucks bogged in their own ruts: every following wheel of the same vehicle
  counted as a full soil pass, so the 4th axle of an 8x8 could dig 5.2x the first one's depth
  in mud. Following wheels of the same vehicle within `stamp.soil.trainGap` (10 s) now count
  `trainWeight` (0.25) of a pass (tandem axles ride the rut the front ones dug). gridmap_v2,
  8 Percherons: mud rut under 4 axles 0.226 -> 0.187 m mean, run 2 end speed 1.9 -> 3.5 m/s.
- Decal road copies drew pale stair-stepped patches in the mud band and hid nothing of the
  ruts or everything of them. Cause: the copies inherited the decals' `translucentZWrite`; with
  the layers millimetres apart the depth test picked a layer per pixel at a slant (probe: 2 mm
  apart at ~14 m the lower layer won, 0.5 mm the upper one), so the wide `mud_water` sheet at
  the bottom of the gridmap_v2 stack showed through. Copy clones now have depth writes off
  (applied with `Material:reload()`, `flush()` does not) and every mesh draws its copy
  submeshes bottom layer first; layers no longer need lift steps (`copyLiftStep` 0).
- Road copies now drape over ruts and berms (`copyCut` 0) and fade with the disturbance
  (`roads.copyFade`: 5 fainter material clones, chosen per quad by the mean |surface - rest|
  from 3 cm), so the road pattern continues into a fresh rut while the rut still reads. The
  copies update with every rut rebuild (back inside the tile mesh; the separate copy object
  of the day before was reverted: draped copies change on every build, so it saved nothing).

- Grass still blinked next to digging on big maps (hw550): region mode skipped the
  `physics.heavy.grassLowDraw` zone, and hw550's slow terrain updates (15-78 ms each) take the
  slow path, which wrote every queued vertex with a real redraw box (grass ignored). The zone is
  now drawn low in region mode too, at start and for the new vertices of each region shift
  (kept vertices keep their flag). hw550, SUV circling on soft ground beside grass for 40 s:
  real terrain redraws near the camera 17 -> 0 (22 physics-only updates, 31k low-drawn vertices).

## [0.6.0] — 2026-11-05 — pre-rutted decal roads, no grass blink

### Added
- Decal roads on soft ground start as real ruts (`roads.preRut`, new module
  `deepnode_preRut`). At start each road material's normal map (BC5 mip about 64 texels
  across) is decoded in Lua, integrated to a height field (least squares by FFT, mirrored
  across the road, green flipped, high-passed), scaled so its 5th percentile is
  `roads.preDepth` (mud 0.15 m, sand 0.08 m) and faded by the opacity map and the road ends and
  sides. Roads are laid over each other in drawing order like the decals. Each 0.2 m cell gets
  the offset in its rest surface; terrain vertices under dips go down (squares stop being flush),
  so the heavy physics floor follows the ruts; the tiles are kept as frozen tile data (sectors
  draw them at full resolution), outside the frozen limit, and an idle reset puts a dug one back
  to the road's ruts. Puddle decals without relief become basins. gridmap_v2: 186 roads, 355k
  cells, 541 tiles, 8662 terrain vertices in ~250 ms; pit overview 161-170 fps vs 180 (capped)
  without.

### Changed
- Grass no longer blinks next to digging in heavy mode (`physics.heavy.grassLowDraw`): soft
  ground in clusters near grass is drawn at the full sink level once at start and its floor
  heights go to physics only (far dummy box), so later floor writes there never redraw the
  terrain and never drop GroundCover cells; the mud mesh draws those squares. One
  2-Percheron run on gridmap_v2: redraws near grass 10 -> 0.
- Decal road copies leave out the dug cells (`roads.copyCut` 0.03 m): with "Experimental decal
  road" on, a digging truck's rut was painted over with the road pattern and vanished behind it.
- Pre-rutted decal roads on by default again (`roads.preRut` true; Run tab tick "Experimental
  pre-rutted roads" turns them off, applies on Restart). Their wheel lines carry no tyre print
  any more (user): plain prints (map kind 11) draw only the wet slick floor where a groove is
  deeper than the trench start, and the pools; none on sand.
- Pre-rutted roads deeper and wet: `preDepth` mud 0.15 -> 0.3, sand 0.08 -> 0.17 (deepest dips
  stay 3 cm over the sink depth), grooves wider (`preTrackWidth` 0.05 -> 0.08, ~0.5 m). With the
  ground look on, each track decal's wheel lines (`preGrooveMin`) are painted as mud prints
  whose ground is the surface before the road carved it: the trench rule draws them dark, wet
  and slick, and the pinned road tiles get their pools (water in closed hollows). Painted as
  the overlay map window takes them in (`overlay.prePrints`, `prePerFrame` 8). gridmap_v2, 2
  Percherons, run 2: pre-rut on 118.7 / 119.5 fps, off 123.8 (mod Lua +0.35 ms, shadows +0.3).
- Pre-rutted decal roads have a Run tab tick "Experimental pre-rutted roads" (saved, applies
  on Restart).
- Pre-rut shape (gridmap_v2 mud pit read as a field of blobs): `mud_large` decals (clods, no
  track) were scaled to the full 15 cm like track decals; now a decal whose across-road
  profile carries little of its relief keeps only `preLumpShare` 0.3. Track decals keep the
  shape that holds along the road (`preTrackLen`), 0.3 of the clod detail, and their 1-2 texel
  creases are widened to wheel ruts (`preTrackWidth`). Stacked roads blend by blurred opacity
  (`preOpBlur`): mud_furrows' grooves lie where its opacity is low, so the roads below had
  overwritten them, and mud_large's clod holes made +-8 cm steps between 0.2 m cells. Undug
  pinned tiles draw at full resolution again (`preCellStride` 4 -> 1: the 0.8 m grid turned the
  grooves into waves). 2 Percherons gridmap_v2: off 136.1 fps, stride 1 132.8 / 136.8, stride 4
  137.8 (runs 2-5, noise +-3).
- Rut look: berm crests are torn (`stamp.bermCrumble` 0.6, at most `bermCrumbleMax` 0.12 m:
  berm vertices move by their berm height x a skewed clump noise, render only); mud walls
  steeper and berms taller (`stamp.kinds.mud` maxSlope 1.6 -> 2.2, bermFraction 0.35 -> 0.45);
  puddle water reflects a mud-tinted, dimmer sky (it read as blue glass at grazing views).
- Wet tyres use the vehicle's own tyre material instead of a water film layer: roughness
  x (1 - `clods.rubberGloss` 0.7 x wetness), colour x (1 - `rubberDarken` 0.3 x wetness).
  Water wets a tyre at once, wet ground up to the kind's `rubberWet` (mud 0.7, sand 0.1); dries
  over `rubberDryTime` 90 s. Applied per `rubberStep` 0.12 with `Material:reload()` (~2 ms,
  one per `rubberGap` 0.25 s, inside the upload budget). Tyre materials are shared, so every
  vehicle with the same tyre shows the wettest one in range. Film layer off (`wetFilm` false).

## [0.5.0] — 2026-11-04 — choose what deforms, snow

### Added
- Run tab "Deformable ground": one tick box per ground model of the level (hard ground such
  as asphalt, rock and ice is not listed). Every session starts with mud, sand and snow
  ticked; ticks are not saved and apply on Restart. New pure module `deepnode_materials`,
  offline tests `tests/materials_test.lua` (real layer lists of JV, ATT, polish_roads_winter,
  Camodo) and `tests/physics_test.lua`.
- Kind `firm` for ticked ground models that are not mud, sand or snow (grass, dirt, forest
  floor): sink 0.08 m, heavy terrain floor at the surface and a 0.06 m soft layer
  (`physics.heavy.groundModels.firm`; the level's grip and density stay), small berms, dry
  print look, nothing builds up on the tyres (`clods.kinds.firm.stick` 0). gridmap_v2 GRASS:
  tyre 0.07 m under the surface, coat 0. Two earlier tries in this release: vanilla values
  (tyres on a terrain lowered 0.35 m, grass grown under the mesh) and the mud kind (sank too
  deep, caked the tyres).
- Snow kind: layers whose name or ground model contains `snow` deform (sink 0.2 m, small
  berms, steep walls, white tyre coat, dry print look). Heavy physics gives snow ground models
  the values of polish_roads_winter's SNOW_DEEP. Tested on polish_roads_winter (SNOW_DEEP,
  3.5 M vertices, ruts 0.12-0.15 m with berms behind an lc300).

### Fixed
- Snow maps lost every decal track: `roads.hideOnMud` hid all 3478 decal roads of
  polish_roads_winter (ploughed paths, tyre tracks). It now hides decals only over
  `roads.hideKinds` (mud, sand).

### Changed
- GUI: the mud zone tools (Zone radius, Zone depth, Add zone here, Clear zones) moved from
  the Run tab to a "Zones" section at the bottom of the Debug tab (community feedback: the Run
  tab was confusing). Offline test `tests/gui_tabs_test.lua` checks which tab draws them.

## [0.4.0] — 2026-11-03 — large maps: streamed 1 km² region, coarse and packed terrains

### Fixed
- Mud material on huge_desert drew a rough, dark patch over the sand. Three causes, all now
  read the way the terrain shader reads them: (1) layer strengths are clamped to 0..1 (the
  terrain gets them packed as unorm; huge_desert's normal strengths 8 went 16x into the mud);
  (2) terrain textures whose size is not the one their slot declares in the level's
  TerrainMaterialTextureSet are left out, as the terrain leaves them out (huge_desert:
  t_sand_nm 2048 in a 1024 detail slot, t_sand_r, t_macro_sand_ao); (3) normal maps follow the
  terrain's lerp base -> macro -> detail: an object layer adds detail normals onto its base
  normal, so the weights are mapped (base normal left out when its weight is under 0.25).
  huge_desert near tiles now match the terrain (meshes-hidden A/B); gridmap_v2 rut walls
  unchanged to the eye (its base normal weight is 0.24, now left out).
- The game hung (Windows STATUS_APPLICATION_HANG) on huge_desert: its terrain is 8192 x 8192
  squares of 64 m (524 km, ~275k km2). Tiles were one 64 m square with 0.2 m cells, i.e.
  320 x 320 cells and 100k-vertex meshes per tile; the old whole-map sink pass also took 27.8 s
  (67M vertices). Terrains with squares over `region.maxSquare` (2 m) now get a virtual grid of
  `region.virtualSquare` (1 m): tiles, ruts and mud work on it, heights come from the terrain
  surface, and the sink lowers the real 64 m vertices only where all mud within one square of
  them is at full depth (read back after the write: the height grid rounds to ~9 cm there). No
  rut floor writes on such terrains (one real vertex spans many ruts). huge_desert: start 0.8 s,
  ruts at 58-60 fps (mod frame <= 8.5 ms), region shifts load 14-31 ms over 4-7 frames and switch
  in 17-59 ms (mostly the engine's terrain update on 8192^2), exact terrain restore.
- Packed levels (terrain file inside a zip) seek by decompressing: huge_desert 534 ms per
  100 MB, so each region read stalled ~0.7-1.5 s in one frame. Big packed terrains (> 4096^2,
  8 MB seek probe over 5 ms) read their region layers from the engine instead.

- Grass blinking next to digging (heavy physics), and the rut floor waiting near grass:
  `tb:updateGrid` turned out to refresh physics for the whole terrain whatever its box, while it
  redraws terrain and grass only inside the box. Near grass the floor now goes to physics at once
  through a far dummy box and the terrain is redrawn once the grass cells are out of view or after
  `grassHold` (`physics.heavy.grassSplit`, `grassViewRange`). gridmap_v2, lc300 circling next to
  the grass meadow, 30 s: visible blinks 22 -> 11 (camera on the grass), 27 -> 12 (chase camera);
  vehicles near grass no longer ride on the old terrain for up to 1 s (540-640 held frames -> 0).
  A waiting group is redrawn while in view only once its terrain would hide the rut (lowered by
  more than 0.7 x `floorMargin` since drawn, `grassRedrawShare`); smaller changes wait until the
  grass is out of view (90 s next to the meadow: 12 / 13 / 7 visible redraws per 30 s).

### Added
- Region mode for big maps (BeamNG.earth, hw550): on terrains over 16 km2 (`region.enabled`
  'auto') the mod works in a 1 km x 1 km region around the player only. The layer map, distance
  field, sink pass, tiles and road cover cover the region; outside it the terrain stays as it is.
  Once the player is 250 m off the region centre (`region.shiftAt`) or outside it, the region is
  recentred: the next region's layer map and distance field load over a few frames
  (`region.loadBudgetMs` 4 ms), then one frame keeps the overlap (sunk vertices, rut floor,
  tiles), gives the vertices that left their original height back, sinks the ones that entered
  and drops the tiles outside the stable overlap. Measured on gridmap_v2 forced to region mode
  (1001 x 1001 squares): load 8-14 ms over 3-4 frames, switch frame 4-13 ms; after a far jump the
  terrain matches its original heights exactly (54 rutted floor vertices restored); ruts in the
  overlap survive a shift. Memory per array: ~1 MB per km2 instead of S x S bytes (268 MB each
  on a 16384 x 16384 terrain); start no longer reads or scans the whole map. hw550 (8192 x
  8192, 67 km2, region on by 'auto'): start 1.35 s (42586 vertices sunk in 90 ms), shifts of
  300-1000 m: load 9-15 ms over 3-4 frames, switch frame 4-12 ms.
- Terrain files up to 32768 x 32768 vertices (was 16384).

### Changed
- Decal road edges are read once per start (`P.roadEdges`) and reused by the road carve, the
  road cover and the overlay's road mask. The road mask is built per 64-square chunk at the
  first lookup (gridmap_v2: whole-map mask 14 ms / 162k squares per km2 -> 4 ms index at start).
- Decal road copies (`roads.mode` 'copy'): the drawn cells of a dug square are merged into planar
  rectangles for the copies (`roads.copyMerge`, `copyMergeFlat` 4 mm, tested against the two
  triangles the copy draws). gridmap_v2, one lc300 in a 60 m circle: copy corners per upload
  2750 -> 2110 (-23 %), same look; the fps change was inside the noise.

### Found
- Why decal roads on cost so much frame rate (BENCHMARK 8): mostly the level's own decal roads.
  gridmap_v2's pits carry 238 stacked decal roads (~2.6 ms in a close view, vanilla included);
  mode `off` hides them and runs faster than vanilla. The copies add ~0.55 ms with one truck
  (uploads ~0.22, drawing ~0.25, emission ~0.08).
- Tried and dropped: no copies where the mud lies within ~1 cm of the terrain (the engine's decal
  does not reliably draw over the mesh up close: plain half-squares), skipping by road opacity
  (opacity maps are dense).

## [0.3.1] — 2026-11-01 — big maps: trees, grass and frame rate fixed

### Fixed
- Big maps (hw550): trees and grass thinned out and the frame rate fell under 25 fps. The
  groundcover cell shrink (`grass.cellSize` 10 m, heavy physics) applied to every GroundCover:
  hw550's tree covers (radius 1500 / 3800 m) went from 10 / 20 to 300 / 760 cells per side, the
  same `maxElements` spread over many more cells and the cell cache grew as the camera moved
  (RenderShadows 20 ms after a drive, 0.8 ms with the mod off). Now only covers up to
  `grass.maxRadius` (150 m) shrink, to at most `grass.maxGrid` (32) cells per side. hw550, same
  view: Render 10.2 ms / shadows 0.79 ms against 10.0 / 0.79 with the mod off (was 23.2 / 20.0);
  forests and grass as without the mod. gridmap_v2's covers (radius 45-100 m) keep 10 m cells.
- Terrain updates on big terrains: `tb:updateGrid` costs 15-78 ms on hw550 (8192 x 8192) for any
  box (1-2.5 ms on gridmap_v2). Above `physics.heavy.slowUpdateMs` (8 ms, measured) the rut floor
  is written at most every `slowUpdateGap` (2 s), everything pending in one update: 90 s of
  digging in hw550 mud 70 -> ~30 updates (one ~15 ms hitch every 2 s). The rut shows up to 2 s
  later there.

## [0.3.0] — 2026-11-01 — water in the ruts, trucks that stay put, tread prints on by default

### Changed defaults
- Tread prints on (`overlay.enabled` true, GUI "Experimental tread prints").
- Decal roads on the mud off (`roads.mode` 'off' in config.json, was 'copy'; GUI "Experimental
  decal road") and the screen-space road look off (`overlay.roads.enabled` false).

### Results (gridmap_v2, 6 Percherons, runs 2-5, one session)
- Mod off 88.7 fps (low1 84.2); vanilla physics 63.7 (51.0); heavy 59.5 (47.5); heavy with only
  the player's truck digging 69.5 (58.1). Release notes: docs/RELEASE_NOTES_v0.3.0.md.

### Added
- Pooled water in the ruts (`overlay.puddleMode` 'fill', default): once a rut tile has been quiet
  for `poolQuiet` (0.8 s), its cell heights are flood-filled (priority flood over the tile and one
  tile around it); every closed hollow holds water up to `puddles` (0.7) of its spill depth. The
  pools go into the rut map as water rects in the paint slots the prints leave free; the overlay
  draws water wherever the surface lies below the stored level, so the shoreline follows the rut.
  Replaces the patchy noise level (still there as `puddleMode` 'noise'). gridmap_v2, one
  Percheron through fresh mud: 23 tiles, 27 pools, 48 rects, 0.58 ms per tile (max 0.76 ms),
  `poolMaxPerSec` 6.
- Wet trenches (`overlay.trench`): mud ruts deeper than `start` (8 cm) get wetter, smoother
  (fewer crumbs) and darker over `range` (12 cm), with a slow smeared pattern.
- Only the player's vehicle digs ruts, optional (`ring.physicalVehicles` 'all' / 'player' /
  'near' + `ring.physicalRange`, GUI Run tab "Ruts: ..."): the other vehicles leave screen-space
  prints only (no stamps, rut meshes, uploads or floor writes). gridmap_v2, 6 Percherons, runs
  2-5: 69.5 fps (low1 58.1), Lua 1.26 ms against 58.8 (45.5), Lua 2.77 ms with every truck digging.
- Driven wheels dig under drive torque (`stamp.torqueDigRate` 0.08, `torqueDigStart` 0.25): above
  a traction ratio (drive force / wheel load) of 0.25 the driven wheel churns the mud under it
  before it spins. Wheel reports carry each wheel's own load (smoothed down force: weight transfer
  under throttle) and drive torque (report stride 16). Moonhawk (RWD) launch in gridmap_v2 mud,
  2 s: rear wheels 0.35-0.43 m below the undisturbed surface with the floor dug to 0.22 m, the
  front wheels 0.19-0.20 m on a 0.10-0.12 m floor.

### Changed
- Decal roads over the mud rebuilt (`roads.mode` 'copy', new module `deepnode_roadCopy`): copies
  of every road over a mud mesh are built on every mesh build, so a truck digging a road no
  longer leaves a plain-mud rectangle around it (the previous build waited 1 s for a tile to
  settle). Copies come from the quads the mesh builder records; a square still planar within
  `roads.copyFlat` (1 cm) is one quad in the copies even where the mud is drawn in cells, so
  mainly dug cells cost copy vertices. Copy materials are exact clones of the road materials
  (`assignFieldsFromObject`) without shadow casting; tile border drops are undone for copies.
  gridmap_v2, 8 Percherons: tile uploads 4617 -> 1066 vertices and 5.9 -> 2.8 ms each against
  the old copies on every build; 51.9 fps (low1 35) against 45.4 (24) for the old copies on
  every build and 56.9 (44.4) with no roads on the mud.

### Performance
- Decal copies only once a tile is quiet (`roads.overlayQuiet` 1 s after its last stamp): while
  a truck digs, a tile rebuilds at the rut rate and the copies (several road layers over every
  rut cell) cost ~0.6 ms of Lua per build and larger uploads. A quiet tile is rebuilt with them
  (not skipped as a too-small change), a tile that freezes first gets them on freezing.
  gridmap_v2, 8 Percherons, same session, runs 2-5: copies on every build 45.4 fps (low1 24),
  Lua 8.6 ms, trucks bogged to 1.2 m/s; quiet copies 53.3 (36.0), Lua 5.2 ms, 3.0-3.5 m/s; copies
  off 56.9 (44.4), Lua 2.6 ms. Hull triangles skip reports that cut nothing new (~1 ms Lua).
- Decal copies undo the tile border drop (`sectors.drop` next to a sector mesh): the copy
  followed the dip under the sector's mud, a light line along tile edges.

### Fixed
- Vehicles sank after stopping in heavy mud: the rut floor writes trail a driving vehicle and
  caught up under its parked wheels (Percheron braking in fresh gridmap_v2 mud: -22 cm over 6 s
  after standing still, 1800 more floor writes). The floor under the wheels of a vehicle slower
  than `physics.heavy.holdSpeed` (0.8 m/s) is no longer lowered while they stand there, unless
  the wheel spins faster than `holdSpin` (1 m/s): it digs itself in. Same test: no floor write
  after the stop; a one-off settle of ~5 cm into the engine's soft layer as the wheels stop
  rolling remains, then the truck holds still (+0.1 mm in 4 s).
- Grass blinking next to digging trucks (heavy physics). The v0.1.1 fix (`pool.hideFrames`)
  covers a different cause, mesh swaps; this blink comes from the rut-floor terrain writes:
  every `tb:updateGrid` drops the GroundCover cells over its box for a frame, and the level's
  cells are 15-25 m. GroundCover cells are now 10 m while the floor is written
  (`grass.cellSize`, gridSize raised to 2 x radius / cellSize, restored on stop; same density,
  the patchy look stays). Probe on gridmap_v2 (updateGrid every frame over a 4 x 3 m box 13 m
  from the meadow south of the mud pit): the long grass in view vanished with the level's
  cells, stayed with 10 m cells. `physics.heavy.grassReach` 24 -> 12 m (writes beyond it run at
  the full floor rate again).

### Added
- Every part of the vehicle plows the mud, not only the tyres and the chassis nodes: the body's
  collision triangles (not tyres, rims or pressure triangles) with a corner under the
  undisturbed surface are stamped as their lower envelope, edges rounded off over
  `stamp.hullEdge`, swept between reports in `stamp.hullStep` steps, displaced volume into a
  berm (`stamp.hull`, `report.maxHullTris` 64, deepest first). gridmap_v2: a Land Cruiser
  flipped onto its roof left a roof-shaped dent.

### Changed
- Decal roads on the mud are real geometry again, drawn by the engine with the road's own
  material (`roads.mode` 'overlay', new `roads.overlayOriginal` / `roads.overlayOnRuts`, now the
  default). Terrain-first: the level's decal roads stay visible on undug ground (exactly
  vanilla); the mud mesh around ruts carries a copy of every road over it, clipped to the strip
  and stacked in the engine's draw order, so the road pattern drapes over the rut walls and
  berms. Replaces the screen-space road look (roads hidden + redrawn from a road map), which
  looked nothing like the engine's decals (own lighting) and showed the vehicle mask boxes
  around every truck. gridmap_v2: no visible edge between the engine's decal and the copies.
- Decal copies use the engine's UV mapping: v runs negative along the road
  (v = -distance / textureLength, measured with a UV test texture), distance along the middle
  line in 3D. The old copies had the pattern mirrored along the road, so it broke at every rut
  band edge.

## [0.2.0] — 2026-10-31 — ground look, decal roads in the ruts, faster with 8 trucks

Research follow-up (terrain deformation techniques review, 2026-10-31): what BeamNG 0.40's Lua
allows now, measured on gridmap_v2 with 4 Percherons (2 mud, 2 sand), interleaved A/B, runs 2-5
of each set: 76.1 -> 78.3 fps, low1 59.7 -> 62.3, worst near rut lag 1.5-3.9 s -> 0.8-1.0 s.

### Added
- Decal roads on the mud follow the ruts (overlay `roads`, with the experimental ground look on
  and `roads.mode` off): the roads DeepNode hides over soft ground are drawn again in screen
  space from a world-space road map (two layers per texel, one pass per road material), on the
  rut floors and berms as dug; tyre prints draw over them. Not on kerbs, walkways or vehicles
  (height band around the road's own surface). gridmap_v2: 230 roads, 6017 quads, 7 materials;
  render thread +0.1-0.17 ms, 34 MB video memory.
- Wet sky sheen (overlay `wetSheen` 0.3): wet mud ruts mirror the sky at grazing angles
  (flat-water Fresnel x a smooth wetness; the per-groove wetness first gave blue streaks).
- No puddles under vehicles: the footprints of up to 8 vehicles near the camera mask the water
  (a sunk truck showed water around and between its tyres).
- Dry soil look (overlay `drySoil`): soft layers named dusty / dry / desert / sand (e.g.
  johnson_valley `dirt_loose_dusty`) get the sand print look and throw no mud splats; wet mud
  darkening and puddles stay for real mud.
- Wet tracks (overlay `wetTracks`, after MudRunner's wet decals): tyres wet from water leave
  dark glossy prints on hard ground that dry out patchily within ~55 s (the map stores the paint
  time; a paint pass every few seconds erases dried texels).
- Tracks on hard terrain (overlay `tracks`): clean wheels on grass terrain leave flattened, paler
  tracks, on dirt / gravel compacted ones, picked by the terrain material name; none on decal
  roads (a road mask is scanned when the overlay starts) or off the terrain.
- Mud splats (overlay, after MudRunner's terrain mud decals): wheels spinning in mud throw
  lumpy wet blobs behind them (further and more with more slip, either side when spinning on the
  spot) onto berms, rut floors or hard ground. The blob shape is cut in the stamp pass, so the
  ground under its ragged edge keeps its own look, and a splat over a print keeps the print's
  relief running.
- Puddles in mud ruts (overlay, after MudRunner's water pooling): the print map now stores the
  undisturbed ground height, so the shader knows how deep each pixel lies; below a patchy water
  level (`puddles`, `puddleDepth`) the rut floor turns into murky water with a sky reflection
  (sampled from the sky at the top of the screen), sun glint and slow ripples.
- Per-kind print look: sand prints have softer relief and finer, lighter crumbs than mud.

### Fixed
- Road look cost ~0.5 ms of GE Lua a frame with 8 trucks (vehicle boxes measured and constants
  formatted per pass every frame): boxes cached (0.5 s) and moved with the vehicle, constants
  shared; sky sampled only for glossy roads. 8 Percherons: Lua 4.08 -> 3.6 ms, 47.2 -> 48.1 fps
  (main without the road look 48.6).
- Grass flickered next to dug mud in heavy mode (clear on the gridmap_v2 material ramp, whose mud
  strip lies 12-16 m from a grass strip): every rut-floor terrain update makes the engine rebuild
  the groundcover over its box for a frame, and the one merged box per frame spanned all trucks.
  Floor writes now go out in clusters: grass-free clusters together in one update as before,
  clusters near grass layers on their own at most once a second (`physics.heavy.floorCluster`,
  `grassReach`, `grassHold`). Ramp run: updates near the grass 58 -> 18, all updates 62 -> 25.
  Grass beside a digging truck still blinks about once a second (engine: no terrain update
  without the groundcover rebuild).
- Tyre mud on the HT-55 dump truck's rear wheels: its four rear physics wheels share their hub
  nodes in pairs (one 1.27 m axle span per side), so each picked up its neighbour's tyre mesh and
  was built as a dual (two narrow skins per wheel, one on the wrong tyre). A wheel now only takes
  tyre meshes over its own tread nodes.
- Prints were dropped with 6 trucks (16 segments a frame, queue overflow): a wheel's waiting
  segment is now extended by its next report while it goes on straight (`mergeMax`); 0 dropped of
  ~20 600 in a 6-truck run (5 000 merged).
- Thin pale outlines where print, berm and splat texels meet (the interpolated lateral channel
  is no position across kinds: the point value is used there).
- Shader edits reach the game after an overlay restart: ShaderData objects are named after the
  source revision.
- `deepnode_overlay.reloadShaders()` did not change what was drawn (the PostEffects kept their
  compiled shader): it now makes new ShaderData objects and points the effects at them.

### Changed
- `ring.bodyMaxWait` 0.1 -> 1.5 s (config.json): a tile whose new ruts are all under a truck body
  waits until the whole truck has passed, so an 8x8 makes one upload per tile instead of one per
  axle. 8 Percherons on gridmap_v2: uploads 8500 -> 3900 per 5 runs, 47.5 -> 52.3 fps, low1
  35.5 -> 39.9, Lua 3.7 -> 2.6 ms, RenderShadows 6.3 -> 5.5 ms.
- `overlay.zTolerance` now counts from the undisturbed ground (not the tyre bottom); new
  `maxDepth`. Overlay constants are formatted only when they change.
- Tyre prints have no tread pattern any more, so they suit every wheel, small or big: a
  compacted, wetter band with smear streaks along the track, irregular stick-slip ripples across
  it and a lip of mud squeezed up at the edges (noise relief, filtered by the pixel footprint).
  Carried mud on hard ground is a streaky stain. Config: `phasePerMetre`, `streaks`, `lip`
  replace `lugsPerMetre`, `chevron`, `lugWidth`.

### Added
- Screen-space ground and tyre look on top of the tread prints (`overlay`, still experimental,
  off by default), after a Spintires reference: the print map now stores the surface kind and a
  berm band; the overlay draws filtered chevron relief with darkened grooves (no thin aliased
  lines, readable whatever side the sun is on), granular crumbs with tiny cast shadows on the
  berms, wet churned mud (darker, more saturated, patchy) and damp sand, and a sun highlight.
  Coated tyres leaving the soft ground print their mud (or sand dust) on hard ground, fading as
  the coat runs out. A new tyre pass makes wet and freshly mud-coated tyres darker and glossy
  (sun highlight, Fresnel sky sheen) for the 16 nearest wheels, without material flushes; it can
  also draw the coat itself (`overlay.tyreCoat`, off: the tyre mud meshes stay for now).
  Measured on gridmap_v2 (Percheron 8x8): Lua 0.06-0.09 ms/frame, CPU render +~0.15 ms; fps sat
  at the 120 cap with and without the passes (GPU cost not readable).
- Experimental tread prints (`overlay`, GUI "Experimental tread prints", off by default): tyre
  prints are painted on the GPU into a 2048² world-space map around the camera (128 m) and drawn
  over the lit scene as chevron tread relief and wet darkening in the ruts. Own HLSL post effects
  (`shaders/common/postFx/deepnode/`), no mesh uploads; the rut shape still comes from the meshes.
  The map scrolls with the camera, lugs stay in phase from one wheel report to the next, and
  tiles DeepNode resets (idle reset, Smooth ruts) erase their prints. Lua cost 0.003 ms per idle
  frame, ~0.04 ms with 16 prints; 8 extra copies of each pass did not lower fps (150 fps cap, GPU
  timer not readable: GPU cost not measured exactly).
- Soil memory (`stamp.soil`): every rut cell counts tyre passes and keeps the first pass's depth;
  pass N carves at most z1 x N^(2/(2n+1)) (Bekker's multi-pass rule) instead of straight to the
  tyre bottom. The heavy terrain floor follows the rut, so repeated passes deepen by a bounded,
  kind-dependent amount: sand packs, mud keeps giving (`soften`).
- Per-kind rut rules (`stamp.kinds`): berm share (sand 0.5 growing with depth, mud 0.35), wall
  slope (sand ~35°, mud ~58°), slip sinkage (`slipBeta`: a slipping tyre carves deeper, most in
  sand) and spin-dig factor.
- Deadline-first rebuild queue: after fresh rut fronts, waiting rebuilds are served by deadline
  (change became visible + `ring.inViewTarget` / `outViewTarget`); deepening of meshed tiles out
  of the camera's view waits until it comes into view (at most `ring.outViewMaxDefer` s).
- `ring.minVisibleChange` (6 mm): a tile re-upload whose largest change against the mesh on screen
  is smaller is skipped (~47 uploads per run, ~4 %).

- Heavy physics: sand is drawn terrain-first too (`physics.heavy.floorLift.sand` 1 in
  config.json): undug sand is the engine terrain with its decals and view distance. Same truck
  times through the sand pit and same fps; engine memory per 4 runs 15.9 -> 4.9 MB.
- LuaJIT: no closures created per call in the hot paths (timers, view cone, sort orders) and a
  branch less in `decodeZ` (`jit.v` trace aborts, see ENGINE_FINDINGS).

### Fixed
- Tread prints: relief and highlight no longer appear inside shadows (engine screen shadow mask
  `#sunShadowMask`); no grey holes in the prints (slope from the depth buffer instead of the
  normal-mapped G-buffer normal); no artefact line along the tyre centre; no green/red speckles.
- Heavy physics floor heights are written absolute from the sink pass's reference. The height
  grid rounds every write (1.5 mm steps on gridmap_v2) and the relative writes drifted down
  (-3.4 cm after 20 lower/raise cycles, measured).
- Heavy ground models are applied again after the game reloads its ground models
  (`core_environment.reset()` / mission start / ground-model file change / debug panel
  "Default"); before, heavy mode silently fell back to the vanilla values.
- Benchmark harness (`tools/benchmark/ge_extensions/dntestRun.lua`): reset with `map.safeTeleport`
  facing the captured heading and the arcade gearbox set again (trucks drove backwards in
  reverse gear after a reset).

## [0.1.4] — 2026-10-29 — 4.3 MB download (DDS tyre textures)

### Changed
- Tyre textures ship as DDS at half size (512x1024, film 256x512) in BeamNG's formats, made with
  NVIDIA Texture Tools (`tools/dev/tyre_dds.py`): colour BC7 sRGB, normal BC5, coverage order BC7
  linear (BC4, the game's data format, was clipped everywhere by the object shader's alpha test).
  Release zip 18.3 MB -> ~4.3 MB. Same look in game (wheel close-ups, mud and sand, steady state;
  coverage-by-alphaRef identical within 0.3 %). New folder `art/deepnode/tyre/`: the engine's
  texture cache keeps cooked `art/deepnode/t_tyre*.dds` from the old PNGs and loads those instead
  of same-named files.
- Tyre texture means are stored per kind (`clods.kinds.*.texMean`, measured from the source
  PNGs) instead of read from the texture at start.
- PNG sources and bake scripts moved to `tools/tyre_textures/` (not shipped).

## [0.1.3] — 2026-10-29 — gradual tyre mud, heavy physics default, decal roads switch

### Changed
- Heavy physics is the default (`physics.mode = "heavy"`).
- Decal roads on the mud are off by default; the GUI checkbox is now called "Experimental decal
  road". Off: no decal road shows on mud or sand: every decal road touching soft ground is hidden
  whole (`roads.hideOnMud`; heavy physics draws undug mud with the terrain, which drew them;
  a mud mesh up to ~5 cm above the terrain loses to the decal's depth bias). gridmap_v2: 238 roads
  hidden in 62 ms at start. On: shown again, plus the overlay in the mud meshes.
- Tyre coat look changes gradually: after a change of state (mud / sand / off the soft ground)
  the drawn colour and kind hold for `clods.lookDelay` (1 s), then blend over `clods.lookFade`
  (1 s), textures switching half way; drawn coverage moves at most `coverUpRate` 0.5 /
  `coverDownRate` 1.0 per s. gridmap_v2, Percheron on a 60 m circle (mud -> sand): colour held
  ~1.2 s, blended in ~1 s, coverage 0.48 -> 0.30 over ~0.6 s (before: colour and texture
  switched within 0.3 s, coverage jumped).
- Slower build-up, faster fall-off: `buildPerMeter` 0.03 -> 0.01 (coverage 0 -> 0.58 over 6.5 s
  in mud at 18 km/h, before full in ~3 s), coverage updates every 0.25 s per wheel (was 0.5 s:
  visible jumps); `cleanDelay` 2 -> 1 s, `looseShedPerMeter` 0.03 -> 0.1 (loose layer gone ~0.7 s
  after the delay), `cleanPerMeter` 0.002 -> 0.02 (packed layer). Tyre flushes ~4.5/s with one
  truck, 59.7 fps mean.

### Fixed
- Decal overlay switch: turning it off and on deleted the overlay materials while meshes still
  drew with them (garbage strips until each mesh was rebuilt); the copies are now updated in
  place. Overlay lift 4 -> 8 mm (z-fighting speckles beyond ~10 m).
- Tyre coat switched kind the moment a wheel crossed from mud to sand (or back): a mud-caked
  tyre turned into a thin sand film at once. The ground's kind is now kept apart from the coat's;
  the coat changes kind when the new material makes up half of it (same mass share the colour
  mixes with: ~4-6 m of driving), at once only on a nearly clean tyre.
- Coated tyres blinked or stayed bare for seconds: a wheel waiting for a skin rebuild (other kind)
  was hidden, and the rebuild itself hid it for the upload. The current skin now stays drawn and is
  replaced in place.
- Upload starvation with vsync on: createMesh blocks while the driver waits for the frame (~14 ms
  measured per tile upload at a steady 60 fps, ~1.2 ms with vsync off); the budget charged that
  wait, allowed about one upload per frame and learned absurd costs. Uploads are now charged at most
  twice their estimate (min 1.5 ms) and waits do not train the cost model. Reservations (tyre
  skins, sectors) queue up and are served in turn on upload frames, also after the rut fronts' dig
  uploads; before, a waiting sector won every frame and a reservation on a frame without uploads
  was lost.
- gridmap_v2, one Percheron on a 40 m circle across the sand/mud seam, vsync on: coated wheels
  hidden in 8 of 1920 samples (first 5 s after a reload) against 199 of 1920; 25 tile uploads/s
  against 13/s; 59-61 fps.

## [0.1.2] — 2026-10-28 — tyre mud, sand and wet looks; ~60 % less memory growth

### Fixed
- Tyre coat changed colour (and kind) out of the mud: the vehicle reports every wheel on a
  mud tile, and tiles also cover hard squares at the mud's edge, where `mudLayerAt` falls back
  to a neighbour layer or the zone/default kind (gridmap_v2: the hard start line of the sand
  lane read as mud). Tyre mud is now only fed on soft ground (`P.softAtWorld`), and a wheel
  keeps the last soft-ground colour where the ground colour is unknown.
- Mud on the tyres looked like moss camouflage (blotchy decal texture, lumpy normal map, olive
  tint). New procedural mud set (`bake_tyremud.py`, no game texture any more): a smooth clay coat,
  tread first, then shoulders and sidewalls down to the rim with ragged edges, soft lumps and the
  lug relief under the mud; own normal map `t_tyremud_nm`. `kinds.mud.groundGain` 2: drying mud
  on a tyre is lighter than the wet ground (gridmap_v2: the coat read near black in the truck's
  shadow, rubber 17 vs coat 25 grey levels; now a clay brown).
- Wet tyres looked wrapped in black plastic (uniform film colour 0.03). The water film is now
  muddy water: ground colour of the wheel's last soft ground x `filmMud` (0.5), streaked where
  water runs off (`bake_tyrefilm.py`, `t_tyrefilm_b/o`), opacity `filmOpacity` 0.4 (was 0.25).
- Sand on the tyres looked like a cake: a solid, uniform, greyish band over the whole tyre.
  - The user gui.json saved the whole `clods.kinds` table, so the sand texture paths from before
    the rename (`/art/deepmud/...`, gone) stayed pinned over config.json: no coverage map, the
    alpha clip showed the full skin. The GUI now saves only the kind colours, and loading drops
    everything but `color` from older gui.json kinds.
  - The skin sat 1.2 cm over the tread lugs (a smooth band). Sand skin: 3 mm (`kinds.sand.thickness`)
    and 10 mm below the tread surface (`kinds.sand.treadInset`), so the tyre's own lugs show
    through and the sand sits in the grooves.
  - New sand coverage order (`bake_tyresand.py`): tread, shoulders, then down the sidewall with a
    ragged, radially streaked edge (the old order was mostly speckle over the whole tyre); thin
    sidewall dust baked darker (rubber showing through). `kinds.sand.coverMax` 0.62 (was 0.92).

### Changed
- Tyre coat colour = terrain colour under the wheel (`clods.groundColor`): the layer's base map
  (sampled once at start into a `groundGrid`² grid, GBitmap, ~50 ms) plus its macro/detail mean,
  divided by the alpha-weighted mean of the kind's tyre texture, times `groundGain` (default: the
  kind's `wet`), `groundDesat` towards grey. puresands: tyre sand (190,166,142) vs lit ground
  (215,187,160), same hue (B/R 0.74; was 0.62, a fixed orange-grey colour). The fixed kind colours
  only apply where the ground colour is unknown (zones, layers without texture).
- A wheel entering a kind with other skin values (thickness, inset) rebuilds its skin once after
  1 s in it.
- Mesh pool: size-affine reuse. A released object waits in a free list keyed by the padded
  buffer sizes of its last mesh and is handed out again for a mesh of the same sizes (engine
  memory grows when an object's buffers change size). gridmap_v2, 8 Percherons, vanilla, after
  warm-up: +1.2 to +6.8 MB per run (~850 uploads) against +12 to +17 MB before; 87 % same-size
  hits. `deepnode_tileMesh.reuseStats()` (hits, fresh, steals, keyed free).
- Decal overlay size classes pair verts = corners / 2 (measured 1.95 corners per vertex) instead
  of the grid ratio 4: overlay padding 307 -> 103 corners per submesh (no new classes).
- A rebuild identical to the shown mesh (positions, normals, uvs, faces, materials) is not
  uploaded: 4.4 % of builds on gridmap_v2 (a neighbour or timer asked, nothing visible changed).
- Tyre coat colour from the ground computed without a table per wheel and coat tick (tyre mud
  update 0.41 -> 0.30 ms per frame, 8 trucks).
- `deepnode_tileMesh.uploadCensus(reset)`: uploads, submeshes, corners (layer / overlay),
  padding, distinct padded sizes.

### Results (gridmap_v2, 8 Percherons, vanilla, orbit camera on truck 1, vsync off)
- Same session, original v0.1.1 Lua swapped in and out: fps mean 45.9 (v0.1.1, 14 runs) vs
  45.3 (now, 14 runs; ±3 fps between single runs of one setup), low 1 % 24–35 vs 28–34.
  Without tyre mud 45.1 vs 48.0 (the new mud/sand/wet looks cost ~1 ms more to draw).
- Engine memory, fresh mud, 5 runs after a reload: +244–268 MB vs +96–113 MB; runs 4–5
  +12 to +26 MB each vs +0.6 to +5 MB. Repeat runs (existing ruts, 10 runs): +5.9 MB/min.
- Physics unaffected in every setup: sim/wall time 0.998–1.000, `PhysicsNodes` 1.5–1.7 ms
  with or without the mod, vehicle Lua (`PhysicsAndVLUA`) 0.35–0.45 ms.

## [0.1.1] — 2026-10-28 — grass flicker fix, faster tile rebuilds

### Fixed
- Grass (and the ground under it) flickered while mud chunks rebuilt: the replaced mesh was
  hidden one frame after its replacement was uploaded, and the new mesh was not always drawn by
  then, so for one frame the lowered terrain showed with the lifted grass standing above it.
  Measured on johnson_valley with forced sector rebuilds: 11 undrawn frames in 6 passes with a
  one-frame hold, 0 in 12 passes with 2 or 3. New `pool.hideFrames` (default 3).

### Changed
- Mesh builder: submesh arrays keep their last length and take spare element tables back only
  when a build grows; a submesh returns to its last material. Before, every tile build moved
  thousands of tables to and from the stash when submeshes changed size (tile build
  0.98 → 0.10 ms in a micro-benchmark of a 590-vertex rut tile).
- Mesh size classes: tile meshes padded to sixths instead of thirds of the largest tile, decal
  overlay submeshes from 96 instead of 384 corners (`pool.tileClasses`, `pool.decalMinCorners`).
  createMesh of a rut tile: padded to thirds 1.41 ms, exact 1.08 ms.

### Results (gridmap_v2, 8 Percherons, vanilla physics, user GUI settings, vsync off)
- Fresh mud: 38.4 fps (low1 27.6), GE Lua 7.6 ms → 40.7–41.9 fps (low1 30.9–31.5), GE Lua 4.6–5.2 ms;
  mod frame time 5.2 → 2.8–3.6 ms. Memory growth not higher (36–122 vs 113 MB/min, noisy).

## [0.1.0] — 2026-10-28 — first release

### Renamed
- Mod renamed from "Deep Mud" to **DeepNode**: extensions `deepnode_*`, folders `lua/*/extensions/deepnode`,
  `art/deepnode`, `settings/deepnode`, `scripts/deepnode`, user settings `<user folder>/settings/deepnode/`,
  benchmark helpers `dntest*`. Distributed as `DeepNode-v0.1.0.zip`.

### Added
- Terrain-first drawing for heavy physics: undug mud is the level terrain (vanilla decal roads,
  grass, colours, unlimited view distance); mud meshes only where wheels dug.
- Predictive stamping (adaptive lead from the measured rut-front latency).
- Fresh-rut-front scheduler: tiles with a fresh front in the camera view rebuild at up to 40 Hz
  outside the frame-rate governor; uploads coalesced every 2nd frame.
- `deepnode_main.rutLag().fresh` (rut front latency), `deepnode_main.pointInView`.
- Benchmark tooling (`tools/benchmark`), engine findings, open issues, contributing guide.

### Changed
- Meshed mud view distance 50 → 70 m (`sectors.loadRadius`, `ring.meshRange`, `ring.frozenOwnMeshRadius`).
- `sectors.autoSize`: sector size chosen per map from the meshed soft area in view (`sectors.autoMaxObjects` 200,
  `autoMaxTiles` 8, `sectors.tiles` is the minimum). gridmap_v2 keeps 10 m sectors.
- Heavy physics: mud `floorLift` 0.3 → full, mud `defaultDepth` 0.2 → 0.25 (same maximum sink);
  the rut floor lowers terrain only under carved cells.
- Vehicle reports 15 → 20 Hz, chassis nodes every 2nd report; rebuild waits shortened.
- Tyre mud material flushes and per-frame transforms only for trucks in view.
- Grass lift uses the visual sink depth (fixes floating grass in heavy mode).

### Results (gridmap_v2, 8 Percherons)
- Release build, 70 m view: heavy 45–47 fps fresh mud (63 MB/min), 47.5–49 fps repeat (25 MB/min);
  vanilla 39–41 fps fresh (253 MB/min), 34–48 fps repeat (132 MB/min). Heavy physics is recommended.
- Rut front latency 0.40–0.54 s → ~0.10 s; memory +199 → ~15 MB/min (fresh-mud runs); fps 53 → 54–56.
