-- deepnode_main
-- Lifecycle, terrain (layer map, sink pass), tiles, stamping, materials, config,
-- vehicle data streaming and the castRayStatic wrapper.
--
-- Engine API this file relies on (confirmed in the shipped 0.39 Lua):
--  * core_terrain.getTerrain() -> TerrainBlock            ge/extensions/core/terrain.lua:9-19
--  * tb:getPosition() is the terrain corner, tb:getSquareSize(), tb:getWorldBlockSize()
--      ge/extensions/editor/terraform/terraform.lua:538-539, ge/extensions/ui/uiNavi.lua:359-368
--  * tb:getHeightGrid(gx,gy) / tb:setHeightGrid(gx,gy,z) work in grid coordinates and the
--    terrain-local height frame (they clamp with max(0, z)); tb:updateGrid(vec3 min, vec3 max)
--    rebuilds the given grid range                       terraform.lua:197-208
--  * tb:getHeight(vec3(x,y,0)) returns world z           editor/roadRiver.lua (getHeight(vec3(x,y,0)) + 0.1)
--  * tb:getMaterialIdxWs(vec3) -> layer index            editor/rallyEditor/drivelineTab.lua:649
--  * tb:getMaterials() (0-based order = ipairs index-1)  editor/biomeTool.lua:613-618
--    material:getInternalName(), :getGroundmodelName(), :getField(name, 0)
--      editor/terrainEditor.lua:709, :809-821 (field names baseColorBaseTex, ...Size, ...)
--  * tb:getTerrFileName()                                editor/terrainEditor.lua:1068
--  * core_environment.groundModels[UPPERNAME].cdata.defaultDepth
--      ge/extensions/core/environment.lua:1456,1474-1477
--  * castRayStatic(origin, dir, maxDist[, flag]) -> distance (>= maxDist when nothing hit)
--      ge/extensions/core/cameraModes/external.lua:145-150, ge/spawn.lua:192
--  * veh:queueLuaCommand(str) / obj:queueGameEngineLua(str)  core/vehicles.lua, vehicle/*.lua
--  * ScreenSpaceShadowsPostFx :isEnabled/:enable/:disable and $AL::UseSSSmask
--      ge/extensions/core/settings/graphic.lua:110-119,1461-1470
--  * createObject('Material') + setField + registerObject   ge/client/core.lua:17-60
--  * hooks onClientPostStartMission / onClientEndMission      ge/main.lua:774,794
--    onVehicleSpawned / onVehicleResetted / onVehicleDestroyed ge/main.lua:1083,1109,1125

local M = {}
local P = {} -- private functions and state (keeps the main chunk under LuaJIT's 200-local limit)

local ffi = require('ffi')
local tnew = (function() local ok, f = pcall(require, 'table.new') return ok and f or function() return {} end end)()
-- Hot arrays are 0-based Lua tables (array part holds index 0 with table.new), not ffi arrays:
-- since the 2026-11-21 game update (BeamNG 0.40.6, LuaJIT FFI bounds fix for CVE-2026-133528)
-- no trace that indexes cdata compiles, so every ffi loop ran in the interpreter.
-- Values stored are whole numbers where the ffi type was an integer (callers floor / clamp).
local function arrN(n, v)
  local t = tnew(n + 1, 0)
  v = v or 0
  for i = 0, n - 1 do t[i] = v end
  return t
end
local function arrFill(a, n, v) for i = 0, n - 1 do a[i] = v end end

local floor, ceil, min, max, abs, sqrt, huge = math.floor, math.ceil, math.min, math.max, math.abs, math.sqrt, math.huge
local byte = string.byte
local sfmt = string.format
local logTag = 'deepnode'

local tclear = table.clear
if not tclear then
  local ok, f = pcall(require, 'table.clear')
  tclear = ok and f or function(t) for k in pairs(t) do t[k] = nil end end
end

local KEY = 65536 -- tile/sector key = y * KEY + x

local function isFinite(v)
  return type(v) == 'number' and v == v and v > -1e7 and v < 1e7
end
M.isFinite = isFinite

local function clamp(v, a, b)
  if v < a then return a elseif v > b then return b end
  return v
end

-- (the os.clock fallback lives in its own function: closures in newTimer made LuaJIT
-- abort every trace through its return, `jit.v`: "NYI: bytecode UCLO")
local function clockTimer()
  local t = { t0 = os.clock() }
  function t:stop() return (os.clock() - self.t0) * 1000 end
  function t:stopAndReset() local e = (os.clock() - self.t0) * 1000; self.t0 = os.clock(); return e end
  return t
end

local function newTimer()
  if hptimer then return hptimer() end
  return clockTimer()
end

-------------------------------------------------------------------------------
-- configuration
-------------------------------------------------------------------------------
-- Code defaults. settings/deepnode/config.json is merged over these: nested tables
-- merge, arrays replace. Every value is explained in docs/REFERENCE.md.
local defaults = {
  autoStart = true,
  -- default soft layers: name or ground model contains one of these (deepnode_materials);
  -- the Run tab list ticks more ground models per session
  softMatch = { 'mud', 'sand', 'snow' },
  layers = {
    -- 0.3 m: a car sinks to the rims and can belly out on deep tracks; in-game test
    -- showed 0.45 m trenched a stock SUV, which read as too thick
    defaultSinkDepth = 0.3,
    -- first matching text wins: mud is wetter and deeper than sand; snow 0.2 = the
    -- defaultDepth of polish_roads_winter's SNOW_DEEP (fresh snow over a packed base)
    -- firm: grass / dirt ticked by hand in the Run tab, a shallow print only
    sinkDepthByMatch = { mud = 0.35, sand = 0.2, snow = 0.2, firm = 0.08 },
    depthScale = 1,         -- multiplies every sink depth (GUI "Depth x")
    -- 4 vertices of smoothstep feather (4 m on a 1 m grid): the border has no step
    -- and the round chamfer contours hide the square grid
    featherVerts = 4,
    -- 4 cm dip at depth 0 hides terrain LOD wobble along the border line
    edgeDip = 0.04,
  },
  -- Big maps (BeamNG.earth, hundreds of km2): the mod works in a square region around the
  -- player only (layer map, distance field, sink, tiles, roads); outside it the terrain is
  -- left as it is. The region is recentred on the player once they are shiftAt m off its
  -- centre: the overlap keeps its ruts, the rest is rebuilt in one go (one terrain update).
  region = {
    enabled = 'auto',       -- true, false, or 'auto': on for terrains over autoAboveKm2
    -- over 8 km x 8 km: 8 km maps (hw550 8192 m = 67.1 km2) stay whole, no region reloads
    autoAboveKm2 = 68,
    size = 2000,            -- m: side of the region (4 km2)
    shiftAt = 500,          -- m off the region centre (either axis) that moves it
    checkEvery = 0.5,       -- s between checks
    loadBudgetMs = 4,       -- ms per frame for loading the next region (layer map, distance field)
    -- terrains with squares over maxSquare m (huge_desert: 64 m) get a virtual grid of
    -- virtualSquare m: tiles, ruts and mud work on it; heights come from the terrain surface
    maxSquare = 2,
    virtualSquare = 1,
  },
  roads = {
    -- Decal roads lie on the terrain at the height the mud surface is drawn, so the mud
    -- mesh would hide them. Terrain vertices under a decal road are not soft ground:
    -- no mud, no sink, no mesh there, and the mud border fades out beside the road.
    enabled = true,
    margin = 0.5,           -- m: extra width kept free of mud on each side of the road
    -- roads whose material contains one of these (or a softMatch text) are ignored: dirt
    -- variation decals are scattered over sand and mud and must not clear the soft ground
    skipMatch = { 'invisible', 'dirt' },
    -- Decal roads lying entirely on the mud are drawn over objects (DecalRoad.overObjects):
    -- projected onto the mud surface instead of lying on the lowered terrain under it.
    -- Switched once the mud mesh under a road is built, put back on stop.
    overObjects = true,
    overSkipMatch = { 'invisible' }, -- roads with a material containing one of these are left alone
    perFrame = 4,           -- roads switched per frame at most (regenerate costs ~0.3 ms each)
    -- lay all those roads at start onto a temporary collision proxy at the mud height
    -- (P.drapeRoads); false: switch them as their sectors load (they then stay on the
    -- lowered terrain, hidden: overObjects only sees collision meshes)
    drape = true,
    drapeWait = 0.5,        -- s between creating the proxies and the reload (collision build)
    drapeTries = 3,         -- reloads at most while the proxies' collision is not ready
    drapeFrames = 30,       -- frames between laying the roads and removing the proxies (3 was too few)
    -- mode: 'overlay' = decal roads drawn into the mud meshes (deepnode_decals, follows the
    -- mud, left out on rut cells), 'drape' = the engine's decals laid once onto the
    -- undisturbed mud (above), 'off' = no decal roads on the mud. Default off: the overlay is
    -- experimental (GUI "Experimental decal road"); off hides the decal roads on soft ground
    -- (P.coverRoads)
    -- 'copy': the engine's decals stay; the mud meshes around ruts carry copies of the roads
    -- over them (deepnode_roadCopy). 'overlay' = the older copies (deepnode_decals).
    -- 'vanilla': the engine's decals stay as the level has them, nothing else.
    -- 'shader': the decal roads over soft ground are hidden and drawn by a post effect on
    -- whatever surface is there (overlay.roads): no mesh copies, any number of overlaps.
    mode = 'shader',
    copyFlat = 0.01,        -- m: a dug square still this planar gets one quad in the copies
    copyLift = 0.008,       -- m over the mud; the copy layers draw in priority order (roadCopy)
    copyLiftStep = 0,       -- m more per renderPriority level (not needed for the order)
    -- m: road copies are torn along the contour where |surface - rest| passes this (ruts and
    -- berms show their own mud, smooth edge through the cells); 0 = drape over everything
    copyCut = 0.03,
    -- optional fade over disturbed mud: { m of mean |surface - rest| of a quad, opacity x },
    -- one fainter material clone per level (no vertex alpha in a ProceduralMesh). Off: every
    -- clone is one more submesh per mesh, and each submesh costs shadow + reflection pass
    -- time even with castShadows 0 (5 levels -10 fps with 8 trucks, BENCHMARK 15)
    copyFade = {},
    copyMerge = true,       -- drawn cells of a dug square merged into planar rectangles for the copies
    copyMergeFlat = 0.004,  -- m: largest mud deviation from a merged copy quad (under copyLift)
    -- overlay: the road's own material on the mud mesh (translucent, lit by the engine as
    -- the level's decal); false = alpha-clipped matte copies (old look)
    overlayOriginal = true,
    -- overlay: also on rut and track cells, clipped to the strip: the decal follows the
    -- dug surface. Terrain-first: the engine's own decal draws everywhere else
    overlayOnRuts = true,
    -- s after a tile's last stamp before its decal copies are built (0 = every build)
    overlayQuiet = 1.0,
    hideOnMud = true,       -- mode off: no decal road shows on soft ground (P.coverRoads)
    -- ... of these kinds only: snow maps paint their ploughed paths and tyre tracks as decal
    -- roads all over the snow (polish_roads_winter: 3478 hidden, every track gone); heavy
    -- physics draws undug snow with the terrain, so its decals show there as the map made them
    hideKinds = { 'mud', 'sand' },
    overlayAlphaRef = 110,  -- overlays are alpha-clipped (opaque pass); 0 = translucent (slow, sorts badly)
    overlayLift = 0.008,    -- m over the mud (4 mm z-fought beyond ~10 m); one overlayLiftStep per renderPriority level
    overlayLiftStep = 0.001,
    overlayRoughness = 0.85, -- fixed roughness (the decal roughness maps sparkle on a mesh); -1 = keep
    overlayRoughnessByMatch = { furrows = 1, tiretracks = 1 },
    overlaySkipMatch = { 'water' }, -- puddle decals are left out (a flat sheet as a mesh)
    overlayCellMargin = 0.12,
    insideShare = 0.9,
  },
  -- Groundcover (grass, plants) on soft layers would grow on the lowered terrain, under the
  -- mud surface. Its GroundCover is lifted by the layer's sink depth (zOffset); where one
  -- GroundCover also covers hard layers, the soft types move to a lifted copy.
  grass = {
    lift = true,
    -- GroundCover cell size (m) while heavy physics writes the rut floor. Every terrain
    -- update (tb:updateGrid) drops the grass cells over its box for a frame; the level's
    -- cells are 15-25 m (gridmap_v2), so digging 13 m from grass blinked whole meadows.
    -- 10 m cells (gridSize raised to 2 x radius / cellSize; same density, the patchy look
    -- stays; 5-7 m cells evened it out): a write 13 m away left the grass alone. 0 = off.
    cellSize = 10,
    -- only covers up to maxRadius m, and at most maxGrid cells per side: hw550's tree covers
    -- (radius 1500 / 3800 m) went from 10 / 20 to 300 / 760 cells per side, so the trees and
    -- the far grass thinned out (the same maxElements over many more cells) and the cell cache
    -- grew as the camera moved (RenderShadows 20 ms after a drive, 0.8 ms without the mod).
    -- Bigger covers keep their cells (a terrain write near them blinks a bigger cell).
    maxRadius = 150,
    maxGrid = 32,
  },
  tiles = {
    -- 5 m tiles: about one car length, so a 10 m ring is a handful of tiles
    targetSize = 5.0,
    -- 20 cm cells: about the width of a tread block, fine enough for a tyre profile
    cellSize = 0.2,
    -- rutted tiles draw untouched terrain squares as one quad (fewer vertices per upload)
    mergePlain = true,
    -- tiles being dug drawn by the graphics card from a height map (deepnode_gpuTiles)
    -- instead of a mesh upload per change; falls back to the uploads where it cannot run
    gpu = true,
  },
  ring = {
    -- Tiles are active (full detail, can be dug) where they come within boxMargin of a
    -- vehicle's footprint: an oriented box round its main body (parts that broke loose
    -- do not count), or of that box moved ahead along the vehicle's path.
    boxMargin = 3,          -- m around the footprint box
    -- an active tile freezes once it has been outside every box margin for this long
    -- (s, simulation time): its ruts stay, it stops rebuilding and settling
    freezeDelay = 1,
    lookaheadTime = 2.0,    -- prepare tiles where the vehicle will be in this many seconds
    minLookahead = 10,      -- m: look ahead at least this far whenever the vehicle moves
    prebuildReserve = 8,    -- mesh tokens kept for tiles being dug; look-ahead meshes only use tokens above this
    maxLookaheadPoints = 6, -- footprint boxes placed along the look-ahead path at most
    prepBudgetMs = 2.0,     -- per frame, tile data preparation
    maxPreparePerUpdate = 8,
    meshBudgetMs = 2.0,     -- per frame, tile mesh rebuilds
    tileRebuildHz = 5,      -- one tile rebuilds at most this often (7-truck test: 6 Hz cost 4 fps, same rut lag)
    maxTileBuildsPerFrame = 2, -- in game one rebuild costs up to ~3 ms (mesh upload); 3 per frame peaked at 9.7 ms
    -- Hard cap on mesh replaces per second (tiles + sectors). Nearest tiles go first; the
    -- rest wait. The physics collision the engine keeps per upload is returned by the
    -- collision compaction (memory.compactMB), so the frame budget is the real limit.
    maxMeshBuildsPerSec = 33,
    -- m from a vehicle's footprint box or its first look-ahead box: untouched tiles this
    -- close get their own mesh ahead of the wheels. Further look-ahead boxes only prepare
    -- tile data: their prebuilt meshes were uploads (and urgent sector re-meshes) for
    -- tiles a turning vehicle never reached.
    ownMeshRadius = -1,
    camNearDist = 30,       -- m from the camera: tiles closer rebuild at tileRebuildHz
    camFarDist = 60,        -- m: tiles this far and further rebuild at farRebuildHz
    farRebuildHz = 3,
    -- frozen rut tiles this close to the camera keep their own mesh (no sector re-mesh
    -- when a vehicle drives on); at most frozenOwnMeshMax of them
    -- In the 6-truck stress test (Johnson Valley) 300+ tiles froze and most were handed to
    -- their sectors: every handover is a sector re-mesh (2-9 ms upload). Keeping the own
    -- mesh is free (no upload; a few hundred extra objects measured at < 0.5 ms render).
    frozenOwnMeshRadius = 100,
    frozenOwnMeshMax = 150,
    meshBuildBurst = 24,
    maxVehicles = 8,        -- vehicles that get an active ring (nearest to the camera)
    vehicleRange = 400,     -- vehicles further than this from the camera are ignored
    -- vehicles that dig ruts (P.isPhysical): 'all', 'player' or 'near' (player + vehicles
    -- within physicalRange m of the camera); the others only leave screen-space prints
    physicalVehicles = 'all',
    physicalRange = 40,
    meshRange = 70,         -- m: vehicles further from the camera dig without meshes (beyond
                            -- sectors.loadRadius the mud is drawn as lowered terrain anyway)
    settleRebuildHz = 2,    -- rebuild rate of a tile that only settles (no tyre on it)
    -- s a tile may wait while all its new ruts are under a vehicle. 1.5 s: an 8x8 truck at
    -- walking pace covers a tile while all four axles dig it, so one upload shows the whole
    -- pass instead of one per axle (8 Percherons, gridmap_v2: uploads 8500 -> 3800 per 5 runs,
    -- 47.5 -> 52 fps, low1 35.5 -> 40; ruts still show right behind the rear wheels)
    bodyMaxWait = 1.5,
    bodyHideMargin = 0.5,   -- m added round the vehicle box for that test
    -- Hz: a fresh rut front in view under the body skips that wait and rebuilds at most
    -- this often (the ground between the wheels shows from the side) within bodyFreshDist m
    -- of the camera. 8 trucks, gridmap_v2: rut front 0.29 -> 0.075 s behind the wheel,
    -- uploads 2000 -> 4100 per bench, 52 -> 46 fps (no distance limit: 39-43 fps); 0 = wait
    bodyFreshHz = 20,
    bodyFreshDist = 20,
    bigChange = 0.02,       -- m: a rut change this big rebuilds at tileRebuildHz ...
    smallChangeWait = 0.4,  -- s: ... smaller ones (axles behind deepening it) wait this long
    -- Depth ladder, first rung: a re-upload whose largest change against the mesh on
    -- screen is below minVisibleChange (m) is skipped; the data keeps the change and the
    -- next real change (or the sector at freeze) shows it. Measured 2026-10-31 (4
    -- Percherons, gridmap_v2): 7.6 % of tile uploads changed < 1 cm, 14 % < 3 cm. The
    -- terrain floor sits floorMargin (3 cm) under the rut, so a few mm do not show.
    minVisibleChange = 0.006,
    -- Deadline-first queue (Recoil / UE significance style): every waiting rebuild has a
    -- deadline = when its change became visible + a target latency (fresh rut front in
    -- view: the fast path; deepening in view: inViewTarget; out of view: outViewTarget);
    -- earliest deadline first. Deepening out of the camera's view waits up to
    -- outViewMaxDefer s (or until it comes into view): same budget, spent on what is seen.
    inViewTarget = 0.3,
    outViewTarget = 1.5,
    outViewMaxDefer = 4,
    borderRebuildGap = 5,   -- s a tile waits when only its border rule changed (neighbour mesh);
                            -- most freeze first and keep a 1.5 cm step at that edge (not seen)
    farLod = 3,             -- vehicles without an active ring run reports at 1/farLod rate
    -- ring vehicles further than this from the camera report at half rate (their ruts
    -- stay continuous: each report sweeps the tyre from the last one)
    lodNearDist = 40,
    frozenLimit = 1500,     -- LRU limit of frozen rutted tiles
    streamInterval = 0.2,   -- seconds between tile streaming passes to the vehicles
    maxTilesPerStream = 12,
  },
  sectors = {
    -- 4x4 tiles = 20 m sectors: a sector re-mesh is one createMesh of the whole sector
    -- (~1.3 ms per 700 vertices in game), so smaller sectors keep the spikes small
    tiles = 4,
    -- 300 m loaded ~1000 sector objects: the shadow pass culls every one of them in each
    -- cascade (about 1.9 us per object per frame measured: +1.7 ms with 900 objects,
    -- though they cast no shadow). The lowered terrain (0.2-0.35 m) beyond 100 m does
    -- not show.
    loadRadius = 70,
    vehLoadRadius = 20,     -- m round vehicles (look-ahead points); the camera keeps loadRadius
    cacheMax = 600,         -- sectors kept hidden after leaving the radius (no rebuild on return)
    -- s an urgent sector rebuild waits to take in more fresh ruts. 0: the first rut of every
    -- tile stays covered by the old sector mesh until that rebuild (0.25 = rut 1.2 m late)
    urgentBatch = 0,
    unloadMargin = 40,
    buildBudgetMs = 2.0,
    catchUpBudgetMs = 3.0,  -- budget per frame while a sector near a vehicle is unbuilt (hole) or urgent (hidden ruts)
    nearRadius = 40,        -- m: sectors this close to a vehicle or look-ahead point rebuild first
    syncRadius = 90,        -- built synchronously at level start
    drop = 0.015,           -- sectors sit 1.5 cm lower than active tiles (no z-fighting)
    refreshInterval = 0.25,
    minRebuildGap = 1.0,    -- s between rebuilds of one sector (batches changes)
    frozenCellStride = 2,   -- left-behind ruts drawn on a 2-cell (40 cm) grid
  },
  stamp = {
    -- second in-game pass: 0.35 flow-back, a 2-cell rim and wide berms made the ruts
    -- too soft and wide; these values sit between that and the first, too-stiff set
    flowBack = 0.22,        -- share of a carved rut that flows straight back
    bermFraction = 0.4,     -- share of displaced mud that ends in the berms (rest compacts)
    bermWidthFactor = 0.6,  -- berm band width as a fraction of tyre width
    -- liquid mud (P.liquidStep): pipe-model flow round the tyres in a window per wheel.
    -- kinds: flow factor per ground kind (missing = solid); margin m round a vehicle's
    -- tyres (one window per vehicle, at most maxSize m a side); hz sub-steps;
    -- depthRef m of mud the flux moves through (wave speed); yield: slope the mud holds;
    -- damping 1/s (viscosity: slosh dies out); life s it flows after the wheel left;
    -- minStep m of change before a vertex is rewritten (each write can rebuild a tile);
    -- rebuildHz: tiles changed only by the flow since their last build rebuild this often
    -- (each upload ~1.2 ms CPU + engine draw cost; the flow at the tile rate: -6 fps, 4 trucks)
    liquid = { enabled = true, kinds = { mud = 1.0 }, margin = 1.0, maxSize = 12, hz = 20, gravity = 9.81,
               depthRef = 0.15, yield = 0.15, damping = 2.0, life = 1.2, minStep = 0.01,
               rebuildHz = 1 },
    bermMax = 0.25,         -- rut code range above the rest surface (m): the highest berm of any kind
    bermCap = 0.1,          -- berm cap above the rest surface (m), per kind in kinds.<kind>.bermCap
    -- SnowRunner-style berms (per kind, defaults here): bermPeak = where the berm is highest
    -- across its band (0 at the tyre wall .. 1 at the far edge; 0.5 = symmetric); a kind
    -- without rim sag (rimDepth 0) heaps its berm right against the tyre (no gap). bow =
    -- height of the bow wave pushed ahead of a rolling tyre as a share of its sink depth
    -- (0 = none), over bowLen x R ahead of the tyre's front; the tyre carves it again as
    -- it rolls on (into the side berms), so the wave travels with it.
    bermPeak = 0.5,
    bow = 0,
    bowLen = 0.5,
    rimCells = 1,           -- soft rim width in cells beside the tyre (cosine falloff)
    rimDepth = 0.45,        -- how far the rim sags towards the tyre edge (0..1)
    maxSlope = 1.2,         -- steepest wall wet mud holds (rise/run, about 50 degrees)
    slumpRate = 0.35,       -- share of the excess slope removed per pass
    slumpPasses = 1,        -- slope-limit passes over each stamped area
    relaxHz = 5,            -- settling updates per second
    relaxTime = 3,          -- seconds for a fresh rut to settle most of the way
    instantSettle = true,   -- ruts written at their settled depth (no settling pass, no extra uploads)
    relaxWindow = 1.0,      -- s after the last stamp: settling then snaps to its end shape
    relaxKeep = 0.75,       -- share of the deepest rut that stays after settling
    relaxKeepBerm = 0.8,    -- share of the highest berm that stays after settling
    shoulderFactor = 0.25,  -- tyre shoulder radius as a fraction of tyre width
    maxSweep = 3.0,         -- longer jumps between reports are treated as teleports (m)
    bodyRadius = 0.16,      -- dent radius under a chassis node (m)
    -- hull: the body's collision triangles under the undisturbed surface are stamped too
    -- (P.stampHull: bumpers, sills, skid plates, panels plow the mud, not only nodes)
    hull = true,
    hullEdge = 0.08,        -- m: triangle edges are rounded off over this width
    hullSkin = 0.01,        -- m: dent bottom below the triangle
    hullStep = 0.15,        -- m: sweep step between two reports
    bodySkin = 0.03,        -- dent bottom below the node centre (m)
    bodyBermWidth = 0.12,
    bodyBermFraction = 0.3,
    trackBase = 0.25,       -- base track intensity of any carve
    trackSpinGain = 0.08,   -- per m/s of wheel spin
    trackDepthGain = 2.0,   -- per m of immersion
    -- Spinning tyres dig: each report lowers the mud under the tread by
    -- spinDigRate * wheel spin (m/s) * report time, scaled by the wheel load against
    -- refWheelLoad (a heavier vehicle digs faster), down to at most spinDigMax below the
    -- tyre bottom (also load scaled) and never below the floor.
    spinDigRate = 0.012,    -- m of dig per (m/s of spin * s)
    spinDigMax = 0.12,      -- m below the tyre bottom at refWheelLoad
    -- drive torque digs (driven wheels squat under hard throttle): m per s per unit of
    -- traction ratio (drive force / wheel load) above torqueDigStart, capped by spinDigMax
    torqueDigRate = 0.08,
    torqueDigStart = 0.25,
    refWheelLoad = 3500,    -- N per wheel (about a 1400 kg car on 4 wheels)
    bearing = true,         -- rut depth from Bekker bearing sinkage (kinds.*.kc/kphi), not the tyre bottom
    -- the physics floor follows what the tyres carved, not body / hull dents: a truck that
    -- spins its wheels down comes to rest on its belly on the mud between them (real Ural
    -- 6x6 bogging in clay, video study 2026-11-11). false: dents lower the floor as well
    bellySupport = true,
    jitterZ = 0.015,        -- clumpy vertical jitter at full track intensity (m)
    jitterXY = 0.03,        -- horizontal jitter at full track intensity (m)
    -- Per soft-ground kind (the kind of the terrain square under the hub; values missing
    -- here fall back to the ones above). Sources: research notes in docs/REFERENCE.md.
    --  bermFraction: share of the displaced mud pushed into berms (Poisson-like ratio,
    --    Alvarado et al. 2022: sand ~0.5, wet clay ~0.35); bermDepthRef > 0: the share
    --    grows with rut depth (x depth / bermDepthRef, clamped 0.4..1.6): bulldozing in
    --    frictional soil grows with depth squared, so sand berms grow with deep ruts
    --  maxSlope: steepest wall (rise/run) before it slumps: dry sand ~35 deg (0.7,
    --    Sumner 1999 25 deg, SCM default 40 deg), wet mud ~58 deg (1.6, Sumner 63 deg)
    --  soilN: Bekker sinkage exponent n (clay 0.5, sandy loam 0.7, dry sand 1.1), see soil
    --  soften: mud softens with passes (MudRunner): allowed depth x (1 + soften x (passes-1))
    --  slipBeta: slip sinkage, the tyre carves beta x s / (s + 0.2) x its immersion deeper
    --    (s = slip ratio; Reece 1965: strong in sand, weak in clay; values to tune)
    --  spinDig: factor on spinDigRate / spinDigMax
    --  spinDigMax: replaces stamp.spinDigMax for the kind (mud: a spinning truck digs
    --    itself down to its belly, ~0.6 m with a 6x6 in clay)
    --  kc, kphi: Bekker moduli (N/m^(n+1), N/m^(n+2)) for the bearing sinkage (stamp.bearing):
    --    game-soft values; Percheron wheel (18 kN, 0.39 m wide, R 0.6) 0.55 m in mud, 0.13 m in sand
    --  loose: bulldozing drag (physics.plow) with the local-shear factors of loose soil
    --  plowFree: m of soil over the tyre bottom the ground model's own soft layer (defaultDepth)
    --    already drags on: a tyre plows only what stands above it
    --  sinkRef: m a ground.refLoad wheel sinks on this kind (ground.sinkScale, ground.grip)
    --  shearK: m of shear at which the soil's grip builds up (Wong tables 2.4: mud 2.5 cm, loose
    --    sand 1.5, snow 2 = between 4 inside the snow and 0.4 under rubber), rebound: m^2, see ground.rebound (0.1 MPa / Wong's unloading Au)
    --  pw: Pa, pressure scale of a snow cover on hard ground (Wong 4.59, snow A); passE: exponent
    --    of the soil memory instead of 2 / (2n + 1) (packed snow: Wong table 8.8, +6 % on pass 2)
    kinds = {
      mud = { bermFraction = 0.85, maxSlope = 1.0, soilN = 0.5, soften = 0.1, slipBeta = 0.2, spinDig = 0.8, spinDigMax = 0.3,
              kc = 800, kphi = 90000, c = 6000, phi = 10, gamma = 16000,
              sinkRef = 0.24, shearK = 0.025, rebound = 0.0016,
              rimDepth = 0, bermCap = 0.2, bermPeak = 0.4, bermWidthFactor = 1.0, bow = 0.45, bowLen = 0.75 },
      sand = { bermFraction = 0.5, maxSlope = 0.7, bermDepthRef = 0.1, soilN = 1.1, soften = 0, slipBeta = 1.0, spinDig = 1.4,
               kc = 20000, kphi = 1600000, c = 1000, phi = 30, gamma = 15500, loose = true, plowFree = 0.12,
               sinkRef = 0.13, shearK = 0.015, rebound = 0.0005,
               bermCap = 0.16, bermPeak = 0.35, bow = 0.4, bowLen = 0.45 },
      -- snow compacts under the tyre more than it is pushed aside (small berms), the walls
      -- of a packed rut stand steep; Bekker n for snow ~1.0-1.6 (Wong, Terramechanics);
      -- first values, to tune on polish_roads_winter
      snow = { bermFraction = 0.15, maxSlope = 1.4, soilN = 1.3, soften = 0, slipBeta = 0.5, spinDig = 1.0,
               c = 1000, phi = 20, gamma = 3000, sinkRef = 0.2, shearK = 0.02, rebound = 0.0012,
               pw = 61000, passE = 0.09,
               bermCap = 0.12, bermPeak = 0.35, bow = 0.25 },
      -- firm (grass, dirt): turf and packed soil compact, little is pushed aside; spinning
      -- tears it up slowly
      firm = { bermFraction = 0.2, maxSlope = 1.6, soilN = 0.8, soften = 0, slipBeta = 0.15, spinDig = 0.4,
               c = 10000, phi = 25, gamma = 17000, sinkRef = 0.06, shearK = 0.02, rebound = 0.0005 },
    },
    -- Soil memory (Bekker multi-pass rule, Chrono SCM yield memory): a cell remembers how
    -- many tyre passes it took and how deep the first one went (z1). Pass N may carve down
    -- to z1 x N^(2 / (2n + 1)) (x the soften factor), not straight to the tyre bottom:
    -- after 4 identical axles ~4x z1 in clay, ~2.4x in dry sand, so sand packs and stops
    -- deepening while mud keeps giving. A tyre sinking further than that rides a little
    -- into the drawn surface (as vanilla BeamNG mud looks). The hard floor caps it all.
    -- A pass = one wheel crossing the cell; the same wheel again after passGap s counts as
    -- a new pass. Spin digging is not limited (it is the same pass).
    -- Following wheels of the same vehicle (tandem axles) within trainGap s of the last
    -- touch count trainWeight of a pass: the soil under a multi-axle truck stays loaded, so
    -- its rear axles ride the rut the front ones dug. As full passes the 4th axle of an 8x8
    -- could dig 5.2x the first one's depth in mud (N^1 x softening): the rear axles buried
    -- themselves and the trucks bogged (gridmap_v2 runs ending at 1 m/s); now ~1.9x
    soil = { enabled = true, passGap = 0.6, trainGap = 10, trainWeight = 0.25 },
  },
  -- Ground model (2026-12-25; Wong "Terramechanics", Muro & O'Brien, Altair soft-soil tyre, see
  -- docs/REFERENCE.md). Every switch is live and on the window's Config tab; all off = v0.10.0.
  ground = {
    -- tyre grip follows the soil's shear curve (c / p + tan phi)(1 - K/(i l)(1 - e^(-i l/K))) over
    -- slip i, contact length l and pressure p, relative to a refLoad wheel at gripRefSlip
    grip = true,
    gripRefSlip = 0.3, gripMinSlip = 0.1, gripMin = 0.5, gripMax = 1.3,
    -- rut depth x (load / (width sqrt(D)))^(2/(2n+1)) relative to the reference wheel, less on
    -- tyres soft enough to flatten; at most sinkCap x sinkRef deep before slip
    sinkScale = true,
    refLoad = 18000, refWidth = 0.39, refDiameter = 1.2, -- 8x8 Percheron
    sinkMin = 0.4, sinkMax = 1.6, sinkCap = 1.6,
    carcass = 30000,        -- Pa a tyre's carcass carries on top of its air pressure
    -- a rolling tyre drags on the soil it compacts, not as a bulldozer (Wong p. 397);
    -- locked wheels, bellies and bumpers still plow
    compact = true,
    compactGain = 0.7,      -- 1 = the full formula; the engine's soft layer already drags too
    -- slip sinkage ~ (i / (1 - i))^1.07 (Muro 2.48) instead of i / (i + 0.2)
    slipCurve = true,
    slipMax = 1.0,          -- deepest slip sinkage as a share of the sinkage
    slipTime = 0.5,         -- s it takes to build up
    -- locked or skidding wheels dig in and plow
    skid = true,
    skidStart = 0.4,        -- skid ratio where it starts (Muro fig. 2.29: flat below, steep past 0.7)
    -- soil pushed aside by a tyre moving sideways (Hegedus), against its sideways velocity
    side = true,
    sideGain = 1.0,
    -- snow: sinkage levels off with pressure (pw), packed snow hardly deepens (passE)
    snow = true,
    -- a rut springs back kinds.*.rebound / depth (p / (Au z), Wong 4.24), at most 30 %:
    -- shallow ruts more, deep ones less than the flat stamp.relaxKeep
    rebound = true,
  },
  report = {
    -- wheel/body reports per second; swept stamps keep ruts continuous. 30 Hz cost 38 ms
    -- per second of GE Lua with 6 trucks digging (stress test); 15 Hz (one analytic sweep
    -- per report, 0.74 m at 40 km/h) kept the same rut lag as 20 Hz with 7 trucks
    rateHz = 15,
    maxBodyNodes = 48,
    maxHullTris = 64,       -- body collision triangles reported per vehicle at most (deepest first)
    waterHz = 5,            -- tyre-in-water checks per second
    boxHz = 10,             -- footprint box updates per second
    candidateHz = 10,       -- how often chassis nodes near the mud are looked up
    candidateMargin = 0.15, -- chassis nodes this far above the mud surface are watched
    maxCandidates = 48,     -- chassis nodes watched at most (the deepest win)
  },
  -- Dual wheels: one physics wheel carrying two tyres side by side. The tyre layout comes
  -- from the tyre meshes on the wheel's axle; without them a wheel wider than
  -- autoRatio x its radius is split into two tyres gap apart. Each tyre cuts its own rut,
  -- with a low ridge of squeezed mud between them, and carries its own mud.
  dually = {
    enabled = true,
    autoRatio = 1.05,
    gap = 0.04,
    ridge = 0.6,            -- ridge between the tyres as a share of the tyre shoulder radius
  },
  clods = {
    enabled = true,
    -- slick tyres: packed mud fills the tread, so a coated tyre grips less (the real Ural in
    -- the bog video spins on clay-packed tyres). Tread node friction x (1 - kinds[coat kind]
    -- x min(1, coat)), sent hz times per s when it moved by step (wheelMud sendGrip)
    grip = { enabled = true, hz = 4, step = 0.03, kinds = { mud = 0.45, snow = 0.2, sand = 0.1 } },
    -- mud weight: the cake is real mass on the tread nodes (sent with the grip, same rate),
    -- density (kg/m^3, wet clay ~1600-1900) x cake volume: tread (2 pi R x width) plus
    -- sideShare of both sidewalls, cake thickness from thickness / thicknessMax below.
    -- A Ural tyre at full cake carries ~150 kg on its rim: more weight, more sinkage and
    -- a heavy flywheel the engine must spin up (a caked wheel stops spinning free).
    -- step: kg change before a resend
    mass = { enabled = true, density = 1700, sideShare = 0.5, step = 2 },
    -- clod texture: BeamNG's decal-road mud set
    texDir = '/assets/materials/decalroad/mud/mud_large/',
    texBase = 't_mud_large',
    coatMax = 3.0,          -- 0..1: how much of the tyre is covered; 1..coatMax: how thick it cakes
    -- Build-up: mud is picked up per metre the tread rolls through it (spin counts: a
    -- spinning tyre churns more mud onto itself), more in deeper mud, and the coat
    -- saturates (each layer sticks less well than the one under it).
    buildPerMeter = 0.03,
    buildSpinGain = 0.5,    -- extra pick-up share per m/s of wheel spin (capped at x3)
    -- The outer layer of the coat is loose (looseShare of it, while in mud): after
    -- leaving the mud it falls off over the first metres (looseShedPerMeter), and a fast
    -- tyre flings it off (flingSpeed); the rest packs down within packTime and only
    -- wears off slowly (cleanPerMeter: ~500 m for a packed tread).
    looseShare = 0.55,
    packTime = 6,
    looseShedPerMeter = 0.03,
    cleanDelay = 2.0,       -- s out of the mud before anything falls off
    cleanPerMeter = 0.002,  -- per metre, times the coat below 1 (a thin residue lasts)
    -- Colour: mud of another kind mixes in by the share it adds to the coat (a thick
    -- cake changes colour slowly); colorMix x picked-up coat / clamp(coat, 0.1, 1.5)
    -- per frame, the material is updated once the colour moved colorStep.
    colorMix = 3,
    colorStep = 0.03,
    -- Fling: above flingSpeed (tyre surface m/s) the loose layer leaves with a time
    -- constant 1 / (flingRate x (speed - flingSpeed)) s: ~1 s at 30 mph, so a tyre in
    -- deep mud at speed keeps a packed tread and sprays the rest as chunks. The packed
    -- layer only goes above flingPackedSpeed (flingPackedRate per s and m/s).
    flingSpeed = 6.0,
    flingRate = 0.12,
    flingPackedSpeed = 18.0,
    flingPackedRate = 0.01,
    washRate = 0.2,         -- packed coat washed off per second with the tyre fully in water
    washSpeedGain = 0.05,   -- extra wash per m/s of tyre surface speed in water
    washLooseFactor = 3,    -- the loose layer washes this much faster
    -- Wet tyres (water from the vehicle: share of tread nodes under water): wetness goes
    -- up to that share at wetRate per s and dries over dryTime s (x (1 + speed /
    -- drySpeedRef): airflow). The coat material then gets roughness wetRoughness and
    -- wetDarken darker colour, and the tyre a water film (wheelMud: a translucent dark
    -- glossy layer filmLift over the whole tyre, opacity filmOpacity x wetness,
    -- roughness filmRoughness). BeamNG PBR: roughness 0 = mirror, 1 = matte, so wet =
    -- lower roughness.
    coatHz = 20,            -- coat bookkeeping rate per vehicle
    wetRate = 3,
    dryTime = 45,
    drySpeedRef = 8,
    wetRoughness = 0.22,
    wetDarken = 0.25,
    wetStep = 0.1,          -- wetness change that triggers a material update
    wetFilm = true,
    -- the film is muddy water: colour = ground colour of the wheel's last soft ground x
    -- filmMud (filmColor grey where unknown), streaked by art/deepnode/t_tyrefilm_*
    filmOpacity = 0.4,
    filmRoughness = 0.05,
    filmColor = 0.03,
    filmMud = 0.5,
    filmLift = 0.0015,
    -- x factors on the whole build-up and on every loss (GUI "Mud build-up" / "Mud wear-off")
    buildRate = 1,
    wearRate = 1,
    -- the visual tyre is surfaceOffset x radius outside the tread nodes (tyre meshes are
    -- a little bigger than the physics tyre)
    surfaceOffset = 0.04,
    -- Tyre layer (wheelMud, SnowRunner-style): the coat drawn as one more layer of the
    -- vehicle's own tyre material (coverage masks over the tread, then shoulders and
    -- sidewalls; the tyre's own normal/AO maps under it). Off, or a tyre material that
    -- already has 4 layers: the skin mesh below. layerAoTint: the tyre's AO map as colour
    -- detail on the mud (lug tops lighter, grooves darker).
    tyreLayer = true,
    layerAoTint = 0.1,
    layerRelief = 0.8,      -- strength of the dirt's own normal map (clods, grit) on the layer
    layerGap = 1.5,         -- s between two layer updates of one tyre material (a reload ~8 ms)
    -- Tyre skin (wheelMud): one mesh per wheel, built once; the material's alpha clip
    -- shows coverage = coverMax x min(1, coat)^coverExp of it (per pixel, t_tyremud_*).
    coverMax = 0.92,        -- covered share at coat 1 (the rest up to coatMax)
    coverExp = 1.1,
    flushWait = 0.25,       -- s: a waiting material update goes ahead even over budget
    flushGap = 0.4,         -- s between two material updates of one wheel (x3 far away)
    segLen = 0.06,          -- m between skin steps round the tyre
    maxSegments = 112,
    thickness = 0.012,      -- m: cake where the mud sticks first (thinner at blotch edges)
    thicknessMax = 0.035,   -- m added at coatMax (skin scaled outwards)
    lift = 0.003,           -- m: skin base over the tyre surface
    widthScale = 1.12,      -- visual / jbeam tyre width when the tyre mesh gives none
    tyreBrightness = 1,     -- factor on the kind colour (tyre skin and chunks)
    flushPerFrame = 2,      -- material updates (alphaRef + flush, ~0.5 ms) per frame at most
    refStepNear = 8,        -- alphaRef change that triggers an update near the camera (of 254)
    refStepFar = 24,        -- beyond lodNearDist
    lodNearDist = 20,
    drawDist = 150,         -- tyres further from the camera hide their mud and chunks
    -- Chunks: pooled lump meshes that drop off when loose mud sheds or is flung.
    chunkRate = 10,         -- chunks per unit of coat dropped (per wheel)
    chunkMax = 24,          -- chunks alive at once (pool size per kind)
    chunkLife = 3,          -- s on the ground before they are gone (last 40 %: sink and shrink)
    chunkSize = 0.035,      -- m base size (+ cake thickness)
    chunkFling = 0.5,       -- share of the tyre surface speed they leave with
    roughness = 0.35,
    -- Colour of the coat: the terrain colour under the wheel (base map + macro/detail
    -- mean, see P.initGroundColors) divided by the mean of the kind's tyre texture, times
    -- the kind's groundGain (default: its `wet`), moved groundDesat towards grey;
    -- `color`/`brightness`/tyreBrightness then only apply where the ground colour is
    -- unknown (no layer texture, zones). groundGrid: base map cells a side.
    groundColor = true,
    groundGrid = 128,
    -- Per soft-ground kind (the softMatch text found in the layer; zones are mud).
    -- Lumps use the textures of the layer they were picked up from, times `wet`.
    -- stick: pick-up factor; coatMax: highest coat (1 = no clumps); shed: loose/clean
    -- factor; wet: colour factor on the layer texture (wet mud is darker); roughness:
    -- lump roughness; size: lump size factor; color: colour factor of the generic lump
    -- texture, used where a layer has no texture.
    kinds = {
      -- color: factor on the monochrome tyre mud texture (mean grey 0.72)
      -- mud: own procedural textures (tools/tyre_textures/bake_tyremud.py, shipped as DDS
      -- by tools/dev/tyre_dds.py): a smooth clay coat,
      -- tread first, then the shoulders and the sidewalls down to the rim; groundGain 2:
      -- mud drying on a tyre is lighter than the wet ground (gridmap_v2: the ground colour
      -- alone read near black next to the rubber in the truck's shadow)
      mud = { stick = 1.0, coatMax = 3.0, shed = 1.0, wet = 0.85, roughness = 0.6, size = 1.0,
              color = { 0.55, 0.45, 0.35 }, texN = '/art/deepnode/tyre/t_tyremud_nm.normal.dds',
              groundGain = 2.0, texMean = 0.4767 },
      -- sand: own fine-grain tyre textures (tools/tyre_textures/bake_tyresand.py): packs into
      -- the tread, dusts the sidewalls; no caking (coatMax 1), falls off fast (shed)
      -- thickness / coverMax: per kind over the clods values (sand: a thin film in the
      -- tread grooves and a dusting down the sidewalls, not a cake); treadInset: skin
      -- below the lug tops (wheelMud buildMesh); groundGain / groundDesat: see groundColor
      sand = { stick = 0.9, coatMax = 1.0, shed = 2.0, wet = 0.88, roughness = 0.9, size = 0.6, looseShare = 0.4, brightness = 1.45,
               color = { 1.0, 0.88, 0.68 }, thickness = 0.003, coverMax = 0.62, treadInset = 0.010,
               groundGain = 1.3, groundDesat = 0.3,
               texB = '/art/deepnode/tyre/t_tyresand_b.color.dds', texO = '/art/deepnode/tyre/t_tyresand_o.data.dds',
               texN = '/art/deepnode/tyre/t_tyresand_nm.normal.dds', texMean = 0.4489 },
      -- snow: packs into the tread like sand (same order map and normals), no caking, white;
      -- colour from the ground under the wheel (groundColor) with little desaturation
      snow = { stick = 0.8, coatMax = 1.0, shed = 2.5, wet = 1.0, roughness = 0.75, size = 0.6, looseShare = 0.5,
               color = { 0.93, 0.95, 1.0 }, thickness = 0.003, coverMax = 0.7, treadInset = 0.010,
               groundGain = 1.15, groundDesat = 0.6,
               texO = '/art/deepnode/tyre/t_tyresand_o.data.dds',
               texN = '/art/deepnode/tyre/t_tyresand_nm.normal.dds', texMean = 0.4767 },
      -- firm (grass, dirt ticked by hand): nothing builds up on the tyre
      firm = { stick = 0, coatMax = 1.0, shed = 3.0, wet = 1.0, roughness = 0.8, size = 0.5,
               color = { 0.45, 0.4, 0.32 }, texMean = 0.4767 },
    },
  },
  memory = {
    gcStepKB = 0,           -- >0: one incremental Lua GC step of this size per frame (steadier heap)
    -- Collision compaction (P.compactCollision): the engine keeps the physics collision of
    -- every mesh upload until be:reloadCollision(). One reload (380-510 ms hitch on
    -- gridmap_v2) runs while the game is paused, after a vehicle reset, or when the player
    -- vehicle is below compactStopSpeed m/s, once the process grew this many MB since the
    -- last one (pause / reset: compactMinMB). 0 = off.
    compactMB = 1000,
    compactMinMB = 50,
    compactStopSpeed = 1,
  },
  debug = {
    chunks = false,         -- draw chunk borders (GUI checkbox)
    tiles = true,           -- outline layers drawn while chunks is on
    sectors = true,
    boxes = true,
    drawRadius = 80,        -- m around the camera
    lift = 0.12,            -- lines float this high over the mud surface
  },
  camera = {
    enabled = true,
    maxDist = 60,
    step = 0.25,
    maxIter = 300,
  },
  materials = {
    flipV = true,
    useDetail = true,
    -- second layer for the terrain's macro texture (see createLayerMaterials)
    macro = true,
    detailStrength = 1.0,
    defaultDetailSize = 2,     -- detail texture size (m) when the terrain material gives none
    -- Measured in game on hw550 (same view, mod off vs on, average ground colour): the
    -- terrain shader reads the base map as linear data, like an object material reading
    -- the original file. An sRGB copy came out darker and yellower (85,81,58 against
    -- vanilla 108,106,99), the original file only a little brighter (122,121,118).
    -- So no copy by default; 'copy' / 'link' stay available for levels that need them.
    -- Chunk materials now follow spinMud: sRGB copy of the base map, no tint, the layer's
    -- own roughness map and detail strengths, base UVs per layer (see baseSizeFrom).
    -- The old measured look: srgbMethod 'off', tint 0.77/0.76/0.73, roughness 0.92.
    srgbMethod = 'copy',       -- 'off', 'copy' (then link if the copy fails), or 'link'
    -- the terrain adds macro/detail overlays and its own lighting; 0.77/0.76/0.73 brought
    -- the patch to within ~2 % of vanilla ground colour in the same measurement
    tint = { 1, 1, 1 },
    -- the terrain roughness map reads as glossy on an object material (the patch looked
    -- like wet water); a fixed matte value matches the terrain's look
    roughness = -1,            -- >= 0 overrides the patch roughness (no roughness map then)
    -- 'layer' (spinMud): base UVs span the layer's baseColorBaseTexSize; a layer with only a
    -- detail texture tiles that texture every baseColorDetailTexSize metres.
    -- 'terrain': base UVs span the terrain world size (old deepnode mapping).
    baseSizeFrom = 'layer',
    defaultDetailStrength = 0.5,       -- when the layer gives no baseColorDetailStrength
    viewDistance = 10,         -- m: the terrain fades macro/detail with distance, the mud takes their strength here
    defaultNormalDetailStrength = 0.8, -- when the layer gives no normalDetailStrength
    fallbackTexSize = 4,               -- metres per repeat of the fallback material
  },
  -- Idle reset per chunk: a frozen rut tile (outside every vehicle's active ring) that
  -- nobody has dug or driven near for idleSeconds (simulation time, a paused game does
  -- not count) is released, so its ruts go back to the untouched surface. Ruts near a
  -- vehicle are never touched. Keeps rut meshes and memory small. 0 = off.
  reset = {
    idleSeconds = 120,
  },
  -- Physics (deepnode_physics). 'vanilla': BeamNG's own ground models, the terrain under
  -- the mud is lowered by the full sink depth. 'heavy': still the engine's own physics,
  -- but the soft ground models are made thicker (deeper soft layer, more viscous: mud
  -- slows a truck to ~30 km/h, sand ~13 % slower than vanilla), and the hard floor under
  -- undisturbed mud is floorLift higher; where ruts are dug the terrain is lowered under
  -- them, so rut walls are real terrain the tyres have to climb (4WD, diff locks and low
  -- range work as in vanilla). Changing the mode restarts the mod (new sink pass).
  physics = {
    mode = 'heavy',
    heavy = {
      -- ground model values per soft kind (absolute, see art/groundmodels.json fields)
      groundModels = {
        mud = { defaultDepth = 0.2, flowConsistencyIndex = 17000, fluidDensity = 20000,
          staticFrictionCoefficient = 0.35, slidingFrictionCoefficient = 0.32 },
        sand = { defaultDepth = 0.14, flowConsistencyIndex = 7500, fluidDensity = 30000 },
        -- snow: polish_roads_winter's SNOW_DEEP (that map's own deep-snow ground model)
        snow = { defaultDepth = 0.2, staticFrictionCoefficient = 0.65, slidingFrictionCoefficient = 0.4,
          hydrodynamicFriction = 0.01, stribeckVelocity = 3, roughnessCoefficient = 0.3, fluidDensity = 481,
          flowConsistencyIndex = 300, flowBehaviorIndex = 0.8, dragAnisotropy = 0, shearStrength = 0 },
        -- firm: a thin soft top over the level's own ground model (its grip and density stay)
        firm = { defaultDepth = 0.06, flowConsistencyIndex = 3000 },
      },
      -- m the hard floor starts above the vanilla sink (>= the sink depth: terrain-first, the
      -- terrain draws undug ground). Sand too since 2026-10-31: same truck times through the
      -- gridmap_v2 sand pit (5.9 / 9.1 / 11.8 s to 30 / 60 / 90 m), same fps, engine memory
      -- per 4 runs 15.9 -> 4.9 MB (the floor follows the dug ruts, as for mud)
      floorLift = { mud = 0.6, sand = 0.3, snow = 0.2, firm = 1.0 },
      -- m drawn rut span per kind in heavy mode (replaces layers.sinkDepthByMatch): mud
      -- 0.65 with lift 0.6 keeps the undug floor 5 cm down as with 0.35 / 0.3, but a truck
      -- spinning in place can dig its wheels belly-deep (stamp.bellySupport)
      sinkDepth = { mud = 0.65 },
      floorReach = 0.3,    -- squares round a terrain vertex whose ruts lower it
      floorMargin = 0.03,  -- m the terrain stays under the rut surface (hidden by the mesh)
      floorHz = 5,         -- rut floor recomputes per second
      floorGap = 0.6,      -- s between floor writes: the physics takes a terrain change only
                           -- ~0.55 s after the last tb:updateGrid (deepnode_physics write)
      lowDrawAll = false,  -- terrain drawn at the full sink level under all soft ground (the mesh
                           -- then draws every dune: lighter, no terrain ripples on johnson_valley)
      lowDrawRuts = true,  -- terrain drawn at the full sink level only under dug ruts (once, when
                           -- the first rut reaches a vertex); the floor is physics only there and
                           -- sits the soft-layer depth above the rut
      floorSoftShare = 1,  -- share of the kind's ground-model defaultDepth the floor stays above the rut
      floorMaxVerts = 600, -- terrain vertices written per frame at most
      -- every terrain update rebuilds the grass (GroundCover) over its box, missing for a
      -- frame (deepnode_physics): writes are grouped in clusters of floorCluster squares,
      -- merged into one update while the joint box stays grassReach m clear of grass
      -- layers; a cluster near grass is written alone at most every grassHold s
      floorCluster = 16,
      grassReach = 12,     -- 25 m level cells: a box 16 m from grass still hid some, 24 m none; with grass.cellSize 10: none at 13 m
      grassHold = 1.0,     -- with grassSplit: longest wait for the redraw while the grass is in view
      -- tb:updateGrid refreshes physics everywhere but redraws terrain and grass only in its
      -- box: clusters near grass go to physics at once (far dummy box) and are redrawn once
      -- their grass cells are out of view (or after grassHold s)
      grassSplit = true,
      grassViewRange = 160, -- m: grass cells farther from the camera count as out of view
      -- a waiting group forces its redraw (after grassHold) only once a vertex is lower than
      -- drawn by more than this share of floorMargin (the stale terrain then hides the rut);
      -- smaller changes and raises wait until the grass is out of view
      grassRedrawShare = 0.7,
      -- the terrain under soft ground in clusters near grass is DRAWN at the full sink level
      -- from the start (one redraw at load) and its heights go back for physics with a far
      -- dummy box: the mud mesh draws the surface there and later floor writes are physics
      -- only, never a redraw, so the grass beside them never blinks
      grassLowDraw = true,
      raiseClear = 8,      -- m: terrain is raised back (rut reset) only this far from vehicles
      -- terrain updates cost more on big terrains (hw550 8192^2: 15-78 ms each): above
      -- slowUpdateMs (measured) the floor is written at most every slowUpdateGap s
      slowUpdateMs = 8,
      slowUpdateGap = 2,
      -- stopped vehicles keep their floor (deepnode_physics heldWheels): no floor lowering
      -- under the wheels of a vehicle slower than holdSpeed m/s unless the wheel spins
      -- faster than holdSpin m/s; reach: wheel radius x 0.8 + holdPad squares
      holdSpeed = 0.8,
      holdSpin = 1.0,
      holdPad = 0.75,
      -- rut walls of the mud mesh push the tyres (P.rutGuide): lateral force = -gain x
      -- wheel load x relief slope across the tyre (|slope| <= maxSlope), sampled over the
      -- tyre width + edge on each side
      rutGuide = { enabled = true, gain = 1.0, maxSlope = 1.0, edge = 0.05 },
    },
    -- Bulldozing (plow) drag: the drawn mud has no collision, so a tyre or a belly pushing
    -- through it felt nothing. Each wheel and each chassis node under the mud gets the
    -- Bekker / Wong bulldozing resistance of the mud ahead of it (stamp.kinds c, phi, gamma):
    --   Rb = b (0.67 c z Kc + 0.5 gamma z^2 Kgamma)
    --   Kc = (Nc - tan phi) cos^2 phi, Kgamma = (2 Ngamma / tan phi + 1) cos^2 phi
    -- z: drawn surface ahead (lookAhead x R along the motion) above the tyre bottom /
    -- node; a tyre following an old rut meets little new mud (multi-pass gets easier).
    -- Opposes the horizontal motion, x min(1, speed / vRef) (no push at a standstill),
    -- gain x; a wheel's at most maxLoadShare x its load, a node's at most nodeMax N;
    -- bodyWidth: m of plowing face per chassis node. Applied by deepnode_vehicle.setPlow.
    plow = { enabled = true, gain = 1.0, vRef = 0.4, lookAhead = 0.6, maxLoadShare = 0.6,
      bodyWidth = 0.12, bodyAhead = 0.3, nodeMax = 6000 },
  },
  -- Frame-rate governor. All mesh uploads of a frame (tiles, sectors, tyre mud) share an
  -- upload budget in ms (tileMesh.canUpload). Once a second the budget shrinks when the
  -- game ran below targetFps and grows back slowly when it ran at the cap.
  perf = {
    targetFps = 70,         -- capped at 88 % of the best second seen (slower PCs)
    uploadMsStart = 3,
    -- mesh uploads only every uploadEvery-th frame (with that many frames' budget): each
    -- frame with uploads also costs engine time outside createMesh. 8 trucks, gridmap_v2:
    -- 1: 55.0 fps low1 43 rut lag 0.55 s; 3: 56.7 / 47.4 / 0.63 s; 6: 57.3 / 49.8 / 0.98 s
    uploadEvery = 3,
    uploadMsMin = 1.2,      -- floor: below it ruts lag (0.6: 0.7 s near, 1.9 s far with 8 trucks)
    uploadMsMax = 4,
  },
  render = {
    disableSSS = true,
  },
  pool = {
    initial = 200,
    growStep = 16,
    -- How a chunk gets new geometry. The new mesh always goes to a hidden object that is
    -- shown at once, and the old one is hidden on the next frame (replacing the visible
    -- object's geometry in place made the chunk vanish for a frame: flicker).
    -- 'pair': each chunk alternates between two objects of its own (the old one becomes
    --   its spare); 'swap': a fresh object from the shared pool each time.
    mode = 'pair',
    -- frames the replaced object stays visible after its replacement was uploaded
    -- (1 left the chunk undrawn in some frames: the lowered terrain and the lifted grass
    -- showed through for a frame while chunks rebuilt)
    hideFrames = 3,
    -- mesh size classes (tileMesh padMeshes): engine memory grows per distinct mesh
    -- size, createMesh time per padded corner; collision compaction frees that memory, so
    -- 24 (pad 13-15 %, was 20-29 % at 6: ~8 % less upload time, JV 6 trucks 2026-11-09)
    tileClasses = 24,
    decalMinCorners = 96,
  },
  gui = {
    openOnStart = true,
  },
  -- Screen-space ground and tyre look (deepnode_overlay, experimental): tyre prints are
  -- painted on the GPU into a world-space map around the camera and drawn over the lit scene
  -- (tread relief, granular crumbs on the berms, wet churned colour, sun highlight; mud carried
  -- onto hard ground by coated tyres); wet tyres drawn darker and glossy. No mesh uploads; the
  -- rut shape still comes from the mud meshes.
  overlay = {
    enabled = true,         -- GUI "Experimental tread prints", on by default since v0.3.0
    -- Road shader (roads.mode 'shader'): the decal roads DeepNode hides over soft ground drawn
    -- again in screen space from a world-space road map, on whatever surface is there, so they
    -- sink into the ruts; lit with the engine's own light buffer, SH ambient and AO
    -- (deepnode_overlay, roadStampP / roadLitP / roadDrawP.hlsl). One pass per renderPriority +
    -- material, any number of overlapping roads (up to `layers` per map texel).
    roads = {
      -- the map holds `layers` entries per texel, two RGBA16F texels each (2 x layers x
      -- mapSize by mapSize, plus a copy of it): 512 x 8 layers = 2 x 33.6 MB of video memory,
      -- 37.5 cm texels over 192 m (u, v are extrapolated from the texel centre: texel size does
      -- not blur the road)
      mapSize = 512,        -- texels per side
      span = 192,           -- m covered by the road map around the camera
      -- road entries per texel (1..8): more overlapping roads drop the lowest (gridmap_v2's pit
      -- stacks up to 7; 4 dropped the water under the mud)
      layers = 8,
      recentreMargin = 48,  -- m: the road map follows the camera this close to an edge
      quadsPerFrame = 32,   -- road quads painted per frame (shader limit 32)
      margin = 0,           -- m beyond the road edges a texel still takes a road (at least 0.75 texel)
      edgeFade = 12,        -- m: roads fade out towards the map edge
      ao = true,            -- engine ambient occlusion (#gtaoOutput) on the road's ambient light
      normalStrength = 1.0, -- road normal map tilt
      -- relight by the road normal (0: ground lighting only); 1 overshot the engine's relief
      -- contrast on gridmap_v2 mud_large (spread 26.6 vs 22.4, none 21.1, 2026-11-08)
      relief = 0.5,
      alphaGain = 1.0,
      -- the road follows ruts and berms like the engine's decal over deformed terrain: steep
      -- rut walls and berms well above the road keep it (vehicles are masked separately)
      minNormalZ = 0.15,    -- no road on faces steeper than this
      zAbove = 0.4,         -- m: drawn on surfaces up to this far above the road's own height (berms)
      zBelow = 1.5,         -- m: and down to this far below it (ruts)
      skipMatch = { 'invisible' },
      -- engine draw order: lower renderPriority numbers on top (rig check 2026-11-07)
      lowPriorityOnTop = true,
      debug = 0,            -- 1: u / v, 2: light only
    },
    mapSize = 2048,         -- texels per side of the rut map
    span = 128,             -- m covered by the map (6.25 cm texels at 2048)
    recentreMargin = 24,    -- m: the map follows the camera when it gets this close to an edge (prints are lost)
    segmentsPerFrame = 16,  -- prints painted per frame (shader limit 16)
    queueMax = 512,
    mergeMax = 3,           -- m: a wheel's waiting print segment is extended up to this length
    edge = 0.03,            -- m soft print edge
    strength = 1.0,
    -- the print has no tread pattern (any wheel, small or big): smear streaks along the
    -- track, irregular stick-slip ripples across it, a lip squeezed up at the edges
    phasePerMetre = 4,      -- along-track coordinate scale (pattern repeats every 64 / this m)
    streaks = 0.65,         -- streak share of the relief (the rest: ripples)
    pressDepth = 0.025,     -- m: depth of the print relief
    lip = 0.8,              -- edge lip height, x pressDepth
    parallax = 6,           -- ray march steps into the print relief (MudRunner track parallax), 0 = off
    parallaxDepth = 1.0,    -- depth of that relief, x pressDepth
    grooveDark = 0.4,       -- darkening of the deepest pressed parts
    -- engine light (Ghidra: PostEffect::_setupConstants fills $sunDirection / $ambientSH9 in
    -- every post effect): relief relit as the engine lights a material (light pre-pass
    -- diffuse + SH9 x AO, packed at ReflectDepthBin), sun glint from the shadowed sun light,
    -- sheen / puddles reflect the sky SH9. false: the estimates below (ambient, groundAlbedo)
    engineLight = true,
    ambient = 0.45,         -- ambient share in the relight ratio
    highlight = 1.0,        -- sun highlight on wet ground
    wetSheen = 0.3,         -- sky reflection on wet ground at grazing angles (x Fresnel x smooth wetness)
    useShadowMask = true,   -- engine screen shadow mask (#sunShadowMask): no relief / highlight in shadow
    groundAlbedo = 0.3,     -- ground albedo guess: light level for the sun highlight = scene / this
    fadeStart = 35,         -- m from the camera
    fadeLength = 25,
    zTolerance = 0.35,      -- m: pixels this far above the undisturbed ground are left alone (vehicles)
    bermZTolerance = 0.5,   -- m: the same over a berm (berms stand above the ground)
    maxDepth = 1.2,         -- m: deepest rut floor below the undisturbed ground that is drawn
    -- puddles in mud ruts: water fills ruts deeper than puddleDepth below the undisturbed ground
    -- (patchy level, lower when puddles < 1), murk = how opaque the muddy water is
    puddles = 0.7,
    puddleDepth = 0.1,
    puddleMurk = 0.7,
    -- 'fill': water pools in the closed hollows of the ruts (cell heights flood-filled per
    -- quiet tile, puddles = share of each hollow's spill depth that holds water); 'noise': the
    -- old patchy level below puddleDepth
    puddleMode = 'fill',
    poolMin = 0.03,         -- m: shallower hollows hold no water
    poolQuiet = 0.8,        -- s a tile must go unstamped before its pools are worked out
    poolMaxPerSec = 6,      -- tiles per second
    -- wet trenches: mud ruts deeper than start m below the undisturbed ground get wetter
    -- (up to wet), smoother and darker (darken) over range m
    trench = { start = 0.08, range = 0.12, wet = 0.95, darken = 0.12 },
    -- depth shading and wet rim: floors darker down to floorDepth m (floor), berm tops lighter
    -- (bermLift), a dark wet band at the churned soil's edge (rim)
    shade = { rim = 0.35, floor = 0.3, floorDepth = 0.4, bermLift = 0.15 },
    minNormalZ = 0.45,      -- ground steeper than this fades out (geometric slope from depth)
    bermReach = { mud = 2.4, sand = 2.6, snow = 2.0, firm = 1.8 }, -- berm band beside the print, x tyre half width
    -- soft layers whose name contains one of these read as dry soil: sand look (no wet mud,
    -- no puddles, no splats from the print colour side)
    drySoil = { 'dust', 'dry', 'desert', 'sand', 'snow' },
    -- per soft kind: wet darkening, saturation gain, wetness (0..1), crumb density on the berms
    mud = { darken = 0.5, saturate = 0.35, wet = 0.9, bermCrumbs = 0.75, crumbLift = 0.12 },
    sand = { darken = 0.15, saturate = 0.05, wet = 0.35, bermCrumbs = 0.35, relief = 0.45, crumbHeight = 0.3,
             crumbLift = 0.25 },
    grain = { size = 0.05, height = 1.2, printDensity = 0.15, churnSize = 0.35 }, -- crumb size m, height x size
    -- mud a coated tyre leaves on hard ground: tread-shaped stains while coat >= minCoat,
    -- strength coat x perCoat, one print every step m, starting afterSoft s off the soft ground;
    -- the stain tints the lit ground by color (hue) x gain (brightness)
    carry = { enabled = true, color = { 0.16, 0.12, 0.085 }, gain = 0.5, opacity = 0.85, minCoat = 0.08,
              perCoat = 1.2, step = 0.12, afterSoft = 0.3 },
    dust = { color = { 0.5, 0.45, 0.36 }, gain = 1.35, opacity = 0.45 }, -- sand carried onto hard ground
    -- tracks on hard terrain (no deformation): a clean wheel on a terrain material whose name
    -- contains one of the grass / dirt parts leaves a flattened grass or compacted dirt track
    -- (one print every step m, only within maxGap m of the terrain: not on road meshes)
    tracks = { enabled = true, step = 0.15, maxGap = 0.25, relief = 0.4,
               grass = { 'grass', 'meadow', 'field', 'lawn', 'moss', 'weed' },
               dirt = { 'dirt', 'gravel', 'soil', 'ground', 'forest', 'trail', 'track', 'mud', 'sand' },
               grassDarken = 0.22, grassDesat = 0.25, dirtDarken = 0.12 },
    -- wet tracks: a tyre wet from water (wetness >= minWet) leaves dark glossy prints on hard
    -- ground (strength wetness x perWet) that dry out over dryTime s (< 60, the map keeps the
    -- paint time mod 64 s)
    wetTracks = { enabled = true, minWet = 0.15, perWet = 1.3, dryTime = 55, darken = 0.35 },
    -- mud splats thrown by wheels spinning in mud (slip above minSpin m/s): perSpin splats per s
    -- per m/s of slip (at most maxPerSec), landing up to reach m behind the wheel (full reach at
    -- fullSpin m/s), radius sizeMin..sizeMax m; tinted like the carried mud
    splats = { enabled = true, minSpin = 0.8, perSpin = 1.2, maxPerSec = 6, reach = 3, fullSpin = 6,
               sizeMin = 0.08, sizeMax = 0.3, color = { 0.12, 0.105, 0.09 }, gain = 0.45, opacity = 0.85 },
    -- wet tyres (screen-space): wheels within tyreRange m, nearest tyreMaxWheels (shader limit 32)
    tyres = true,
    tyreRange = 40,
    tyreMaxWheels = 32,
    tyreWetDarken = 0.35,
    tyreAlbedo = 0.06,      -- tyre albedo guess: light level for highlight / coat = scene / this
    tyreHighlight = 1.0,
    tyreMudWet = 0.7,       -- wetness of a fresh mud coat
    tyreMudDry = 25,        -- s: a mud coat's sheen fades after leaving the mud
    -- Tyre mud coat drawn by the tyre shader (wheelMud keeps 32 arcs round each tyre: the coat
    -- starts at the contact patch, creeps round as the tyre rolls, thickens per pass). Wheels
    -- it draws show no skin mesh and need no material flushes; the clods.tyreLayer is off.
    tyreCoat = true,
    tyreCoatLump = 0.03,    -- m lump size of a thin coat (lumps grow with the cake)
    tyreCoatDryLift = 1.3,  -- albedo factor of dried mud over fresh wet mud
    tyreCoatCracks = 0.6,   -- strength of the crack lines in thick dried mud
    debug = 0,              -- 1 sun term, 2 coverage (red print, blue berm, green carried), 3 shadow mask,
                            -- 5 tyre pixels, 10 tyre coat (r cover, g thickness, b freshness),
                            -- 11 tyre coat light (r opacity, g engine light x 4, b albedo x 4)
  },
}

function P.isArray(t)
  return type(t) == 'table' and (t[1] ~= nil or next(t) == nil)
end

function P.copy(v)
  if type(v) ~= 'table' then return v end
  local r = {}
  for k, x in pairs(v) do r[k] = P.copy(x) end
  return r
end

function P.mergeConfig(dst, src)
  for k, v in pairs(src) do
    if type(v) == 'table' and next(v) == nil and type(dst[k]) == 'table' and not P.isArray(dst[k]) then
      -- an empty section ({} reads as an empty array) must not wipe the defaults
    elseif type(v) == 'table' and not P.isArray(v) and type(dst[k]) == 'table' and not P.isArray(dst[k]) then
      P.mergeConfig(dst[k], v)
    else
      dst[k] = P.copy(v)
    end
  end
  return dst
end
M.mergeConfig = P.mergeConfig

local cfg = P.copy(defaults)
M.cfg = cfg

-- GUI changes live in their own file (user folder), merged over config.json, so the
-- mod's config.json stays the reference and "Defaults" only has to delete this file.
P.GUI_CFG = '/settings/deepnode/gui.json'

function P.loadConfig()
  local c = P.copy(defaults)
  local file = jsonReadFile and jsonReadFile('/settings/deepnode/config.json')
  if type(file) == 'table' then P.mergeConfig(c, file) end
  local g = jsonReadFile and FS and FS:fileExists(P.GUI_CFG) and jsonReadFile(P.GUI_CFG)
  if type(g) == 'table' then
    -- the GUI owns only the kind colours: older gui.json files saved whole kinds (with
    -- texture paths from before the rename), which pinned them over config.json
    local ks = type(g.clods) == 'table' and g.clods.kinds
    if type(ks) == 'table' then
      for k, K in pairs(ks) do
        ks[k] = type(K) == 'table' and type(K.color) == 'table' and { color = K.color } or nil
      end
    end
    P.mergeConfig(c, g)
  end
  cfg = c
  M.cfg = c
  return c
end
M.loadConfig = P.loadConfig

-- tbl: nested table of the values the GUI owns ({ring = {boxMargin = 4}, ...})
function M.saveGuiConfig(tbl)
  if jsonWriteFile then jsonWriteFile(P.GUI_CFG, tbl, true) end
end

-- drop the GUI file and go back to config.json (restarts when running)
function M.resetGuiConfig()
  if FS and FS:fileExists(P.GUI_CFG) then FS:removeFile(P.GUI_CFG) end
  P.debugChunksOverride = nil
  -- M.isRunning: the `running` local is declared further down this file
  if M.isRunning() then P.stop(true); P.start() else P.loadConfig() end
end

-------------------------------------------------------------------------------
-- state
-------------------------------------------------------------------------------
local running = false
P.startRequested = false
P.session = 0
local simTime = 0
P.levelName = nil

local ter = nil            -- terrain info, see initTerrain
M.ter = nil
-- Region (cfg.region): the mod only works inside a box of terrain vertices regX0..regX1 x
-- regY0..regY1 around the player (the whole terrain on small maps). Outside it every vertex
-- counts as hard ground. The layer map, distance field and engine fallback cache below hold
-- the box only (index (gy - regY0) * regW + gx - regX0), so a 16384^2 map needs ~1 MB per
-- km2 instead of 268 MB for each of them, and start / shifts touch the box only.
local regX0, regY0, regX1, regY1, regW = 0, 0, -1, -1, 0
-- Coarse terrains (ter.K > 1, see P.initTerrain): the grid above is a virtual grid K times
-- finer than the terrain's; the layer map is held for the real vertices rRegX0.. (rRegW wide)
-- and a virtual vertex takes the layer of its nearest real vertex. K = 1: both the same.
local regK, rRegX0, rRegY0, rRegW = 1, 0, 0, 0
local rows = nil           -- layer map rows of the region (Lua strings, real gy order: rows[ry - rRegY0 + 1])
local engineFallback = false
P.orientation = 'none'
local f2e = ffi.new('uint8_t[256]')
local layerSoft = ffi.new('uint8_t[256]')
local layerDepth = ffi.new('float[256]')
local layers = {}
local dist = nil           -- uint8 [region]: chamfer distance to a non-soft vertex, capped
local distCap = 4
local featherVerts = 3
local edgeDip = 0.04
local engineCache = nil    -- fallback: uint8 [region] layer map read from the engine
local zones = {}
local zoneBox = nil
P.zoneMat = 255
P.memberPad = 1.5

P.sinkIdx = nil
P.sinkRaw = nil
P.sinkCount = 0
P.sinkCapacity = 0
P.shortfall = {}
P.lowDrawn = {} -- vertex -> true: terrain drawn at the full sink level (physics.heavy.grassLowDraw)
P.lowSoon = {}  -- vertex -> true: about to be, the meshes cover its squares first (P.coverFirst)
P.sinkBox = nil
local sinkApplied = false
-- decal roads as ruts from the start (deepnode_preRut): per-vertex offset of the rest
-- surface, per-vertex terrain dip, per-tile cell offsets; nil when off
local preV, preDip, preOff = nil, nil, nil
P.loweredSectors = {}

local TS, CPS, N, CELL, TILE = 5, 5, 25, 0.2, 5
local SEC = 6
local bermMax = 0.12
P.baseSize = 1024

local tiles = {}
M.tiles = tiles
P.emptyTiles = {}
P.frozenCount = 0
P.activeCount = 0
P.frozenPerSector = {}
P.changedTiles = {}
P.floorTiles = {} -- tile key -> 'lower' (ruts dug) or 'reset' (ruts gone): heavy rut floor to redo
P.liftOn = false

P.vehs = {}
P.matNames = {}
P.ownedMaterials = {}
P.FALLBACK_MAT = 'deepnode_fallback'
P.preloadObj = nil
P.preloadTimer = 0

P.origCast = nil
P.castWrapper = nil
P.castActive = false
P.sssSaved = nil

P.stats = {
  layerMapMs = 0, distMs = 0, sinkMs = 0, materialsMs = 0, syncSectorsMs = 0, startMs = 0,
  sunkVertices = 0, orientation = 'none', lastFrameMs = 0, maxFrameMs = 0, maxFrameAge = 0,
  slowCalls = 0, prepared = 0, stamps = 0, skippedSmall = 0, rays = 0, rayHits = 0, lastError = '',
}
M.statsTable = P.stats

P.mods = {}  -- other deepnode extensions

function P.mod(name)
  return extensions and extensions['deepnode_' .. name] or P.mods[name]
end
M.setModuleForTests = function(name, m) P.mods[name] = m end

-------------------------------------------------------------------------------
-- small helpers shared with other modules
-------------------------------------------------------------------------------
function M.tileKey(tx, ty) return ty * KEY + tx end
function M.sectorKeyOfTile(tx, ty) return floor(ty / SEC) * KEY + floor(tx / SEC) end
function M.isRunning() return running end
-- the terrain is always lowered under the mud (sink): kept for the other modules
function M.isSink() return true end
function M.getMode() return 'sink' end
function M.simTime() return simTime end
M.KEY = KEY

function P.sectorKeyOfTile(tx, ty) return floor(ty / SEC) * KEY + floor(tx / SEC) end

-- terrain-vertex world z (pitfall 1: getHeightGrid may be local or world)
P.hv = nil
local function gridZ(gx, gy)
  if ter.K > 1 then
    -- virtual vertex: the terrain surface there
    local v = P.hv
    if not v then v = vec3(); P.hv = v end
    v:set(ter.ox + gx * ter.sq, ter.oy + gy * ter.sq, 0)
    return ter.tb:getHeight(v)
  end
  local h = ter.tb:getHeightGrid(gx, gy)
  if ter.localZ then return h + ter.oz end
  return h
end

-- UVs of layer m (spinMud mapping): terrain-space base UVs for a layer with a base map
-- (same as the terrain shader), world-tiled every uvSize metres otherwise (detail-only
-- layer, fallback material). m nil: the old single terrain-wide mapping.
P.matUV = {}  -- [layer idx] = { size, base }
function M.uvOf(x, y, m)
  local e = m and P.matUV[m]
  if not e then
    if m and not P.matNames[m] then
      local s = cfg.materials.fallbackTexSize or 4
      return x / s, y / s
    end
    e = { size = P.baseSize, base = true }
  end
  -- + half a heightmap square: the terrain's own UVs carry it (terrain.h.hlsl calculateTerrainVertexPos)
  local h = 0.5 * ter.realSq
  local u = (x - ter.ox + h) / e.size
  local v = (y - ter.oy + h) / e.size
  if not e.base then return u, v end
  -- -v, not 1 - v (same base map): the macro and detail UVs are this x size ratio, and the 1
  -- moved them by the ratio's fraction (snowy_mountain 4096 / 120: macro map 16 m off)
  if cfg.materials.flipV then v = -v end
  return u, v
end

function M.matName(m)
  return P.matNames[m] or P.FALLBACK_MAT
end

-- rut code: 0 = floor, 128 = rest surface, 255 = rest + bermMax
-- Branch-free (min / max compile without side exits): side traces off a branch here failed
-- in LuaJIT ("register coalescing too complex", jit.v, hundreds per 5 s with 8 trucks) and
-- ran the rest of the caller's loop iteration in the interpreter. Same values (a berm cell
-- adds to f + (r - f), which can differ from r by one float ulp).
local function decodeZ(t, idx)
  local c, r = t.rut[idx], t.rest[idx]
  local f = min(t.floor[idx], r)
  return f + (r - f) * min(c, 128) * 0.0078125 + max(c - 128, 0) / 127 * bermMax
end
M.decodeZ = decodeZ
-- z of any rut code at a vertex (t.sup holds codes like t.rut)
function M.decodeCode(t, idx, c)
  local r = t.rest[idx]
  local f = min(t.floor[idx], r)
  return f + (r - f) * min(c, 128) * 0.0078125 + max(c - 128, 0) / 127 * bermMax
end

-- branch-free like decodeZ: the berm code and the rut code are both computed (one of them
-- is 128 = rest) and summed; identical results to the old z >= rest / z < rest branches
local function encodeZ(t, idx, z)
  local r = t.rest[idx]
  local up = min(255, 128 + floor(max(z - r, 0) / bermMax * 127 + 0.5))
  local f = min(t.floor[idx], r)
  local span = r - f
  if span < 1e-4 then return up end
  local dn = max(0, min(128, floor((min(z, r) - f) / span * 128 + 0.5)))
  return up + dn - 128
end
M.encodeZ = encodeZ

-------------------------------------------------------------------------------
-- terrain: layer map, layers, distance field, zones
-------------------------------------------------------------------------------
function P.lcg(seed)
  local s = seed
  return function(n)
    s = (s * 1103515245 + 12345) % 2147483648
    return s % n
  end
end

function P.engineMaterials(tb)
  local list = {}
  local ok, mats = pcall(function() return tb:getMaterials() end)
  if ok and type(mats) == 'table' and #mats > 0 then
    for i, m in ipairs(mats) do list[i - 1] = m end
    return list, #mats
  end
  local cnt = (tb.getMaterialCount and tb:getMaterialCount()) or 0
  for i = 0, cnt - 1 do list[i] = tb:getMaterial(i) end
  return list, cnt
end

function P.mtlName(m)
  local n = m.getInternalName and m:getInternalName() or m.internalName
  return tostring(n or '')
end

function P.mtlGm(m)
  local n = m.getGroundmodelName and m:getGroundmodelName() or m.groundmodelName
  return tostring(n or '')
end

function P.mtlField(m, name)
  local ok, v = pcall(function() return m:getField(name, 0) end)
  if not ok or v == nil then return '' end
  return tostring(v)
end

function P.matchSoft(name, gm)
  return P.materials().softText(name, gm, cfg.softMatch)
end

-- deepnode_materials (pure module; loaded with the others, required directly as fallback)
function P.materials()
  return P.mod('materials') or require('ge/extensions/deepnode/materials')
end

-- Run tab ticks: ground model label -> bool, per level, this game session only (never
-- saved: every session starts from the defaults, community feedback 2026-11-04)
P.ticks = {}
function P.materialTicks()
  local lv = tostring(P.levelName)
  P.ticks[lv] = P.ticks[lv] or {}
  return P.ticks[lv]
end
function P.ticksCopy()
  local o = {}
  for k, v in pairs(P.materialTicks()) do o[k] = v end
  return o
end

-- rows for the Run tab: { label, kind, on, default, layers }; on = current tick
function M.materialRows()
  local src = {}
  for e, L in pairs(layers) do src[e] = { name = L.name, gm = L.gm } end
  local rows = P.materials().rows(src, cfg.softMatch)
  local t = P.materialTicks()
  for _, r in ipairs(rows) do
    if t[r.label] ~= nil then r.on = t[r.label] else r.on = r.default end
  end
  return rows
end

-- tick a ground model; true when it differs from what the running mud was built with
function M.setMaterialTick(label, on)
  local t = P.materialTicks()
  t[label] = on
  return M.materialTicksPending()
end

function M.materialTicksPending()
  local a, t = P.appliedTicks or {}, P.materialTicks()
  for k, v in pairs(t) do if a[k] ~= v then return true end end
  for k, v in pairs(a) do if t[k] ~= v then return true end end
  return false
end

function P.refreshLayerDepths()
  for e = 0, 255 do layerSoft[e] = 0; layerDepth[e] = 0 end
  P.zoneMat = 255
  for e, L in pairs(layers) do
    if L.soft then
      layerSoft[e] = 1
      layerDepth[e] = L.sinkDepth
      if P.zoneMat == 255 or e < P.zoneMat then P.zoneMat = e end
    end
  end
end

-- The .ter file: u8 version, u32 size, u16 heights[size^2], u8 layers[size^2], then
-- (version 7+) u32 count + count * (u8 len, name). Only the header and the layer names are
-- read here; the layer rows of the region are read by P.readTerRows. One Lua string per
-- row: the game's LuaJIT does not allow pointer arithmetic on file buffers.
-- A file handle at byte off (seek, or reading up to it where seek fails), nil on error.
-- Region loads run in a coroutine over several frames (P.updateRegion): yield once this
-- frame's share (region.loadBudgetMs) is used. No-op outside that coroutine (start).
function P.coYield()
  local r = P.reg
  if r and r.co and coroutine.running() == r.co and r.coT:stop() > r.coBudget then coroutine.yield() end
end

function P.fileAt(fn, off)
  local f = io.open(fn, 'rb')
  if not f then return nil end
  local okSeek, pos = pcall(f.seek, f, 'set', off)
  if okSeek and pos == off then return f end
  f:close()
  f = io.open(fn, 'rb')
  if not f then return nil end
  local left = off
  while left > 0 do
    local n = min(left, 4194304)
    local s = f:read(n)
    if not s or #s < n then f:close(); return nil end
    left = left - n
  end
  return f
end

function P.readTerHeader(fn)
  local f = io.open(fn, 'rb')
  if not f then return nil, 'cannot open ' .. tostring(fn) end
  local head = f:read(5)
  if not head or #head < 5 then f:close(); return nil, 'short header' end
  local version = byte(head, 1)
  local S = byte(head, 2) + byte(head, 3) * 256 + byte(head, 4) * 65536 + byte(head, 5) * 16777216
  -- 32768: sink record indices gy * S + gx stay inside int32
  if S < 2 or S > 32768 then f:close(); return nil, 'bad terrain size ' .. S end
  -- A level packed in a zip seeks by decompressing up to the offset (huge_desert, 8192^2:
  -- 534 ms per 100 MB, measured 2026-11-03): every region read cost ~0.7 s in one frame.
  -- Big packed terrains read their regions from the engine instead (P.loadRegion).
  -- (an 8 MB probe: ~40 ms packed, ~0 on disk)
  local probe = min(8388608, 5 + 2 * S * S)
  local t0 = newTimer()
  local okSeek, pos = pcall(f.seek, f, 'set', probe)
  local seekMs = t0:stop()
  f:close()
  if S > 4096 and (not okSeek or pos ~= probe or seekMs > 5) then
    return { version = version, size = S, file = fn, packed = true, seekMs = seekMs }
  end
  local names = nil
  local g = P.fileAt(fn, 5 + 3 * S * S)
  local cs = g and g:read(4)
  if cs and #cs == 4 then
    local cnt = byte(cs, 1) + byte(cs, 2) * 256 + byte(cs, 3) * 65536 + byte(cs, 4) * 16777216
    if cnt > 0 and cnt < 256 then
      names = {}
      for i = 0, cnt - 1 do
        local l = g:read(1)
        if not l then break end
        local len = byte(l)
        names[i] = len > 0 and (g:read(len) or '') or ''
      end
    end
  end
  if g then g:close() end
  return { version = version, size = S, names = names, file = fn }
end

-- layer bytes gx0..gx1 of file rows fr0..fr1 (0-based), one string per row
function P.readTerRows(hdr, fr0, fr1, gx0, gx1)
  local S = hdr.size
  local f = P.fileAt(hdr.file, 5 + 2 * S * S + fr0 * S)
  if not f then return nil, 'cannot reach the layer map' end
  local out, full = {}, gx0 == 0 and gx1 == S - 1
  for r = fr0, fr1 do
    if r % 64 == 0 then P.coYield() end
    local s = f:read(S)
    if not s or #s < S then f:close(); return nil, 'short layer map' end
    out[#out + 1] = full and s or s:sub(gx0 + 1, gx1 + 1)
  end
  f:close()
  return out
end

-- layer rows of the box x0..x1 x y0..y1 in vertex order (out[gy - y0 + 1]) for a file row
-- order: 'direct' (file row = gy) or 'flipped' (file row = S - 1 - gy); real vertices
function P.regionRows(x0, y0, x1, y1, order)
  local S = ter.realSize
  if order == 'flipped' then
    local blk, err = P.readTerRows(P.terHdr, S - 1 - y1, S - 1 - y0, x0, x1)
    if not blk then return nil, err end
    local out, n = {}, #blk
    for i = 1, n do out[i] = blk[n + 1 - i] end
    return out
  end
  return P.readTerRows(P.terHdr, y0, y1, x0, x1)
end

-- Fallback when the .ter file cannot be read or its row order not verified: ask the
-- engine for every vertex of the box once (about 0.3 us per vertex in game: ~5 s for
-- 4096 x 4096, ~0.3 s per km2 on a 1 m grid).
function P.readEngineLayerMap(x0, y0, x1, y1)
  local w = x1 - x0 + 1
  local map = ffi.new('uint8_t[?]', w * (y1 - y0 + 1))
  local tb = ter.tb
  local v = vec3()
  local ox, oy, sq = ter.ox + 0.01, ter.oy + 0.01, ter.realSq
  for gy = y0, y1 do
    P.coYield()
    local base = (gy - y0) * w - x0
    local y = oy + gy * sq
    for gx = x0, x1 do
      v:set(ox + gx * sq, y, 0)
      local e = tonumber(tb:getMaterialIdxWs(v)) or -1
      map[base + gx] = (e >= 0 and e < 255) and e or 255
    end
  end
  return map
end

-- outside the region every vertex is hard ground (255)
local function layerAt(gx, gy)
  if gx < regX0 or gy < regY0 or gx > regX1 or gy > regY1 then return 255 end
  if regK > 1 then gx, gy = floor(gx / regK + 0.5), floor(gy / regK + 0.5) end
  if engineFallback then return engineCache[(gy - rRegY0) * rRegW + gx - rRegX0] end
  return f2e[byte(rows[gy - rRegY0 + 1], gx - rRegX0 + 1)]
end
M.layerAt = layerAt

-- terrain material name at world (x, y) (nil off the terrain): the screen-space overlay picks
-- the track look on hard ground by it (grass, dirt / gravel)
function P.layerNameAt(x, y)
  if not ter then return nil end
  local L = layers[layerAt(floor((x - ter.ox) / ter.sq + 0.5), floor((y - ter.oy) / ter.sq + 0.5))]
  return L and L.name or nil
end

-- Compare the two row orders of the region rows with the engine on random vertices where
-- they disagree. Accept an order only with >= 90 % agreement. disc < 20: the region does
-- not tell (one layer almost everywhere), 'direct' for now and asked again at the next
-- region (P.orientSure).
function P.verifyOrientation(direct, flipped, x0, y0, x1, y1)
  local w, h = x1 - x0 + 1, y1 - y0 + 1
  if w < 3 or h < 3 then return 'direct', 0, 0, 0 end
  local rnd = P.lcg(90210)
  local v = vec3()
  local disc, agreeD, agreeF, tries = 0, 0, 0, 0
  while disc < 300 and tries < 8000 do
    tries = tries + 1
    local i = 1 + rnd(w - 2)
    local j = 1 + rnd(h - 2)
    local d = f2e[byte(direct[j + 1], i + 1)]
    local fl = f2e[byte(flipped[j + 1], i + 1)]
    if d ~= fl then
      disc = disc + 1
      v:set(ter.ox + (x0 + i) * ter.realSq + 0.01, ter.oy + (y0 + j) * ter.realSq + 0.01, 0)
      local e = tonumber(ter.tb:getMaterialIdxWs(v)) or -1
      if e == d then agreeD = agreeD + 1 elseif e == fl then agreeF = agreeF + 1 end
    end
  end
  if disc < 20 then return 'direct', disc, agreeD, agreeF end
  if agreeD / disc >= 0.9 then return 'direct', disc, agreeD, agreeF end
  if agreeF / disc >= 0.9 then return 'flipped', disc, agreeD, agreeF end
  return 'engine', disc, agreeD, agreeF
end
-- Visible decal roads with their edge points { lx, ly, rx, ry, ... } (false x4 = gap),
-- material (lower case) and xy box, read once per start: region shifts carve and cover the
-- roads again, and walking every road edge through the engine each time was the slow part
-- on big maps.
function P.roadEdges()
  if P.roadEdgeList then return P.roadEdgeList end
  local list = {}
  P.roadEdgeList = list
  local names = scenetree.findClassObjects and scenetree.findClassObjects('DecalRoad')
  if type(names) ~= 'table' then return list end
  for _, name in ipairs(names) do
    local road = scenetree.findObject(name)
    local okH, hid = pcall(function() return road and road:isHidden() end)
    if road and okH and not hid then
      local okC, ec = pcall(function() return road:getEdgeCount() end)
      ec = okC and tonumber(ec) or 0
      local e, n = {}, 0
      local bx0, by0, bx1, by1 = huge, huge, -huge, -huge
      for i = 0, ec - 1 do
        local okE, l, r = pcall(function() return road:getLeftEdgePosition(i), road:getRightEdgePosition(i) end)
        if okE and l and r and isFinite(l.x) and isFinite(l.y) and isFinite(r.x) and isFinite(r.y) then
          e[n + 1], e[n + 2], e[n + 3], e[n + 4] = l.x, l.y, r.x, r.y
          bx0, bx1 = min(bx0, l.x, r.x), max(bx1, l.x, r.x)
          by0, by1 = min(by0, l.y, r.y), max(by1, l.y, r.y)
        else
          e[n + 1], e[n + 2], e[n + 3], e[n + 4] = false, false, false, false
        end
        n = n + 4
      end
      local okM, mat = pcall(function() return tostring(road:getField('material', 0) or ''):lower() end)
      list[#list + 1] = { road = road, e = e, mat = okM and mat or '', box = { bx0, by0, bx1, by1 } }
    end
  end
  return list
end

-- Clear the soft mask under decal roads: rasterise every road's edge strip (left/right
-- edge positions, widened by roads.margin) into `d`, the initial soft mask of the
-- distance field over region box c. Returns road count and cleared soft vertices.
function P.carveRoads(d, c)
  local rc = cfg.roads
  if not rc or not rc.enabled then return 0, 0 end
  local sq, invSq, ox, oy = ter.sq, ter.invSq, ter.ox, ter.oy
  local cx0, cy0, cx1, cy1, w = c.x0, c.y0, c.x1, c.y1, c.w
  local margin = max(0, tonumber(rc.margin) or 0)
  -- roads that are mud or sand themselves (mud furrows, tyre tracks, puddles) are part of
  -- the soft ground: skip them as well, else they would clear the mud they decorate
  local skip = {}
  for _, t in ipairs(rc.skipMatch or {}) do skip[#skip + 1] = tostring(t):lower() end
  for _, t in ipairs(cfg.softMatch or {}) do skip[#skip + 1] = tostring(t):lower() end
  local nRoads, nCleared = 0, 0
  local function inTri(px, py, x1, y1, x2, y2, x3, y3)
    local d1 = (px - x2) * (y1 - y2) - (x1 - x2) * (py - y2)
    local d2 = (px - x3) * (y2 - y3) - (x2 - x3) * (py - y3)
    local d3 = (px - x1) * (y3 - y1) - (x3 - x1) * (py - y1)
    local neg = d1 < 0 or d2 < 0 or d3 < 0
    local pos = d1 > 0 or d2 > 0 or d3 > 0
    return not (neg and pos)
  end
  local function fillQuad(lx0, ly0, rx0, ry0, lx1, ly1, rx1, ry1)
    local minx = min(lx0, rx0, lx1, rx1)
    local maxx = max(lx0, rx0, lx1, rx1)
    local miny = min(ly0, ry0, ly1, ry1)
    local maxy = max(ly0, ry0, ly1, ry1)
    local gx0 = max(cx0, floor((minx - ox) * invSq))
    local gx1 = min(cx1, ceil((maxx - ox) * invSq))
    local gy0 = max(cy0, floor((miny - oy) * invSq))
    local gy1 = min(cy1, ceil((maxy - oy) * invSq))
    for gy = gy0, gy1 do
      local py = oy + gy * sq
      local base = (gy - cy0) * w - cx0
      for gx = gx0, gx1 do
        local i = base + gx
        if d[i] ~= 0 then
          local px = ox + gx * sq
          if inTri(px, py, lx0, ly0, rx0, ry0, lx1, ly1) or inTri(px, py, rx0, ry0, rx1, ry1, lx1, ly1) then
            d[i] = 0
            nCleared = nCleared + 1
          end
        end
      end
    end
  end
  local bx0, by0 = ox + cx0 * sq - margin - 1, oy + cy0 * sq - margin - 1
  local bx1, by1 = ox + cx1 * sq + margin + 1, oy + cy1 * sq + margin + 1
  for ri, r in ipairs(P.roadEdges()) do
    if ri % 32 == 0 then P.coYield() end
    local use = true
    for _, t in ipairs(skip) do
      if t ~= '' and r.mat:find(t, 1, true) then use = false; break end
    end
    local b = r.box
    if use and #r.e >= 8 and b[3] >= bx0 and b[1] <= bx1 and b[4] >= by0 and b[2] <= by1 then
      nRoads = nRoads + 1
      local e = r.e
      local pl = nil
      for i = 1, #e - 3, 4 do
        local cur = nil
        if e[i] then
          local lx, ly, rx, ry = e[i], e[i + 1], e[i + 2], e[i + 3]
          local dx, dy = lx - rx, ly - ry
          local len = sqrt(dx * dx + dy * dy)
          local k = len > 1e-6 and margin / len or 0
          cur = { lx + dx * k, ly + dy * k, rx - dx * k, ry - dy * k }
        end
        if cur and pl then
          fillQuad(pl[1], pl[2], pl[3], pl[4], cur[1], cur[2], cur[3], cur[4])
        end
        pl = cur
      end
    end
  end
  return nRoads, nCleared
end

-- Two-pass 3-4 chamfer distance transform over the soft mask of region box c (3 = one
-- vertex straight, 4 = one vertex diagonal), capped at distCap. The chamfer contours are
-- nearly round, so the mud border does not follow the square steps of the grid.
-- A vertex with any non-soft 8-neighbour has a distance <= 4 (TOUCH). Vertices on the box
-- edge count as touching (map edge, or region edge with hard ground outside): the mud
-- feathers out towards the region border as towards any hard ground.
local TOUCH = 4
function P.buildDistanceField(c)
  local w, h = c.w, c.y1 - c.y0 + 1
  local cap = distCap
  local d = ffi.new('uint8_t[?]', w * h)
  -- virtual column / row -> real one (nearest real vertex); the same on a K = 1 grid
  local K = c.K
  local ri = ffi.new('int32_t[?]', w)
  for i = 0, w - 1 do ri[i] = floor((c.x0 + i) / K + 0.5) - c.rx0 end
  for j = 0, h - 1 do
    if j % 64 == 0 then P.coYield() end
    local base = j * w
    local rj = floor((c.y0 + j) / K + 0.5) - c.ry0
    if c.fallback then
      local ec, rb = c.cache, rj * c.rw
      for i = 0, w - 1 do
        d[base + i] = (layerSoft[ec[rb + ri[i]]] ~= 0) and cap or 0
      end
    elseif K == 1 then
      local row = c.rows[rj + 1]
      for i = 0, w - 1 do
        d[base + i] = (layerSoft[f2e[byte(row, i + 1)]] ~= 0) and cap or 0
      end
    else
      local row = c.rows[rj + 1]
      for i = 0, w - 1 do
        d[base + i] = (layerSoft[f2e[byte(row, ri[i] + 1)]] ~= 0) and cap or 0
      end
    end
  end
  P.stats.roads, P.stats.roadVerts = P.carveRoads(d, c)
  for j = 0, h - 1 do
    if j % 64 == 0 then P.coYield() end
    local base = j * w
    for i0 = 0, w - 1 do
      local i = base + i0
      local m = d[i]
      if m ~= 0 then
        if i0 == 0 or j == 0 or i0 == w - 1 or j == h - 1 then
          m = 3
        else
          local a = d[i - 1] + 3; if a < m then m = a end
          a = d[i - w - 1] + 4; if a < m then m = a end
          a = d[i - w] + 3; if a < m then m = a end
          a = d[i - w + 1] + 4; if a < m then m = a end
        end
        d[i] = m
      end
    end
  end
  for j = h - 2, 1, -1 do
    if j % 64 == 0 then P.coYield() end
    local base = j * w
    for i0 = w - 2, 1, -1 do
      local i = base + i0
      local m = d[i]
      if m > 3 then
        local a = d[i + 1] + 3; if a < m then m = a end
        a = d[i + w + 1] + 4; if a < m then m = a end
        a = d[i + w] + 3; if a < m then m = a end
        a = d[i + w - 1] + 4; if a < m then m = a end
        d[i] = m
      end
    end
  end
  return d
end

local function distAt(gx, gy)
  if gx < regX0 or gy < regY0 or gx > regX1 or gy > regY1 then return 0 end
  return dist[(gy - regY0) * regW + gx - regX0]
end
M.distAt = distAt

function P.rebuildZoneBox()
  if #zones == 0 then zoneBox = nil; return end
  local b = { huge, huge, -huge, -huge }
  for _, z in ipairs(zones) do
    local r = (z.kind == 'rect') and sqrt(z.hx * z.hx + z.hy * z.hy) or z.r
    r = r + P.memberPad
    b[1] = min(b[1], z.x - r); b[2] = min(b[2], z.y - r)
    b[3] = max(b[3], z.x + r); b[4] = max(b[4], z.y + r)
    if z.kind == 'rect' then
      local a = math.rad(z.rot or 0)
      z.cos, z.sin = math.cos(a), math.sin(a)
    end
  end
  zoneBox = b
end

-- Zone depth at a world point and whether the point is inside the zone (plus a
-- pad of 1.5 squares so the zone border gets depth-0 vertices for the edge blend).
local function zoneSample(x, y)
  local best, member = 0, false
  for i = 1, #zones do
    local z = zones[i]
    local e
    local dx, dy = x - z.x, y - z.y
    if z.kind == 'rect' then
      local lx = abs(dx * z.cos + dy * z.sin) - z.hx
      local ly = abs(-dx * z.sin + dy * z.cos) - z.hy
      local ox, oy = max(lx, 0), max(ly, 0)
      e = sqrt(ox * ox + oy * oy) + min(max(lx, ly), 0)
    else
      e = sqrt(dx * dx + dy * dy) - z.r
    end
    if e <= P.memberPad then member = true end
    if e < 0 then
      local f = min(1, -e / max(z.feather or 1, 1e-3))
      f = f * f * (3 - 2 * f)
      local d = (z.depth or 0.3) * f
      if d > best then best = d end
    end
  end
  return best, member
end

-- mud depth and membership of a terrain vertex
local function depthAt(gx, gy)
  -- outside the region: hard ground, zones included
  if gx < regX0 or gy < regY0 or gx > regX1 or gy > regY1 then return 0, false end
  local dd = dist[(gy - regY0) * regW + gx - regX0]
  local d, member = 0, dd >= 1
  if dd > TOUCH then
    local f = (dd - TOUCH) / (3 * featherVerts)
    if f > 1 then f = 1 end
    d = layerDepth[layerAt(gx, gy)] * f * f * (3 - 2 * f) -- smoothstep: no crease at either end
  end
  if zoneBox then
    local x, y = ter.ox + gx * ter.sq, ter.oy + gy * ter.sq
    if x >= zoneBox[1] and x <= zoneBox[3] and y >= zoneBox[2] and y <= zoneBox[4] then
      local zd, zm = zoneSample(x, y)
      if zm then member = true end
      if zd > d then d = zd end
    end
  end
  return d, member
end
M.depthAt = depthAt

-- rest (undeformed mud surface), floor (hard ground), depth, member  -- world z
local function vertexInfo(gx, gy)
  local S = ter.size
  if gx < 0 then gx = 0 elseif gx > S - 1 then gx = S - 1 end
  if gy < 0 then gy = 0 elseif gy > S - 1 then gy = S - 1 end
  local d, member = depthAt(gx, gy)
  local cur = gridZ(gx, gy)
  -- heavy rut floor: the terrain is above the full sink by the vertex's lift
  if P.liftOn and d > 0 then cur = cur - P.liftOf(gx, gy) end
  if not member then return cur, cur, 0, false end
  if d <= 0 then return cur - edgeDip, cur, 0, true end
  local po = preV and preV[gy * S + gx] or 0
  if sinkApplied then
    local sf = P.shortfall[gy * S + gx]
    if sf then return cur + d - sf + po, cur, d, true end
  end
  return cur + d + po, cur, d, true
end
M.vertexInfo = vertexInfo

local function squareMaterial(gx, gy)
  local e = layerAt(gx, gy)
  if layerSoft[e] ~= 0 then return e end
  e = layerAt(gx + 1, gy); if layerSoft[e] ~= 0 then return e end
  e = layerAt(gx, gy + 1); if layerSoft[e] ~= 0 then return e end
  e = layerAt(gx + 1, gy + 1); if layerSoft[e] ~= 0 then return e end
  return P.zoneMat
end

-------------------------------------------------------------------------------
-- decal roads and groundcover over the mud
-------------------------------------------------------------------------------
-- Decal roads lie on the terrain, which is lowered under the mud: drawn normally they
-- vanish under the mud surface. With overObjects a decal road is projected down onto
-- static meshes instead, so it shows on the mud mesh (checked in game: a dirt track
-- hidden under the mud shows on it; its edge points stay on the terrain).
-- Every visible road with a point on soft ground (left, centre or right of any edge) is
-- switched once the mud sectors under it are built (a frame earlier, so the mesh is in
-- the scene), a few per frame; far roads wait until the camera or a vehicle comes near.
-- Some roads cannot take overObjects: the engine then throws vertices to +-16000 m and
-- logs "packed position exceeded ... (id=N)" for the road's material batch. Measured on
-- Johnson Valley: it happens with the mod stopped too and a mesh under the whole road
-- does not help, so it cannot be predicted. The log is read once a second; a road
-- named there is put back and remembered per level (settings/deepnode/levels/
-- <level>.roads.json, by persistentId), so the next start skips it.
-- The old values are restored on stop.
P.roadsChanged = {}
P.roadsPending = {}
P.roadsById = {}
P.roadsBad = {}
P.roadLog = { pos = nil, acc = 0 }

-- Soft ground at a world point: a soft layer at the nearest vertex (before the road
-- carve: roads that keep their strip free of mud still cross the mud area) or a zone.
function P.softAtWorld(x, y)
  local gx, gy = floor((x - ter.ox) * ter.invSq + 0.5), floor((y - ter.oy) * ter.invSq + 0.5)
  if layerSoft[layerAt(gx, gy)] ~= 0 then return true end
  if zoneBox and x >= zoneBox[1] and x <= zoneBox[3] and y >= zoneBox[2] and y <= zoneBox[4] then
    local zd = zoneSample(x, y)
    if zd > 0 then return true end
  end
  return false
end

-- a decal road over this point is hidden (roads.hideOnMud): soft ground of a hideKinds kind
-- (zones are mud)
function P.roadHideAt(x, y)
  if not P.softAtWorld(x, y) then return false end
  local hk = cfg.roads.hideKinds
  if not hk then return true end
  local gx, gy = floor((x - ter.ox) * ter.invSq + 0.5), floor((y - ter.oy) * ter.invSq + 0.5)
  local L = layers[layerAt(gx, gy)]
  local kind = (L and L.soft and L.kind) or 'mud'
  for _, k in ipairs(hk) do if k == kind then return true end end
  return false
end

-- terrain square (gx,gy) carries mud: all four corners belong to the mud and one is deep
function P.squarePatched(gx, gy)
  local S = ter.size
  if gx < 0 or gy < 0 or gx >= S - 1 or gy >= S - 1 then return false end
  local deep = false
  for k = 0, 3 do
    local d, member = depthAt(gx + k % 2, gy + floor(k / 2))
    if not member then return false end
    if d > 0 then deep = true end
  end
  return deep
end

-- note the sector of (x,y) in keys when mud is drawn there
function P.noteMudSector(x, y, keys)
  local gx, gy = floor((x - ter.ox) * ter.invSq), floor((y - ter.oy) * ter.invSq)
  if P.squarePatched(gx, gy) then keys[P.sectorKeyOfTile(floor(gx / TS), floor(gy / TS))] = true end
end

-- 'overlay' (decals drawn into the mud meshes, deepnode_decals), 'drape' (engine decals
-- switched to overObjects and draped by a collision reload) or 'off'
function P.roadMode()
  local r = cfg.roads
  -- 'vanilla': the level's own decal roads untouched (not hidden, no copies, any map size)
  if r and r.enabled ~= false and r.mode == 'vanilla' then return 'vanilla' end
  if not r or r.enabled == false then return 'off' end
  if r.mode == 'drape' then return r.overObjects ~= false and 'drape' or 'off' end
  if r.mode == 'off' then return 'off' end
  if r.mode == 'overlay' then return 'overlay' end
  if r.mode == 'shader' then return 'shader' end
  -- 'copy' (default): the engine's decals stay, copies in the mud meshes (deepnode_roadCopy)
  return 'copy'
end

function P.roadsCachePath() return '/settings/deepnode/levels/' .. tostring(P.levelName) .. '.roads.json' end

function P.loadBadRoads()
  P.roadsBad = {}
  local data = jsonReadFile and jsonReadFile(P.roadsCachePath())
  if type(data) == 'table' and type(data.bad) == 'table' then
    for _, pid in ipairs(data.bad) do P.roadsBad[tostring(pid)] = true end
  end
end

function P.saveBadRoads()
  local list = {}
  for pid in pairs(P.roadsBad) do list[#list + 1] = pid end
  table.sort(list)
  if jsonWriteFile then jsonWriteFile(P.roadsCachePath(), { bad = list }, true) end
end

-- terrain squares under any decal road (all of them, not only those on soft ground): the
-- screen-space overlay leaves no grass / dirt tracks there (a road over grass terrain).
-- Each road quad marks its bounding box of squares (a little wide on diagonal roads).
-- Built lazily per chunk of RM_CHUNK x RM_CHUNK squares at the first lookup there (the
-- overlay asks under the wheels only), from an index of road quads per chunk made once at
-- start: the whole-map mask cost 14 ms per 1 km2 of roads on gridmap_v2 (162k squares) and
-- would not fit a big map. At most RM_MAX chunks are kept.
local RM_CHUNK, RM_MAX = 64, 512
P.roadMask = {}      -- chunk key -> { [square in chunk] = true }
P.roadMaskN = 0
P.roadQuads = nil    -- chunk key -> { e1, i1, e2, i2, ... }: road edge list and quad start

-- square box of the road quad starting at e[i] (nil when too big: a broken road edge)
function P.roadQuadBox(e, i)
  local inv, ox, oy = ter.invSq, ter.ox, ter.oy
  local x0 = min(e[i], e[i + 2], e[i + 4], e[i + 6])
  local x1 = max(e[i], e[i + 2], e[i + 4], e[i + 6])
  local y0 = min(e[i + 1], e[i + 3], e[i + 5], e[i + 7])
  local y1 = max(e[i + 1], e[i + 3], e[i + 5], e[i + 7])
  local gx0, gx1 = floor((x0 - ox) * inv), floor((x1 - ox) * inv)
  local gy0, gy1 = floor((y0 - oy) * inv), floor((y1 - oy) * inv)
  if (gx1 - gx0) * (gy1 - gy0) >= 4096 then return nil end
  return gx0, gy0, gx1, gy1
end

-- index every visible decal road's quads by chunk (deepnode_overlay at start); returns roads, ms
function P.buildRoadMask()
  P.roadMask, P.roadMaskN, P.roadMaskOn = {}, 0, true
  P.roadQuads = nil
  if not ter then return 0, 0 end
  local t0 = newTimer()
  local idx = {}
  local n = 0
  for _, r in ipairs(P.roadEdges()) do
    local okH, hid = pcall(function() return r.road:isHidden() end)
    if okH and not hid then
      n = n + 1
      local e = r.e
      for i = 1, #e - 7, 4 do
        if e[i] and e[i + 4] then
          local gx0, gy0, gx1, gy1 = P.roadQuadBox(e, i)
          if gx0 then
            for cy = floor(gy0 / RM_CHUNK), floor(gy1 / RM_CHUNK) do
              for cx = floor(gx0 / RM_CHUNK), floor(gx1 / RM_CHUNK) do
                local ck = cy * KEY + cx
                local l = idx[ck]
                if not l then l = {}; idx[ck] = l end
                l[#l + 1] = e
                l[#l + 1] = i
              end
            end
          end
        end
      end
    end
  end
  P.roadQuads = idx
  return n, t0:stop()
end

function P.roadMaskChunk(ck, cx, cy)
  if P.roadMaskN >= RM_MAX then P.roadMask, P.roadMaskN = {}, 0 end
  local m = {}
  local l = P.roadQuads[ck]
  if l then
    local ax, ay = cx * RM_CHUNK, cy * RM_CHUNK
    for k = 1, #l, 2 do
      local gx0, gy0, gx1, gy1 = P.roadQuadBox(l[k], l[k + 1])
      if gx0 then
        for gy = max(ay, gy0), min(ay + RM_CHUNK - 1, gy1) do
          local base = (gy - ay) * RM_CHUNK - ax
          for gx = max(ax, gx0), min(ax + RM_CHUNK - 1, gx1) do m[base + gx] = true end
        end
      end
    end
  end
  P.roadMask[ck] = m
  P.roadMaskN = P.roadMaskN + 1
  return m
end

function P.onRoadAt(x, y)
  if not ter or not P.roadQuads then return false end
  local gx, gy = floor((x - ter.ox) * ter.invSq), floor((y - ter.oy) * ter.invSq)
  local cx, cy = floor(gx / RM_CHUNK), floor(gy / RM_CHUNK)
  local ck = cy * KEY + cx
  local m = P.roadMask[ck] or P.roadMaskChunk(ck, cx, cy)
  return m[(gy - cy * RM_CHUNK) * RM_CHUNK + gx - cx * RM_CHUNK] == true
end

function P.collectMudRoads()
  P.roadsChanged, P.roadsPending, P.roadsById = {}, {}, {}
  P.stats.roadsOver, P.stats.roadsPending, P.stats.roadsBad = 0, 0, 0
  P.loadBadRoads()
  local names = scenetree.findClassObjects and scenetree.findClassObjects('DecalRoad')
  if type(names) ~= 'table' then return end
  local t0 = newTimer()
  local skip = cfg.roads.overSkipMatch or { 'invisible' }
  local seen, known = 0, 0
  for _, name in ipairs(names) do
    local road = scenetree.findObject(name)
    if road then
      local okH, hid = pcall(function() return road:isHidden() end)
      local okO, over = pcall(function() return tostring(road:getField('overObjects', 0)) end)
      local okM, mat = pcall(function() return tostring(road:getField('material', 0) or ''):lower() end)
      local okP, pid = pcall(function() return tostring(road:getField('persistentId', 0) or '') end)
      local use = not (okH and hid) and okO and over ~= '1' and okM
      if use then
        for _, t in ipairs(skip) do
          if t ~= '' and mat:find(tostring(t):lower(), 1, true) then use = false; break end
        end
      end
      if use and okP and pid ~= '' and P.roadsBad[pid] then use = false; known = known + 1 end
      if use then
        seen = seen + 1
        local okC, ec = pcall(function() return road:getEdgeCount() end)
        ec = okC and tonumber(ec) or 0
        local keys = {}
        local soft = false
        local edges = {}
        for i = 0, ec - 1 do
          local okE, l, r = pcall(function() return road:getLeftEdgePosition(i), road:getRightEdgePosition(i) end)
          if okE and l and r and isFinite(l.x) and isFinite(l.y) and isFinite(r.x) and isFinite(r.y) then
            local mx, my = (l.x + r.x) * 0.5, (l.y + r.y) * 0.5
            local ne = #edges
            edges[ne + 1], edges[ne + 2], edges[ne + 3], edges[ne + 4] = l.x, l.y, r.x, r.y
            if not soft and (P.softAtWorld(l.x, l.y) or P.softAtWorld(r.x, r.y) or P.softAtWorld(mx, my)) then
              soft = true
            end
            P.noteMudSector(l.x, l.y, keys)
            P.noteMudSector(r.x, r.y, keys)
            P.noteMudSector(mx, my, keys)
          end
        end
        if soft then
          local list = {}
          for k in pairs(keys) do list[#list + 1] = k end
          P.roadsPending[#P.roadsPending + 1] = { id = road:getId(), old = over, keys = list, pid = okP and pid or '',
            edges = edges }
        end
      end
    end
  end
  P.stats.roadsPending = #P.roadsPending
  P.stats.roadsBad = known
  log('I', logTag, sfmt('decal roads on soft ground: %d of %d to draw over the mud (%d skipped as known bad, %.0f ms)',
    #P.roadsPending, seen + known, known, t0:stop()))
end

-- Before the sector update of the frame: a sector reported built was built in an
-- earlier frame, so its mesh is in the scene. Up to roads.perFrame roads, 1 ms at most.
function P.updateRoads()
  local list = P.roadsPending
  if #list == 0 then return end
  local fm = P.mod('farMesh')
  if not fm or not fm.isLoaded then return end
  local t0 = newTimer()
  local per = cfg.roads.perFrame or 4
  local done = 0
  local k = 1
  while k <= #list do
    local e = list[k]
    local ready = true
    for _, sk in ipairs(e.keys) do
      if not fm.isLoaded(sk) then ready = false; break end
    end
    if ready then
      local road = scenetree.findObjectById and scenetree.findObjectById(e.id)
      if road then
        local ok = pcall(function()
          road:setField('overObjects', 0, '1')
          road:postApply()
          if road.regenerate then road:regenerate() end
        end)
        if ok then
          P.roadsChanged[#P.roadsChanged + 1] = e
          P.roadsById[e.id] = e
          P.stats.roadsOver = (P.stats.roadsOver or 0) + 1
          P.roadLog.watch = 5 -- s of log watching after the last switch
        end
      end
      list[k] = list[#list]
      list[#list] = nil
      done = done + 1
      if done >= per or t0:stop() > 1 then break end
    else
      k = k + 1
    end
  end
  P.stats.roadsPending = #list
end

function P.revertRoad(e)
  local road = scenetree.findObjectById and scenetree.findObjectById(e.id)
  if road then
    pcall(function()
      road:setField('overObjects', 0, e.old ~= '' and e.old or '0')
      road:postApply()
      if road.regenerate then road:regenerate() end
    end)
  end
end

-- new lines of beamng.log since the last call (nil when the log cannot be read)
function P.readNewLog()
  local f = io.open('beamng.log', 'r')
  if not f then return nil end
  local size = f:seek('end')
  local pos = P.roadLog.pos
  if not pos or size < pos then pos = size end -- first call, or the log was rotated
  local text = ''
  if size > pos then
    f:seek('set', pos)
    text = f:read(min(size - pos, 4194304)) or ''
  end
  f:close()
  P.roadLog.pos = size
  return text
end

-- Once a second while roads were switched in the last seconds: put back every switched
-- road the engine reports with thrown vertices. Putting one back rebuilds its batch,
-- which then reports the next one, so this settles over a few seconds.
function P.watchRoadErrors(dt)
  local L = P.roadLog
  if not L.pos then P.readNewLog() end -- start at the end of the log
  if (L.watch or 0) <= 0 then return end
  L.acc = L.acc + dt
  if L.acc < 1 then return end
  L.watch = L.watch - L.acc
  L.acc = 0
  local text = P.readNewLog()
  if not text or text == '' then return end
  local reverted = 0
  for id in text:gmatch('packed position exceeded[^\n]-%(id=(%d+)%)') do
    local e = P.roadsById[tonumber(id)]
    if e and not e.reverted then
      e.reverted = true
      P.revertRoad(e)
      if e.pid ~= '' then P.roadsBad[e.pid] = true end
      P.stats.roadsOver = max(0, (P.stats.roadsOver or 0) - 1)
      P.stats.roadsBad = (P.stats.roadsBad or 0) + 1
      reverted = reverted + 1
    end
  end
  if reverted > 0 then
    L.watch = 5
    P.saveBadRoads()
    log('I', logTag, sfmt('decal roads: %d road(s) cannot be drawn over objects (engine error), put back', reverted))
  end
end

function P.restoreRoads()
  for _, e in ipairs(P.roadsChanged or {}) do
    if not e.reverted then P.revertRoad(e) end
  end
  P.roadsChanged, P.roadsPending, P.roadsById = {}, {}, {}
  P.roadLog.watch = 0
end

-- Draping (roads.drape). overObjects lays a decal road by a physics ray cast onto
-- collision meshes (shipped editor/heroRoadEditor/groupMgr.lua:474-476: build the mesh,
-- reload collision, then lay the decals). ProceduralMesh builds its collision in
-- createMesh, but the physics world only takes it on be:reloadCollision(), and the mud
-- meshes must never be in it (vehicles sink through them). Measured on gridmap_v2: with
-- the mud meshes out of the physics world the roads fall through to the lowered terrain
-- and are hidden under the mud; after a reload they drape onto the mud and stay there
-- when the mud is taken out of the physics world again (hidden objects are left out of
-- a reload). So, once at start, with physics paused:
--   1. proxy meshes at the undisturbed mud height under every road square (one object
--      per sector), mud meshes hidden;  2. reload collision;  3. switch + regenerate the
--   roads;  4. delete the proxies, reload again (mud still hidden);  5. show the mud.
-- One reload costs ~370 ms on gridmap_v2 (it rebuilds the whole level), so this is not
-- done while driving. A decal stays where it was laid: ruts dug later under a road are
-- covered by it until the next drape. live = true (GUI "Redrape roads") keeps the visible
-- mud meshes in the first reload and builds proxies only for sectors that are not
-- loaded, so the roads follow the ruts near the camera.
-- Caution: any other be:reloadCollision() while the mod runs (some flowgraph missions,
-- dynamic props) puts the visible mud meshes into the physics world.
function P.roadSquares(e, set)
  local ed = e.edges
  if not ed then return end
  local inv, ox, oy, S = ter.invSq, ter.ox, ter.oy, ter.size
  for i = 1, #ed - 7, 4 do
    local x0 = min(ed[i], ed[i + 2], ed[i + 4], ed[i + 6])
    local x1 = max(ed[i], ed[i + 2], ed[i + 4], ed[i + 6])
    local y0 = min(ed[i + 1], ed[i + 3], ed[i + 5], ed[i + 7])
    local y1 = max(ed[i + 1], ed[i + 3], ed[i + 5], ed[i + 7])
    local gx0, gx1 = max(0, floor((x0 - ox) * inv) - 1), min(S - 2, floor((x1 - ox) * inv) + 1)
    local gy0, gy1 = max(0, floor((y0 - oy) * inv) - 1), min(S - 2, floor((y1 - oy) * inv) + 1)
    for gy = gy0, gy1 do
      for gx = gx0, gx1 do
        local k = gy * S + gx
        if set[k] == nil then set[k] = P.squarePatched(gx, gy) end
      end
    end
  end
end

-- one ProceduralMesh per sector over the given squares (flat grid at the rest height)
function P.buildDrapeProxies(bySector, objs)
  local S = ter.size
  local up, uv0 = { { x = 0, y = 0, z = 1 } }, { { u = 0, v = 0 } }
  for _, list in pairs(bySector) do
    local verts, faces, idx = {}, {}, {}
    local function vert(gx, gy)
      local k = gy * S + gx
      local i = idx[k]
      if not i then
        local rest = vertexInfo(gx, gy)
        verts[#verts + 1] = { x = ter.ox + gx * ter.sq, y = ter.oy + gy * ter.sq, z = rest }
        i = #verts - 1
        idx[k] = i
      end
      return i
    end
    local function face(i) faces[#faces + 1] = { v = i, n = 0, u = 0 } end
    for _, k in ipairs(list) do
      local gx, gy = k % S, floor(k / S)
      local a, b, c, d = vert(gx, gy), vert(gx + 1, gy), vert(gx, gy + 1), vert(gx + 1, gy + 1)
      -- clockwise seen from above (see tileMesh)
      face(a); face(c); face(d)
      face(a); face(d); face(b)
    end
    local o = createObject('ProceduralMesh')
    if o then
      o.canSave = false
      o:registerObject('')
      objs[#objs + 1] = o
      o:createMesh({ { { verts = verts, normals = up, uvs = uv0, faces = faces, material = P.FALLBACK_MAT } } })
    end
  end
  return objs
end

function P.mudObjects()
  local out = {}
  for _, n in ipairs(scenetree.findClassObjects('SimGroup') or {}) do
    if n:find('^deepnode_objects_') then
      local g = scenetree.findObject(n)
      for i = 0, (g and g:getCount() or 0) - 1 do
        local o = g:getObject(i)
        if o and not o:isHidden() then out[#out + 1] = o end
      end
    end
  end
  return out
end

-- Steps, physics paused from the first to the last:
--   build   proxies created (P.drapeRoads, this frame);
--   lay     roads.drapeWait s later: reload collision and check that sample ray casts
--           hit the proxies. Measured on gridmap_v2: a ProceduralMesh's collision is not
--           ready in the frame of createMesh (a reload then misses it), it is 1 s later.
--           Not ready yet: wait again (at most roads.drapeTries reloads). Ready: switch +
--           regenerate the roads;
--   settle  roads.drapeFrames frames later (the decal geometry is built over frames
--           after regenerate() returns: on gridmap_v2, removing the proxies after 0 or
--           3 frames left most roads on the terrain, 30 frames laid them all): proxies
--           deleted, mud meshes out of the physics world,
--           physics back on (P.finishDrape).
-- The mud meshes stay visible all along (in the physics world only while physics is
-- paused): at start they lie at the proxies' height; on a redrape they carry the ruts.
P.drape = nil
function P.drapeRoads(live)
  if P.drape or not running or not be or not be.reloadCollision then return 0 end
  local list = {}
  for _, e in ipairs(P.roadsPending) do list[#list + 1] = e end
  if live then for _, e in ipairs(P.roadsChanged) do if not e.reverted then list[#list + 1] = e end end end
  if #list == 0 then return 0 end
  local t0 = newTimer()
  local set = {}
  for _, e in ipairs(list) do P.roadSquares(e, set) end
  local fm = P.mod('farMesh')
  local S = ter.size
  local bySector, nsq, samples = {}, 0, {}
  for k, on in pairs(set) do
    if on then
      local gx, gy = k % S, floor(k / S)
      local sk = P.sectorKeyOfTile(floor(gx / TS), floor(gy / TS))
      if not (live and fm and fm.isLoaded(sk)) then
        local l = bySector[sk]
        if not l then l = {}; bySector[sk] = l end
        l[#l + 1] = k
        nsq = nsq + 1
        -- readiness sample: the deepest square of each proxy
        local _, _, dep = vertexInfo(gx, gy)
        local sm = samples[sk]
        if not sm or dep > sm[2] then samples[sk] = { k, dep } end
      end
    end
  end
  local okR, wasRunning = pcall(function() return be:getPhysicsRunning() end)
  if not okR then wasRunning = true end
  be:setPhysicsRunning(false)
  local sl = {}
  for _, sm in pairs(samples) do if sm[2] > 0.05 then sl[#sl + 1] = sm[1] end end
  local d = { live = live, list = list, proxies = {}, samples = sl, wasRunning = wasRunning,
    step = 'build', wait = cfg.roads.drapeWait or 0.5, tries = 0, n = 0, nsq = nsq, tm = { reload = 0 } }
  P.drape = d
  local ok, err = pcall(P.buildDrapeProxies, bySector, d.proxies)
  d.tm.build = t0:stop()
  if not ok then
    P.finishDrape(true)
    error(err, 0)
  end
  return #list
end

-- share of the sample squares (the deepest of each proxy object, 32 at most) where a ray
-- cast down stops above the lowered terrain, i.e. on the proxy (or on a static object)
function P.drapeReady(d)
  local cast = P.origCast or castRayStatic
  if not cast or #d.samples == 0 then return 1 end
  local S = ter.size
  local step = max(1, floor(#d.samples / 32))
  local hit, n = 0, 0
  for i = 1, #d.samples, step do
    local k = d.samples[i]
    local gx, gy = k % S, floor(k / S)
    -- just inside the square from its corner vertex: heights there are the vertex's
    -- (at the square centre a slope made false misses)
    local x, y = ter.ox + (gx + 0.02) * ter.sq, ter.oy + (gy + 0.02) * ter.sq
    local rest, fl, dep = vertexInfo(gx, gy)
    local dist = cast(vec3(x, y, rest + 2), vec3(0, 0, -1), 4)
    n = n + 1
    if dist and rest + 2 - dist > fl + 0.5 * dep then hit = hit + 1 end
  end
  return n > 0 and hit / n or 1
end

function P.layDrapedRoads(d)
  local t0 = newTimer()
  for _, e in ipairs(d.list) do
    local road = scenetree.findObjectById and scenetree.findObjectById(e.id)
    if road and pcall(function()
      road:setField('overObjects', 0, '1')
      road:postApply()
      if road.regenerate then road:regenerate() end
    end) then
      d.n = d.n + 1
      if not P.roadsById[e.id] then
        P.roadsChanged[#P.roadsChanged + 1] = e
        P.roadsById[e.id] = e
        P.stats.roadsOver = (P.stats.roadsOver or 0) + 1
      end
    end
  end
  P.roadsPending = {}
  P.stats.roadsPending = 0
  d.tm.roads = t0:stop()
end

function P.updateDrape(dtReal)
  local d = P.drape
  if not d then return end
  if d.step == 'build' then
    d.wait = d.wait - (dtReal or 0)
    if d.wait > 0 then return end
    local t0 = newTimer()
    be:reloadCollision()
    d.tm.reload = d.tm.reload + t0:stop()
    d.tries = d.tries + 1
    d.ready = P.drapeReady(d)
    if d.ready < 0.95 and d.tries < (cfg.roads.drapeTries or 3) then
      d.wait = cfg.roads.drapeWait or 0.5
      return
    end
    P.layDrapedRoads(d)
    d.step, d.frames = 'settle', cfg.roads.drapeFrames or 3
  elseif d.step == 'settle' then
    d.frames = d.frames - 1
    if d.frames <= 0 then P.finishDrape(true) end
  end
end

-- objectsAlive = false: the level is gone, only physics is switched back on
function P.finishDrape(objectsAlive)
  local d = P.drape
  if not d then return end
  P.drape = nil
  local t0 = newTimer()
  if objectsAlive ~= false then
    for _, o in ipairs(d.proxies) do pcall(function() o:delete() end) end
    local mud = P.mudObjects()
    for _, o in ipairs(mud) do o:setHidden(true) end
    pcall(function() be:reloadCollision() end)
    for _, o in ipairs(mud) do o:setHidden(false) end
  end
  pcall(function() be:setPhysicsRunning(d.wasRunning and true or false) end)
  local tm = d.tm
  tm.cleanup = t0:stop()
  P.roadLog.watch = 5
  P.stats.drapeMs = (tm.build or 0) + tm.reload + (tm.roads or 0) + tm.cleanup
  P.stats.drape = { roads = d.n, ready = d.ready or 0, tries = d.tries, ms = P.stats.drapeMs, samples = #d.samples,
    live = d.live or false }
  log('I', logTag, sfmt('decal roads draped: %d of %d roads over %d proxy squares (%d objects)%s, proxies hit %.0f%% after %d reload(s); build %.0f ms, reloads %.0f + %.0f ms, roads %.0f ms',
    d.n, #d.list, d.nsq, #d.proxies, d.live and ', live meshes near the camera' or '', (d.ready or 0) * 100, d.tries,
    tm.build or 0, tm.reload, tm.cleanup, tm.roads or 0))
end

-- Decal roads off (roads.mode 'off', GUI "Experimental decal road" unticked): no decal road
-- shows on the mud or sand, as before terrain-first drawing. Heavy physics leaves undug
-- mud to the terrain, which draws the level's decal roads on it; covering them with the
-- mesh does not work (the decal's depth bias wins over a mesh up to ~5 cm above the
-- terrain, measured; 2 cm z-fights). So every decal road with any part over soft ground is
-- hidden whole, also its part over hard ground beside the mud. Shown again when the
-- overlay is switched on or the mod stops.
P.roadsHidden = {}
-- Region shifts call it again: only the roads whose state changes are hidden or shown.
function P.coverRoads(off, quiet)
  local was = {}
  for _, o in ipairs(P.roadsHidden) do was[o] = true end
  P.roadsHidden = {}
  local want = {}
  local t0 = newTimer()
  if off and ter and cfg.roads.hideOnMud ~= false then
    local sq = ter.sq
    -- soft ground exists in the region only
    local bx0, by0 = ter.ox + regX0 * sq - 1, ter.oy + regY0 * sq - 1
    local bx1, by1 = ter.ox + regX1 * sq + 1, ter.oy + regY1 * sq + 1
    for _, r in ipairs(P.roadEdges()) do
      local b = r.box
      local road = r.road
      if b[3] >= bx0 and b[1] <= bx1 and b[4] >= by0 and b[2] <= by1 then
        local hid = false
        if not was[road] then
          local okH, h = pcall(function() return road:isHidden() end)
          hid = not okH or h
        end
        if not hid then
          local e = r.e
          for i = 1, #e - 3, 4 do
            local lx, ly, rx, ry = e[i], e[i + 1], e[i + 2], e[i + 3]
            if lx and (P.roadHideAt((lx + rx) * 0.5, (ly + ry) * 0.5) or P.roadHideAt(lx, ly) or P.roadHideAt(rx, ry)) then
              want[road] = true
              P.roadsHidden[#P.roadsHidden + 1] = road
              break
            end
          end
        end
      end
    end
  end
  for o in pairs(was) do
    if not want[o] then pcall(function() o:setHidden(false) end) end
  end
  for _, o in ipairs(P.roadsHidden) do
    if not was[o] then pcall(function() o:setHidden(true) end) end
  end
  if off and not quiet then
    log('I', logTag, sfmt('decal roads off: %d roads over soft ground hidden, %.0f ms', #P.roadsHidden, t0:stop()))
  end
  return #P.roadsHidden
end

-- Decal roads on the mud on/off (GUI "Experimental decal road"), live: the overlay module
-- starts or stops, the road cover above is set or removed and every loaded mesh is rebuilt
-- (tiles at their rebuild rate, sectors in turn).
function M.decalRoadsOn() return P.roadMode() ~= 'off' end
function M.roadModeName() return P.roadMode() end
-- mode: 'copy' (default), 'vanilla' or 'shader' when on
function M.setDecalRoads(on, mode)
  cfg.roads.mode = on and ((mode == 'vanilla' or mode == 'shader') and mode or 'copy') or 'off'
  if not running then return end
  P.coverRoads(not on or cfg.roads.mode == 'shader')
  local ovr = P.mod('overlay')
  if ovr and ovr.restartRoads then ovr.restartRoads() end
  local dec = P.mod('decals')
  if dec then dec.stop(true) end
  local rcp = P.mod('roadCopy')
  if rcp then
    if on and cfg.roads.mode ~= 'vanilla' then
      local ok, err = pcall(rcp.start, M)
      if not ok then log('E', logTag, 'road copies failed: ' .. tostring(err)) end
    else
      rcp.stop()
    end
  end
  for _, t in pairs(tiles) do
    if t.obj then t.dirty = true end
  end
  local fm = P.mod('farMesh')
  if fm and fm.markAllDirty then fm.markAllDirty() end
end

-- screen-space rut overlay (deepnode_overlay, experimental): tread prints and wet
-- darkening drawn over the lit scene; on/off live
function M.setRutOverlay(on)
  cfg.overlay.enabled = on and true or false
  if not running then return cfg.overlay.enabled end
  local ov = P.mod('overlay')
  if not ov then return false end
  ov.stop()
  if on then
    local ok, err = pcall(ov.start, M)
    if not ok then log('E', logTag, 'rut overlay failed: ' .. tostring(err)) end
  end
  return ov.isActive()
end

-- pre-rutted decal roads (GUI "Experimental pre-rutted roads", applies on Restart)
function M.preRutActive() return P.pre ~= nil end

function M.rutOverlayOn()
  local ov = P.mod('overlay')
  return ov and ov.isActive() or false
end

function M.redrapeRoads()
  if P.roadMode() ~= 'drape' then return 0 end
  local ok, res = pcall(P.drapeRoads, true)
  if not ok then
    log('E', logTag, 'road drape failed: ' .. tostring(res))
    return 0
  end
  return res
end
function M.draping() return P.drape ~= nil end

-- Groundcover on soft layers grows on the lowered terrain, under the mud surface. The
-- GroundCover zOffset lifts it, but only in cells the cover builds after the change:
-- measured in game, the terrain update of the sink pass moves existing cells down to
-- the new terrain without applying zOffset, and changing zOffset, moving the camera away
-- and back or a terrain update of the area do not rebuild them (there is no script call
-- that does). A new GroundCover object builds all its cells fresh. So, after the sink
-- pass, every GroundCover with types on soft layers is hidden and replaced by copies:
--  * one copy per sink depth that keeps only the soft types of that depth, with
--    zOffset raised by the depth;
--  * one copy with the other types, unchanged, when there are any.
-- A type is switched off in a copy by an unreachable minElevation, not by probability 0:
-- it still takes its share of the random picks, so every copy places its types exactly
-- where the original did (same seed, same picks). Stop deletes the copies and shows the
-- original again.
-- Grass on the depth fade near a layer border is lifted by the full depth over a
-- terrain that is lowered less (layers.featherVerts): it can stand up to that depth
-- above the mud there.
P.coverChanged = {}
P.coverCopies = {}
P.OFF_ELEV = '1000000'
P.COVER_TYPES = 8
P.COVER_SKIP = { name = true, internalName = true, persistentId = true, parentGroup = true, class = true,
  className = true, superClass = true, canSave = true, canSaveDynamicFields = true, locked = true, hidden = true }

function P.softLayerByName()
  local byName = {}
  for _, L in pairs(layers) do
    if L.soft then byName[L.name:lower()] = L end
  end
  return byName
end

function P.coverField(o, name, i)
  local ok, v = pcall(function() return o:getField(name, i) end)
  if not ok or v == nil then return '' end
  return tostring(v)
end

-- set: list of {field, index, value} applied before registerObject (a GroundCover
-- builds its first cells at registration; fields set after it did not apply)
function P.copyCover(src, name, set)
  local c = createObject('GroundCover')
  if not c then return nil end
  local ok, fields = pcall(function() return src:getFields() end)
  if ok and type(fields) == 'table' then
    for fname in pairs(fields) do
      fname = tostring(fname)
      if not P.COVER_SKIP[fname] then
        for i = 0, P.COVER_TYPES - 1 do
          local v = P.coverField(src, fname, i)
          if v ~= '' then pcall(function() c:setField(fname, i, v) end) end
        end
      end
    end
  end
  for _, f in ipairs(set or {}) do pcall(function() c:setField(f[1], f[2], f[3]) end) end
  c.canSave = false
  c:registerObject(name)
  local grp = src.getGroup and src:getGroup() or scenetree.MissionGroup
  if grp then
    if grp.addObject then grp:addObject(c.obj or c) elseif grp.add then grp:add(c.obj or c) end
  end
  return c
end

-- after the sink pass (the copies build their cells on the lowered terrain)
function P.liftGroundCover()
  P.coverChanged, P.coverCopies = {}, {}
  local names = scenetree.findClassObjects and scenetree.findClassObjects('GroundCover')
  if type(names) ~= 'table' or #names == 0 then return end
  local t0 = newTimer()
  local soft = P.softLayerByName()
  local lifted, copies = 0, 0
  for _, name in ipairs(names) do
    local gc = scenetree.findObject(name)
    if gc and not gc:isHidden() then
      local types = {}
      local depths, nHard = {}, 0
      for i = 0, P.COVER_TYPES - 1 do
        local layer = P.coverField(gc, 'layer', i)
        local prob = tonumber(P.coverField(gc, 'probability', i)) or 0
        local inv = P.coverField(gc, 'invertLayer', i)
        if layer ~= '' and layer ~= '0' and prob > 0 then
          local L = (inv ~= '1' and inv ~= 'true') and soft[layer:lower()] or nil
          -- lift by the visual sink only: with the heavy floor the terrain under the mud
          -- is lowered by depth - lift (none at full lift: the grass stays where it is)
          local dv = L and P.layerVisualDepth(L) or 0
          if dv <= 0.001 then L = nil end
          types[i] = { L = L, dv = dv }
          if L then depths[dv] = true else nHard = nHard + 1 end
        end
      end
      local depthList = {}
      for d in pairs(depths) do depthList[#depthList + 1] = d end
      table.sort(depthList)
      if #depthList > 0 then
        local z0 = tonumber(P.coverField(gc, 'zOffset', 0)) or 0
        local made = {}
        -- the copies: one per soft depth (lifted), one for the hard types
        local groups = {}
        for _, d in ipairs(depthList) do groups[#groups + 1] = { depth = d } end
        if nHard > 0 then groups[#groups + 1] = { depth = nil } end
        for k, gdef in ipairs(groups) do
          -- GPU placement samples the terrain heightmap and ignores zOffset (measured:
          -- billboard grass stayed on the lowered terrain); CPU placement applies it
          local set = { { 'zOffset', 0, sfmt('%g', z0 + (gdef.depth or 0)) }, { 'useNewPlacementGpu', 0, '0' } }
          for i, ty in pairs(types) do
            local keep
            if gdef.depth then keep = ty.L and ty.dv == gdef.depth else keep = not ty.L end
            if not keep then set[#set + 1] = { 'minElevation', i, P.OFF_ELEV } end
          end
          local c = P.copyCover(gc, sfmt('deepnode_cover_%s_%d_%d', tostring(name), k, P.session), set)
          if c then
            made[#made + 1] = c
            P.coverCopies[#P.coverCopies + 1] = c
            copies = copies + 1
          end
        end
        if #made > 0 then
          gc:setHidden(true)
          P.coverChanged[#P.coverChanged + 1] = { id = gc:getId() }
          lifted = lifted + 1
        end
      end
    end
  end
  P.stats.grassLifted = lifted
  if lifted > 0 then
    log('I', logTag, sfmt('groundcover on soft layers lifted onto the mud: %d GroundCover(s) replaced by %d copies (%.0f ms)',
      lifted, copies, t0:stop()))
  end
end

-- before the terrain is restored
-- smaller GroundCover cells while the rut floor is written (grass.cellSize): a terrain
-- update only drops the grass cells over its box, so smaller cells blink less grass
P.coverGrid = {}
function P.shrinkCoverCells()
  local cs = cfg.grass and tonumber(cfg.grass.cellSize) or 0
  if cs <= 0 or not P.liftOn then return 0 end
  local n = 0
  for _, name in ipairs(scenetree.findClassObjects and scenetree.findClassObjects('GroundCover') or {}) do
    local gc = scenetree.findObject(name)
    if gc then
      local okR, r = pcall(function() return tonumber(gc:getField('radius', 0)) end)
      local okG, g = pcall(function() return tonumber(gc:getField('gridSize', 0)) end)
      local maxR = tonumber(cfg.grass.maxRadius) or 150
      local maxG = tonumber(cfg.grass.maxGrid) or 32
      if okR and okG and r and g and r > 0 and r <= maxR then
        local want = math.min(math.ceil(2 * r / cs), maxG)
        if want > g then
          P.coverGrid[#P.coverGrid + 1] = { id = gc:getId(), g = g }
          pcall(function() gc:setField('gridSize', 0, tostring(want)); gc:postApply() end)
          n = n + 1
        end
      end
    end
  end
  if n > 0 then log('I', logTag, sfmt('groundcover cells: %d covers to %.0f m cells', n, cs)) end
  return n
end
function P.restoreCoverCells(objectsAlive)
  if objectsAlive then
    for _, e in ipairs(P.coverGrid) do
      local gc = scenetree.findObjectById and scenetree.findObjectById(e.id)
      if gc then pcall(function() gc:setField('gridSize', 0, tostring(e.g)); gc:postApply() end) end
    end
  end
  P.coverGrid = {}
end

function P.restoreGroundCover(objectsAlive)
  P.restoreCoverCells(objectsAlive)
  if objectsAlive then
    for _, c in ipairs(P.coverCopies or {}) do pcall(function() c:delete() end) end
    for _, e in ipairs(P.coverChanged or {}) do
      local gc = scenetree.findObjectById and scenetree.findObjectById(e.id)
      if gc then pcall(function() gc:setHidden(false) end) end
    end
  end
  P.coverChanged, P.coverCopies = {}, {}
end

-------------------------------------------------------------------------------
-- zones (per level file)
-------------------------------------------------------------------------------
function P.zonesPath() return '/settings/deepnode/levels/' .. tostring(P.levelName) .. '.json' end

function P.loadZones()
  zones = {}
  local data = jsonReadFile and jsonReadFile(P.zonesPath())
  if type(data) == 'table' and type(data.zones) == 'table' then
    for _, z in ipairs(data.zones) do
      if type(z) == 'table' and isFinite(z.x) and isFinite(z.y) then
        z.kind = (z.kind == 'rect') and 'rect' or 'circle'
        z.r = tonumber(z.r) or 6
        z.hx = tonumber(z.hx) or 4
        z.hy = tonumber(z.hy) or 4
        z.feather = tonumber(z.feather) or 2
        z.depth = tonumber(z.depth) or 0.35
        zones[#zones + 1] = z
      end
    end
  end
  P.rebuildZoneBox()
end

function P.saveZones()
  local out = {}
  for _, z in ipairs(zones) do
    out[#out + 1] = { kind = z.kind, x = z.x, y = z.y, r = z.r, hx = z.hx, hy = z.hy, rot = z.rot, feather = z.feather, depth = z.depth }
  end
  if jsonWriteFile then jsonWriteFile(P.zonesPath(), { zones = out }, true) end
end

-------------------------------------------------------------------------------
-- terrain init, sink pass, restore
-------------------------------------------------------------------------------
-- Meshed soft area of the map (m2): soft ground the mod draws a surface over. With the heavy
-- rut floor at full lift (terrain-first) undisturbed ground is the terrain itself and needs no
-- sector mesh, so only kinds whose floor lift is below their sink depth count (sand by default;
-- every kind with vanilla physics), plus soft clusters near grass that the sink pass draws
-- low (physics.heavy.grassLowDraw: the mesh draws them, measured on the johnson_valley zones:
-- area 0 -> 10 m sectors, 21 m sectors there gave +5 fps at 50 km/h). Sampled on a grid of
-- at most 1024 x 1024 vertices. Needs the physics module started (lowDrawCluster).
function P.meshedSoftArea()
  local sq = ter.sq
  local h = cfg.physics and cfg.physics.mode == 'heavy' and cfg.physics.heavy
  local ph = P.mod('physics')
  local low = ph and ph.lowDrawCluster and ph.floorOn and ph.floorOn() and ph.lowDrawCluster or nil
  local function meshed(kind, depth)
    if not h or ter.K > 1 then return true end
    local l = tonumber(h.floorLift and h.floorLift[kind]) or 0
    return l < depth - 1e-3
  end
  local meshedIdx, softIdx = {}, {}
  for e, L in pairs(layers) do
    if L.soft then
      softIdx[e] = true
      if meshed(L.kind, L.sinkDepth or 0) then meshedIdx[e] = true end
    end
  end
  -- the region (the whole map on small maps)
  local step = max(1, floor(max(regW, regY1 - regY0 + 1) / 1024))
  local n = 0
  if next(meshedIdx) or (low and next(softIdx)) then
    for gy = regY0, regY1, step do
      for gx = regX0, regX1, step do
        if distAt(gx, gy) > TOUCH then
          local e = layerAt(gx, gy)
          if meshedIdx[e] or (low and softIdx[e] and low(gx, gy)) then n = n + 1 end
        end
      end
    end
  end
  local area = n * (step * sq) ^ 2
  -- zones are mud
  for _, z in ipairs(zones) do
    if meshed('mud', z.depth or 0.3)
      or (low and low(floor((z.x - ter.ox) / sq), floor((z.y - ter.oy) / sq))) then
      area = area + ((z.kind == 'rect') and 4 * z.hx * z.hy or math.pi * z.r * z.r)
    end
  end
  return area
end

-- Sector size from the map: the worst case is a camera parked in the biggest meshed soft
-- region, which shows min(meshed area, pi R^2) of it within sectors.loadRadius R. Sectors grow
-- until that is at most sectors.autoMaxObjects sector objects (every object costs time in the
-- shadow pass even when it casts no shadow). minTiles = sectors.tiles (GUI "Sector size").
function P.autoSectorTiles(minTiles)
  local sc = cfg.sectors
  local area = P.meshedSoftArea()
  local R = sc.loadRadius or 100
  local inView = min(area, math.pi * R * R)
  local side = sqrt(inView / max(10, sc.autoMaxObjects or 50))
  local sec = clamp(math.ceil(side / TILE), minTiles, max(minTiles, sc.autoMaxTiles or 8))
  P.stats.meshedSoftArea, P.stats.sectorTiles = area, sec
  log('I', logTag, sfmt('sector size: %d tiles (%.0f m) for %.0f m2 meshed soft ground, %.0f m2 in view at %.0f m',
    sec, sec * TILE, area, inView, R))
  return sec
end

function P.initTerrain()
  local tb = core_terrain and core_terrain.getTerrain and core_terrain.getTerrain()
  if not tb then return false, 'no TerrainBlock in level' end
  local pos = tb:getPosition()
  local sq = tonumber(tb:getSquareSize()) or 1
  local wsize = tonumber(tb:getWorldBlockSize()) or 1024
  ter = { tb = tb, ox = pos.x, oy = pos.y, oz = pos.z, sq = sq, invSq = 1 / sq, size = floor(wsize / sq + 0.5), worldSize = wsize, localZ = true }
  M.ter = ter

  local t0 = newTimer()
  local fn = tb.getTerrFileName and tostring(tb:getTerrFileName() or '') or ''
  local lm, err = nil, 'no terrain file'
  if fn ~= '' then lm, err = P.readTerHeader(fn) end
  P.terHdr = lm
  P.stats.layerMapMs = t0:stopAndReset()

  local mats, count = P.engineMaterials(tb)
  layers = {}
  for e = 0, count - 1 do
    local m = mats[e]
    if m then
      layers[e] = { idx = e, name = P.mtlName(m), gm = P.mtlGm(m), mtl = m }
    end
  end
  -- soft / kind / byHand from the defaults and this session's Run tab ticks
  -- (kind: 'mud', 'sand', 'snow': tyre mud, prints and heavy physics use it)
  P.materials().apply(layers, P.materialTicks(), cfg.softMatch)
  P.appliedTicks = P.ticksCopy()
  for _, L in pairs(layers) do
    if L.soft then
      local name, gm = L.name:lower(), L.gm:lower()
      L.sinkDepth = nil
      for k, v in pairs(cfg.layers.sinkDepthByMatch or {}) do
        local p = tostring(k):lower()
        if name:find(p, 1, true) or gm:find(p, 1, true) then L.sinkDepth = tonumber(v); break end
      end
      -- layers ticked by hand: the depth of their kind
      L.sinkDepth = L.sinkDepth or tonumber((cfg.layers.sinkDepthByMatch or {})[L.kind]) or cfg.layers.defaultSinkDepth
      -- heavy physics: the kind's own depth (physics.heavy.sinkDepth), room for belly-deep ruts
      local hd = cfg.physics and cfg.physics.mode == 'heavy' and cfg.physics.heavy and cfg.physics.heavy.sinkDepth
      L.sinkDepth = (hd and tonumber(hd[L.kind]) or L.sinkDepth) * (tonumber(cfg.layers.depthScale) or 1)
    end
  end

  -- file layer index -> engine layer index (by name when the file lists names)
  for i = 0, 255 do f2e[i] = 255 end
  if lm then
    ter.size = lm.size
    if lm.names then
      for fi, nm in pairs(lm.names) do
        local want = nm:lower()
        for e, L in pairs(layers) do
          if L.name:lower() == want then f2e[fi] = e; break end
        end
      end
    else
      for e = 0, min(count, 254) - 1 do f2e[e] = e end
    end
  end

  -- pitfall 1: does getHeightGrid return local or world z?
  local S = ter.size
  local nLocal, nWorld = 0, 0
  local resL, resW = 0, 0
  for k = 1, 16 do
    local gx = floor(S * (0.1 + 0.05 * k)) % (S - 1)
    local gy = floor(S * (0.85 - 0.045 * k)) % (S - 1)
    local hg = tb:getHeightGrid(gx, gy)
    local hw = tb:getHeight(vec3(ter.ox + gx * sq, ter.oy + gy * sq, 0))
    if isFinite(hg) and isFinite(hw) then
      local eL, eW = abs(hg + ter.oz - hw), abs(hg - hw)
      if eL <= eW then nLocal = nLocal + 1 else nWorld = nWorld + 1 end
      resL, resW = max(resL, eL), max(resW, eW)
    end
  end
  ter.localZ = nLocal >= nWorld
  local res = ter.localZ and resL or resW
  log('I', logTag, sfmt('height grid frame: %s z (max residual %.3f m)', ter.localZ and 'local' or 'world', res))
  if res > 0.05 then
    log('W', logTag, 'terrain vertex positions do not match getHeight within 5 cm: grid alignment differs from position + gx * squareSize')
  end
  ter.clampRaw = 0 -- heights are unsigned above the terrain origin (pitfall 1)
  if not ter.localZ then ter.clampRaw = ter.oz end

  -- Coarse terrains (squares over region.maxSquare, e.g. huge_desert's 64 m): the mod works
  -- on a virtual grid K times finer (region.virtualSquare, 1 m). Tiles of one 64 m square
  -- with 0.2 m cells were 320 x 320 cells (100k-vertex meshes, the game hung).
  local K = 1
  local rc = cfg.region or {}
  if sq > (tonumber(rc.maxSquare) or 2) then K = ceil(sq / (tonumber(rc.virtualSquare) or 1)) end
  ter.K, ter.realSq, ter.realSize = K, sq, S
  if K > 1 then
    ter.sq, ter.invSq, ter.size = sq / K, K / sq, (S - 1) * K + 1
    log('I', logTag, sfmt('coarse terrain: %g m squares, working on a %g m grid (x%d); no rut floor writes', sq, ter.sq, K))
  end

  P.refreshLayerDepths()

  if lm and lm.packed then
    P.orientation, P.orientSure = 'engine', true
    log('I', logTag, sfmt('layer map %dx%d v%d packed (seek %.0f ms): region layers read from the engine', S, S, lm.version, lm.seekMs))
  elseif lm then
    P.orientation, P.orientSure = 'direct', false
    log('I', logTag, sfmt('layer map %dx%d v%d', S, S, lm.version))
  else
    log('W', logTag, 'layer map not readable (' .. tostring(err) .. '), using per-point engine queries')
    P.orientation, P.orientSure = 'engine', true
  end
  -- the region around the player (the whole terrain unless region mode is on)
  P.reg = { on = P.regionWanted(), t = 0 }
  local fx, fy = P.regionFocus()
  P.reg.cx, P.reg.cy = fx, fy
  local c = P.loadRegion(P.regionBox(fx, fy))
  P.setRegion(c)
  P.regionData = c
  P.stats.layerMapMs = P.stats.layerMapMs + c.layerMs
  P.stats.distMs = c.distMs
  P.stats.orientation = P.orientation
  if P.reg.on then
    log('I', logTag, sfmt('region mode: %.0f km2 terrain, region %d x %d squares (%.0f m) around %.0f, %.0f, recentred %.0f m off centre',
      (ter.worldSize / 1000) ^ 2, regW, regY1 - regY0 + 1, regW * ter.sq, fx, fy, cfg.region.shiftAt or 500))
    -- each recentre rebuilds part of the mud in one frame: tell the player once per start
    if guihooks then
      guihooks.trigger('toastrMsg', { type = 'warning', title = 'DeepNode: big map mode',
        msg = sfmt('This map is over 8 x 8 km, so the mud follows you in a %.0f m area. '
          .. 'Expect a short stutter each time it moves (every %.0f m driven).', cfg.region.size or 2000, cfg.region.shiftAt or 500),
        config = { timeOut = 10000 } })
    end
  end
  return true
end

-------------------------------------------------------------------------------
-- region (cfg.region): streamed mud area on big maps
-------------------------------------------------------------------------------
-- Region mode: cfg.region.enabled true, or 'auto' on terrains over autoAboveKm2.
function P.regionWanted()
  local rc = cfg.region or {}
  local en = rc.enabled
  if en == true then return true end
  if en == 'auto' then
    return (ter.worldSize / 1000) ^ 2 > (tonumber(rc.autoAboveKm2) or 16)
  end
  return false
end

-- the point the region follows: player vehicle, else the camera, else the terrain centre
function P.regionFocus()
  local veh = getPlayerVehicle and getPlayerVehicle(0)
  local p = veh and veh:getPosition()
  if p and isFinite(p.x) and isFinite(p.y) then return p.x, p.y end
  local cx, cy = core_camera and core_camera.getPositionXYZ and core_camera.getPositionXYZ()
  if isFinite(cx) and isFinite(cy) then return cx, cy end
  return ter.ox + ter.worldSize * 0.5, ter.oy + ter.worldSize * 0.5
end

-- vertex box of the region centred on world point (fx, fy), clamped to the terrain
function P.regionBox(fx, fy)
  local S = ter.size
  if not (P.reg and P.reg.on) then return 0, 0, S - 1, S - 1 end
  local half = max(8, ceil((tonumber(cfg.region.size) or 2000) * 0.5 / ter.sq))
  local gx = floor((fx - ter.ox) / ter.sq + 0.5)
  local gy = floor((fy - ter.oy) / ter.sq + 0.5)
  gx = clamp(gx, 0, S - 1)
  gy = clamp(gy, 0, S - 1)
  return max(0, gx - half), max(0, gy - half), min(S - 1, gx + half), min(S - 1, gy + half)
end

-- Layer map and distance field of a region box (nothing of the current region changes).
-- The row order is checked on the first region that tells (P.orientSure).
function P.loadRegion(x0, y0, x1, y1)
  local c = { x0 = x0, y0 = y0, x1 = x1, y1 = y1, w = x1 - x0 + 1 }
  -- the real vertices nearest to the box's virtual ones (the box itself when K = 1)
  local K, rS = ter.K, ter.realSize
  c.K = K
  c.rx0, c.ry0 = clamp(floor(x0 / K + 0.5), 0, rS - 1), clamp(floor(y0 / K + 0.5), 0, rS - 1)
  c.rx1, c.ry1 = clamp(floor(x1 / K + 0.5), 0, rS - 1), clamp(floor(y1 / K + 0.5), 0, rS - 1)
  c.rw = c.rx1 - c.rx0 + 1
  local rx0, ry0, rx1, ry1 = c.rx0, c.ry0, c.rx1, c.ry1
  local t0 = newTimer()
  if P.terHdr and P.orientation ~= 'engine' then
    if P.orientSure then
      c.rows = P.regionRows(rx0, ry0, rx1, ry1, P.orientation)
    else
      local dr = P.regionRows(rx0, ry0, rx1, ry1, 'direct')
      local fr = dr and P.regionRows(rx0, ry0, rx1, ry1, 'flipped')
      if dr and fr then
        local o, disc, aD, aF = P.verifyOrientation(dr, fr, rx0, ry0, rx1, ry1)
        P.orientation = o
        P.orientSure = disc >= 20
        log('I', logTag, sfmt('layer map row order check: %s (%d samples, direct %d, flipped %d)%s', o, disc, aD, aF,
          P.orientSure and '' or ', checked again in the next region'))
        if o == 'direct' then c.rows = dr elseif o == 'flipped' then c.rows = fr end
      end
    end
    if not c.rows and P.orientation ~= 'engine' then
      log('W', logTag, 'layer map rows not readable, using per-point engine queries')
      P.orientation, P.orientSure = 'engine', true
    end
  end
  if not c.rows then
    c.fallback = true
    local t1 = newTimer()
    c.cache = P.readEngineLayerMap(rx0, ry0, rx1, ry1)
    log((P.terHdr and P.terHdr.packed) and 'D' or 'W', logTag, sfmt('layer map of %d x %d vertices read from the engine vertex by vertex (%.0f ms)',
      c.rw, ry1 - ry0 + 1, t1:stop()))
  end
  c.layerMs = t0:stopAndReset()
  c.dist = P.buildDistanceField(c)
  if K > 1 then P.coarseLowering(c) end
  c.distMs = t0:stop()
  return c
end

function P.setRegion(c)
  regX0, regY0, regX1, regY1, regW = c.x0, c.y0, c.x1, c.y1, c.w
  regK, rRegX0, rRegY0, rRegW = c.K, c.rx0, c.ry0, c.rw
  rows, engineCache, engineFallback = c.rows, c.cache, c.fallback == true
  dist = c.dist
  M.region = { c.x0, c.y0, c.x1, c.y1 }
end

-------------------------------------------------------------------------------
-- coarse terrains (ter.K > 1): sink on the real vertices
-------------------------------------------------------------------------------
-- The mod's grid is K times finer than the terrain's (1 m on huge_desert's 64 m squares).
-- One real vertex moves the terrain over 2K x 2K virtual squares, so it is lowered only by
-- the smallest full sink depth on every virtual vertex of the squares around it (0 where
-- any of them is hard ground, feathered, outside the region or in a zone only). The terrain
-- between real vertices follows their interpolation, so it never lies deeper than the mud
-- drawn over it; where it is not lowered the terrain draws the ground (terrain-first) and
-- ruts there stay hidden under it. No rut floor writes (deepnode_physics): one real vertex
-- cannot make a rut. Loaded with the region (coroutine), applied by P.coarseSink.
function P.coarseLowering(c)
  local K, w, h = c.K, c.w, c.y1 - c.y0 + 1
  local rw, rh = c.rw, c.ry1 - c.ry0 + 1
  local d = c.dist
  local full = TOUCH + 3 * featherVerts
  local ri = ffi.new('int32_t[?]', w)
  for i = 0, w - 1 do ri[i] = floor((c.x0 + i) / K + 0.5) - c.rx0 end
  -- pass 1: per virtual row, the minimum over each real vertex's x window
  local rowMin = ffi.new('float[?]', h * rw)
  for j = 0, h - 1 do
    if j % 16 == 0 then P.coYield() end
    local base = j * w
    local rj = floor((c.y0 + j) / K + 0.5) - c.ry0
    local row = c.rows and c.rows[rj + 1]
    local cb = rj * rw
    for rx = 0, rw - 1 do
      local cx = (c.rx0 + rx) * K - c.x0
      local lo, hi = cx - K, cx + K
      local m = 0
      if lo >= 0 and hi <= w - 1 then
        m = huge
        for i = lo, hi do
          local dv = 0
          if d[base + i] >= full then
            local e = row and f2e[byte(row, ri[i] + 1)] or c.cache[cb + ri[i]]
            dv = layerDepth[e]
          end
          if dv < m then
            m = dv
            if m <= 0 then break end
          end
        end
      end
      rowMin[j * rw + rx] = m
    end
  end
  -- pass 2: per real vertex, the minimum over its y window
  local low = ffi.new('float[?]', rw * rh)
  for ry = 0, rh - 1 do
    local cy = (c.ry0 + ry) * K - c.y0
    local lo, hi = cy - K, cy + K
    for rx = 0, rw - 1 do
      local m = 0
      if lo >= 0 and hi <= h - 1 then
        m = huge
        for j = lo, hi do
          local v = rowMin[j * rw + rx]
          if v < m then
            m = v
            if m <= 0 then break end
          end
        end
      end
      low[ry * rw + rx] = m
    end
  end
  c.low = low
end

-- terrain lowering under virtual vertex (gx, gy): the real vertices' lowering interpolated
function P.coarseLowAt(gx, gy)
  local cv = P.cv
  if not cv then return 0 end
  local K = ter.K
  local fx, fy = gx / K - cv.rx0, gy / K - cv.ry0
  local rw, rh = cv.rw, cv.rh
  if fx < 0 or fy < 0 or fx > rw - 1 or fy > rh - 1 or rw < 2 or rh < 2 then return 0 end
  local ix, iy = min(floor(fx), rw - 2), min(floor(fy), rh - 2)
  local ax, ay = fx - ix, fy - iy
  local L, b = cv.low, iy * rw + ix
  return (L[b] * (1 - ax) + L[b + 1] * ax) * (1 - ay) + (L[b + rw] * (1 - ax) + L[b + rw + 1] * ax) * ay
end

-- Lower the real vertices of region data c (c.low) where they differ from the current
-- state (P.cv; nil at start), put back the ones that left. Returns the height writes.
function P.coarseSink(c)
  local old = P.cv
  local tb, clampRaw, K = ter.tb, ter.clampRaw, ter.K
  local rx0, ry0, rx1, ry1, rw = c.rx0, c.ry0, c.rx1, c.ry1, c.rw
  local rh = ry1 - ry0 + 1
  -- want: the lowering asked for; low: what the height grid holds after the write (it rounds
  -- every height to maxHeight / 65536: up to 9 cm off on huge_desert), used for the mud surface
  local new = { rx0 = rx0, ry0 = ry0, rx1 = rx1, ry1 = ry1, rw = rw, rh = rh, want = c.low,
    low = ffi.new('float[?]', rw * rh), raw = ffi.new('float[?]', rw * rh) }
  local wx0, wy0, wx1, wy1 = huge, huge, -huge, -huge
  local n = 0
  local function wrote(rx, ry)
    n = n + 1
    if rx < wx0 then wx0 = rx end
    if rx > wx1 then wx1 = rx end
    if ry < wy0 then wy0 = ry end
    if ry > wy1 then wy1 = ry end
  end
  for ry = ry0, ry1 do
    for rx = rx0, rx1 do
      local k = (ry - ry0) * rw + rx - rx0
      local raw, cur, got = nil, 0, 0
      if old and rx >= old.rx0 and rx <= old.rx1 and ry >= old.ry0 and ry <= old.ry1 then
        local ok = (ry - old.ry0) * old.rw + rx - old.rx0
        raw, cur, got = old.raw[ok], old.want[ok], old.low[ok]
      else
        raw = tb:getHeightGrid(rx, ry)
      end
      new.raw[k] = raw
      local want = new.want[k]
      if raw - want < clampRaw then want = max(0, raw - clampRaw); new.want[k] = want end
      if abs(want - cur) > 1e-4 then
        tb:setHeightGrid(rx, ry, raw - want)
        got = want > 0 and raw - tb:getHeightGrid(rx, ry) or 0
        wrote(rx, ry)
      end
      new.low[k] = got
    end
  end
  if old then
    for ry = old.ry0, old.ry1 do
      for rx = old.rx0, old.rx1 do
        if rx < rx0 or rx > rx1 or ry < ry0 or ry > ry1 then
          local ok = (ry - old.ry0) * old.rw + rx - old.rx0
          if old.want[ok] > 1e-4 then
            tb:setHeightGrid(rx, ry, old.raw[ok])
            wrote(rx, ry)
          end
        end
      end
    end
  end
  if n > 0 then tb:updateGrid(vec3(wx0, wy0, 0), vec3(wx1, wy1, 0)) end
  P.cv = new
  -- sectors over lowered terrain draw the mud (P.loweredSectors), and the box of it
  P.loweredSectors = {}
  local span = TS * SEC
  local bx0, by0, bx1, by1 = huge, huge, -huge, -huge
  local nLow = 0
  for ry = ry0, ry1 do
    for rx = rx0, rx1 do
      if new.want[(ry - ry0) * rw + rx - rx0] > 1e-4 then
        nLow = nLow + 1
        local vx0, vx1 = max(regX0, (rx - 1) * K), min(regX1, (rx + 1) * K)
        local vy0, vy1 = max(regY0, (ry - 1) * K), min(regY1, (ry + 1) * K)
        if vx0 < bx0 then bx0 = vx0 end
        if vx1 > bx1 then bx1 = vx1 end
        if vy0 < by0 then by0 = vy0 end
        if vy1 > by1 then by1 = vy1 end
        for sy = floor(vy0 / span), floor(vy1 / span) do
          for sx = floor(vx0 / span), floor(vx1 / span) do P.loweredSectors[sy * KEY + sx] = true end
        end
      end
    end
  end
  P.sinkBox = nLow > 0 and { bx0, by0, bx1, by1 } or nil
  P.stats.sunkVertices = nLow
  return n
end

function P.coarseRestore()
  local cv = P.cv
  P.cv = nil
  if not cv or not ter then return end
  local tb = ter.tb
  local wx0, wy0, wx1, wy1 = huge, huge, -huge, -huge
  for ry = cv.ry0, cv.ry1 do
    for rx = cv.rx0, cv.rx1 do
      local k = (ry - cv.ry0) * cv.rw + rx - cv.rx0
      if cv.want[k] > 1e-4 then
        tb:setHeightGrid(rx, ry, cv.raw[k])
        wx0, wy0, wx1, wy1 = min(wx0, rx), min(wy0, ry), max(wx1, rx), max(wy1, ry)
      end
    end
  end
  if wx0 <= wx1 then tb:updateGrid(vec3(wx0, wy0, 0), vec3(wx1, wy1, 0)) end
end

-- lift: m the terrain was left above the full sink (physics 'heavy' rut floor); the
-- current lift (sinkLift) goes down where ruts are dug, sinkLift0 is the start value
-- base: the full sink level (raw - sink depth, before the clamp). Floor writes use it as
-- an absolute reference (physics.lua): the height grid rounds every write to
-- maxHeight / 65536 (1.5 mm on gridmap_v2), and relative writes (current - old lift + new
-- lift) drifted measured -3.4 cm over 20 lower/raise cycles.
function P.recordSink(idx, raw, lift, base)
  if P.sinkCount >= P.sinkCapacity then
    local nc = max(65536, P.sinkCapacity * 2)
    local ni, nr = ffi.new('int32_t[?]', nc), ffi.new('float[?]', nc)
    local nl, nl0 = ffi.new('float[?]', nc), ffi.new('float[?]', nc)
    local nb = ffi.new('float[?]', nc)
    if P.sinkCount > 0 then
      ffi.copy(ni, P.sinkIdx, P.sinkCount * 4)
      ffi.copy(nr, P.sinkRaw, P.sinkCount * 4)
      ffi.copy(nl, P.sinkLift, P.sinkCount * 4)
      ffi.copy(nl0, P.sinkLift0, P.sinkCount * 4)
      ffi.copy(nb, P.sinkBase, P.sinkCount * 4)
    end
    P.sinkIdx, P.sinkRaw, P.sinkLift, P.sinkLift0, P.sinkCapacity = ni, nr, nl, nl0, nc
    P.sinkBase = nb
  end
  P.sinkIdx[P.sinkCount] = idx
  P.sinkRaw[P.sinkCount] = raw
  P.sinkLift[P.sinkCount] = lift or 0
  P.sinkLift0[P.sinkCount] = lift or 0
  P.sinkBase[P.sinkCount] = base or raw
  P.sinkCount = P.sinkCount + 1
end

-- record number of a sunk vertex (sinkIdx is ascending: the sink pass runs row by row),
-- nil when the vertex was not lowered
function P.sinkFind(idx)
  local lo, hi = 0, P.sinkCount - 1
  local si = P.sinkIdx
  while lo <= hi do
    local mid = floor((lo + hi) / 2)
    local v = si[mid]
    if v == idx then return mid end
    if v < idx then lo = mid + 1 else hi = mid - 1 end
  end
  return nil
end

-- current lift of a vertex (0 outside the heavy rut floor)
function P.liftOf(gx, gy)
  if ter.K > 1 then return depthAt(gx, gy) - P.coarseLowAt(gx, gy) end
  local k = P.sinkFind(gy * ter.size + gx)
  return k and P.sinkLift[k] or 0
end

-- Terrain-first drawing. With the heavy rut floor at full lift (physics.heavy.floorLift
-- >= the sink depth, the default for mud) the sink pass leaves the terrain under
-- undisturbed mud where it was: the terrain IS the mud surface there and draws it with the
-- level's own decal roads, colours, grass and to any distance. The mod then draws only
-- the squares that ruts touched; an untouched square whose four corners are flush is left
-- to the terrain. A vertex is flush while its lift still equals its sink depth (no rut
-- floor lowered it yet) and nothing clamped it. Off without the heavy floor (vanilla
-- physics: the terrain is lowered by the full depth everywhere).
P.FLUSH_TOL = 0.002
function P.vertexFlush(gx, gy)
  if not P.liftOn or not ter then return false end
  local S = ter.size
  if gx < 0 or gy < 0 or gx >= S or gy >= S then return true end
  local d = depthAt(gx, gy)
  if d <= 0 then return true end
  if ter.K > 1 then return P.coarseLowAt(gx, gy) <= P.FLUSH_TOL end
  local idx = gy * S + gx
  if P.shortfall[idx] or P.lowDrawn[idx] or P.lowSoon[idx] then return false end
  local k = P.sinkFind(idx)
  if not k then return true end
  return P.sinkLift[k] >= d - P.FLUSH_TOL
end
function P.squareFlush(gx, gy)
  return P.vertexFlush(gx, gy) and P.vertexFlush(gx + 1, gy) and P.vertexFlush(gx, gy + 1)
    and P.vertexFlush(gx + 1, gy + 1)
end
M.squareFlush = function(gx, gy) return P.squareFlush(gx, gy) end
M.terrainFirst = function() return P.liftOn == true end

-- per-square flush flags of a tile (uint8 TS*TS); nil when no square is flush
function P.tileFlush(t)
  if not P.liftOn then return nil end
  local f, any = t.sqFlush, false
  if not f then f = arrN(TS * TS); t.sqFlush = f end
  for sj = 0, TS - 1 do
    for si = 0, TS - 1 do
      local q = sj * TS + si
      local v = (t.sqPatched[q] ~= 0 and not (t.preSq and t.preSq[q] ~= 0)
        and P.squareFlush(t.gx0 + si, t.gy0 + sj)) and 1 or 0
      f[q] = v
      if v == 1 then any = true end
    end
  end
  t.anyFlush = any
  return f
end

-- visual sink of a soft layer: depth minus the heavy floor lift (0 = terrain at the surface)
function P.layerVisualDepth(L)
  local d = L.sinkDepth or 0
  if not P.liftOn or ter.K > 1 then return d end
  local h = cfg.physics and cfg.physics.heavy
  local l = tonumber(h and h.floorLift and h.floorLift[L.kind]) or 0
  return max(0, d - min(max(0, l), d))
end

-- The heavy rut floor lowered (or raised) terrain vertices in the grid box: squares next
-- to them stop (or start) being flush. Their tiles rebuild; sectors redraw.
function M.onFloorChanged(gx0, gy0, gx1, gy1)
  if not running or not P.liftOn then return end
  local fm = P.mod('farMesh')
  local tx0, tx1 = floor((gx0 - 1) / TS), floor(gx1 / TS)
  local ty0, ty1 = floor((gy0 - 1) / TS), floor(gy1 / TS)
  for ty = ty0, ty1 do
    for tx = tx0, tx1 do
      local t = tiles[ty * KEY + tx]
      if t then
        local f0, old = t.sqFlush, nil
        if f0 then
          old = P.flushSnap or {}
          P.flushSnap = old
          for q = 0, TS * TS - 1 do old[q] = f0[q] end
        end
        P.tileFlush(t)
        local same = old ~= nil and t.sqFlush ~= nil
        if same then
          local f1 = t.sqFlush
          for q = 0, TS * TS - 1 do if old[q] ~= f1[q] then same = false; break end end
        end
        if not same then
          if t.state == 'active' or t.obj then t.dirty = true; t.uncovered = true end
          if fm and (t.state ~= 'active' or not t.obj) then fm.markDirty(P.sectorKeyOfTile(tx, ty), true) end
        end
      elseif fm then
        fm.markDirty(P.sectorKeyOfTile(tx, ty), P.covering)
      end
    end
  end
end

-- Terrain vertices about to be drawn low: the meshes take over the squares round them while
-- the terrain is still up. Drawn low first, those squares were a hole into the lowered terrain
-- until their tile or sector was rebuilt: ground patches flashed at every floor write.
function P.coverFirst(gx0, gy0, gx1, gy1)
  P.covering = true
  M.onFloorChanged(gx0, gy0, gx1, gy1)
  P.covering = false
end
-- true once every tile and sector in the box draws the squares asked for by P.coverFirst
-- (sent: their heights went out before, only a tile changing hands since then counts)
function P.isCovered(gx0, gy0, gx1, gy1, sent)
  local fm = P.mod('farMesh')
  for ty = floor((gy0 - 1) / TS), floor(gy1 / TS) do
    for tx = floor((gx0 - 1) / TS), floor(gx1 / TS) do
      local t = tiles[ty * KEY + tx]
      if t and t.uncovered and P.tileInView(t) then return false end
      if fm and not (t and t.obj) and fm.isBusy(P.sectorKeyOfTile(tx, ty)) then return false end
    end
  end
  local gpu = P.gpu
  if not gpu then return true end
  if sent then return not gpu.waiting() end
  return not gpu.isBusy()
end

-- a tile whose ruts changed: the heavy rut floor under it is redone (deepnode_physics);
-- 'reset' (ruts gone) may raise the terrain again, 'lower' only lowers it
function P.markFloor(t, mode)
  local e = P.floorTiles[t.key]
  if e then
    if mode == 'reset' then e.mode = 'reset' end
  else
    P.floorTiles[t.key] = { mode = mode, tx = t.tx, ty = t.ty }
  end
end

-- soft kind of the layer at a vertex ('mud', 'sand', 'snow'), nil for hard ground
function M.layerKindAt(gx, gy)
  local L = layers[layerAt(gx, gy)]
  if L and L.soft then return L.kind end
  L = layers[P.zoneMat]
  return L and L.soft and L.kind or 'mud'
end

function P.markLowered(gx, gy)
  local span = TS * SEC
  local sx1, sx2 = floor((gx - 1) / span), floor(gx / span)
  local sy1, sy2 = floor((gy - 1) / span), floor(gy / span)
  P.loweredSectors[sy1 * KEY + sx1] = true
  P.loweredSectors[sy1 * KEY + sx2] = true
  P.loweredSectors[sy2 * KEY + sx1] = true
  P.loweredSectors[sy2 * KEY + sx2] = true
end

-- soft vertex whose 8 neighbours are soft too (low-draw zone keeps its border at the floor)
local function interiorSoft(gx, gy)
  for dy = -1, 1 do
    for dx = -1, 1 do
      if depthAt(gx + dx, gy + dy) <= 0 then return false end
    end
  end
  return true
end
-- physics.heavy.grassLowDraw: height to draw vertex (gx, gy) at instead of its floor nr
-- (the full sink level raw - d), nil when it is drawn at nr
function P.lowDrawHeight(ph, gx, gy, raw, d, lift, nr)
  if lift <= 0 or not ph.lowDrawCluster(gx, gy) or not interiorSoft(gx, gy) then return nil end
  local lo = raw - d
  if lo < ter.clampRaw then lo = ter.clampRaw end
  if lo < nr - 1e-4 then return lo end
  return nil
end

-- Terrain update over a grid box (start, stop, region shift). With the heavy floor the undug
-- surface stays where it was, so grass and draped roads need no refresh (deepnode_physics redraw)
function P.updateGrid(x0, y0, x1, y1)
  local ph = P.liftOn and P.mod('physics')
  if ph then ph.redraw(x0, y0, x1, y1) else ter.tb:updateGrid(vec3(x0, y0, 0), vec3(x1, y1, 0)) end
end

-- Lower every soft vertex of the region once, in one setHeightGrid + updateGrid pass.
-- Heights are unsigned above the terrain origin: clamp at 0 and record the
-- shortfall (pitfall 1). Only at mod start, never while driving.
function P.sinkPass()
  local t0 = newTimer()
  if ter.K > 1 then
    P.liftOn = true -- terrain-first: unlowered ground is drawn by the terrain
    P.supOn = cfg.stamp.bellySupport ~= false
    P.sinkCount, P.shortfall = 0, {}
    local n = P.coarseSink(P.regionData)
    sinkApplied = true
    P.stats.sinkMs = t0:stopAndReset()
    log('I', logTag, sfmt('sink pass (coarse): %d real vertices lowered, %d height writes in %.1f ms',
      P.stats.sunkVertices, n, P.stats.sinkMs))
    return
  end
  local tb = ter.tb
  local S = ter.size
  P.sinkCount = 0
  P.shortfall = {}
  P.loweredSectors = {}
  local bx0, by0, bx1, by1 = huge, huge, -huge, -huge
  local clampRaw = ter.clampRaw
  local ph = P.mod('physics')
  if ph and not ph.floorOn() then ph = nil end
  P.liftOn = ph ~= nil
  P.supOn = P.liftOn and cfg.stamp.bellySupport ~= false
  -- grass next to soft ground (physics.heavy.grassLowDraw): interior soft vertices of the
  -- clusters near grass are drawn at the full sink level and get their floor height back
  -- for physics only (far dummy box) after the update below; the mesh draws those squares
  P.lowDrawn, P.lowSoon = {}, {}
  local low = (ph and ph.lowDrawCluster) and {} or nil
  local zx0, zx1, zy0, zy1 = -1, -2, -1, -2
  if zoneBox then
    zx0 = floor((zoneBox[1] - ter.ox) / ter.sq) - 1; zx1 = ceil((zoneBox[3] - ter.ox) / ter.sq) + 1
    zy0 = floor((zoneBox[2] - ter.oy) / ter.sq) - 1; zy1 = ceil((zoneBox[4] - ter.oy) / ter.sq) + 1
  end
  for gy = regY0, regY1 do
    local zoneRow = gy >= zy0 and gy <= zy1
    local base = gy * S
    local db = (gy - regY0) * regW - regX0
    for gx = regX0, regX1 do
      if dist[db + gx] > TOUCH or (zoneRow and gx >= zx0 and gx <= zx1) then
        local d = depthAt(gx, gy)
        if d > 0 then
          local raw = tb:getHeightGrid(gx, gy)
          local lift = ph and ph.initialLift(gx, gy, d) or 0
          -- pre-rutted decal road: the terrain goes down under its dips (not flush any more)
          local dp = preDip and preDip[base + gx]
          if dp then lift = lift - dp; if lift < 0 then lift = 0 end end
          local nr = raw - d + lift
          if nr < clampRaw then
            P.shortfall[base + gx] = clampRaw - nr
            nr = clampRaw
          end
          local lo = low and P.lowDrawHeight(ph, gx, gy, raw, d, lift, nr)
          if lo then low[base + gx] = nr end
          tb:setHeightGrid(gx, gy, lo or nr)
          P.recordSink(base + gx, raw, lift, raw - d)
          if gx < bx0 then bx0 = gx end
          if gx > bx1 then bx1 = gx end
          if gy < by0 then by0 = gy end
          if gy > by1 then by1 = gy end
          P.markLowered(gx, gy)
        end
      end
    end
  end
  if P.sinkCount > 0 then
    P.sinkBox = { bx0, by0, bx1, by1 }
    P.updateGrid(bx0, by0, bx1, by1)
    if low and next(low) then
      local nLow = 0
      for idx, hz in pairs(low) do
        tb:setHeightGrid(idx % S, floor(idx / S), hz)
        P.lowDrawn[idx] = true
        nLow = nLow + 1
      end
      ph.physicsOnlyUpdate()
      P.stats.lowDrawn = nLow
    end
  else
    P.sinkBox = nil
  end
  sinkApplied = true
  P.stats.sinkMs = t0:stopAndReset()
  P.stats.sunkVertices = P.sinkCount
  log('I', logTag, sfmt('sink pass: %d vertices lowered in %.1f ms', P.sinkCount, P.stats.sinkMs))
end

function P.restoreTerrain()
  if not sinkApplied or not ter then sinkApplied = false; return end
  if ter.K > 1 then
    P.coarseRestore()
    log('I', logTag, 'terrain restored (coarse)')
    sinkApplied, P.sinkBox = false, nil
    return
  end
  local tb = ter.tb
  local S = ter.size
  for k = 0, P.sinkCount - 1 do
    local i = P.sinkIdx[k]
    tb:setHeightGrid(i % S, floor(i / S), P.sinkRaw[k])
  end
  P.lowDrawn, P.lowSoon = {}, {}
  if P.sinkBox then P.updateGrid(P.sinkBox[1], P.sinkBox[2], P.sinkBox[3], P.sinkBox[4]) end
  log('I', logTag, sfmt('terrain restored (%d vertices)', P.sinkCount))
  P.sinkCount = 0
  sinkApplied = false
  P.pre, preV, preDip, preOff = nil, nil, nil, nil
  P.shortfall = {}
  P.sinkBox = nil
end

-- A tile leaves with its ruts (region shift): frozen tiles as on release, active ones drop
-- their mesh and data; the ring makes them again from the new terrain data if a vehicle
-- is still on them.
function P.dropTile(t)
  if t.state == 'frozen' then P.releaseFrozen(t); return end
  local sk = P.sectorKeyOfTile(t.tx, t.ty)
  if P.act[t.key] then
    P.act[t.key] = nil
    P.activeCount = P.activeCount - 1
  end
  t.relaxing = false
  local tm = P.mod('tileMesh')
  if t.obj then tm.deferRelease(t.obj); t.obj = nil end
  tm.dropSpare(t)
  tiles[t.key] = nil
  local ovc = P.overlayClear
  if ovc then ovc(t.x0, t.y0, t.x0 + TILE, t.y0 + TILE) end
  local fm = P.mod('farMesh')
  if fm then fm.markDirty(sk) end
  P.notifyVehiclesDrop(t.key)
  P.changedTiles[t.key] = true
  if P.liftOn and t.rutted then P.markFloor(t, 'reset') end
  P.markNeighboursDirty(t)
end

-- Move the region to be centred on world point (fx, fy). The overlap keeps its sunk
-- vertices (with their rut floor) and tiles; vertices that leave get their original height
-- back, vertices that enter are sunk; vertices whose depth changed (the old and new region
-- borders feather the mud out) are redone. Tiles not inside the stable box (both regions,
-- feather reach inside their borders) are dropped with their ruts: they are at least
-- size / 2 - shiftAt from the player. One terrain update for all height writes (with the
-- heavy floor at full lift undug mud is not lowered, so there are only the rutted ones).
-- c: the new region's data when loaded beforehand (P.updateRegion), else loaded here.
function P.shiftRegion(fx, fy, c)
  P.reg.cx, P.reg.cy = fx, fy
  local t0 = newTimer()
  if not c then
    local x0, y0, x1, y1 = P.regionBox(fx, fy)
    if x0 == regX0 and y0 == regY0 and x1 == regX1 and y1 == regY1 then return end
    c = P.loadRegion(x0, y0, x1, y1)
  end
  local x0, y0, x1, y1 = c.x0, c.y0, c.x1, c.y1
  local ox0, oy0, ox1, oy1 = regX0, regY0, regX1, regY1
  local loadMs = t0:stopAndReset()
  if ter.K > 1 then return P.shiftCoarse(fx, fy, c, { ox0, oy0, ox1, oy1 }, t0, loadMs) end

  local oN, oIdx, oRaw, oLift, oLift0, oBase = P.sinkCount, P.sinkIdx, P.sinkRaw, P.sinkLift, P.sinkLift0, P.sinkBase
  local oShort, oLow = P.shortfall, P.lowDrawn
  P.setRegion(c)
  P.sinkCount, P.sinkCapacity = 0, 0
  P.sinkIdx, P.sinkRaw, P.sinkLift, P.sinkLift0, P.sinkBase = nil, nil, nil, nil, nil
  P.shortfall = {}
  P.lowDrawn = {}
  P.loweredSectors = {}
  -- old sink record -> new one (-1: gone or redone), for the physics floor queue
  local map = ffi.new('int32_t[?]', max(1, oN))
  ffi.fill(map, max(1, oN) * 4, 255)

  local tb, S = ter.tb, ter.size
  local clampRaw = ter.clampRaw
  local ph = P.liftOn and P.mod('physics') or nil
  local low = (ph and ph.lowDrawCluster) and {} or nil
  local wx0, wy0, wx1, wy1 = huge, huge, -huge, -huge
  local bx0, by0, bx1, by1 = huge, huge, -huge, -huge
  local nKept, nNew, nGone, nWrites = 0, 0, 0, 0
  local span = TS * SEC
  local zx0, zx1, zy0, zy1 = -1, -2, -1, -2
  if zoneBox then
    zx0 = floor((zoneBox[1] - ter.ox) / ter.sq) - 1; zx1 = ceil((zoneBox[3] - ter.ox) / ter.sq) + 1
    zy0 = floor((zoneBox[2] - ter.oy) / ter.sq) - 1; zy1 = ceil((zoneBox[4] - ter.oy) / ter.sq) + 1
  end
  -- an old record leaves: original height back where it differs (rut floor, vanilla sink)
  local function restore(k)
    local hz = oBase[k] + oLift[k]
    if hz < clampRaw then hz = clampRaw end
    local raw = oRaw[k]
    if abs(hz - raw) > 1e-4 then
      local i = oIdx[k]
      local gx, gy = i % S, floor(i / S)
      tb:setHeightGrid(gx, gy, raw)
      nWrites = nWrites + 1
      if gx < wx0 then wx0 = gx end
      if gx > wx1 then wx1 = gx end
      if gy < wy0 then wy0 = gy end
      if gy > wy1 then wy1 = gy end
    end
    nGone = nGone + 1
  end
  local p = 0
  for gy = y0, y1 do
    local zoneRow = gy >= zy0 and gy <= zy1
    local base = gy * S
    local db = (gy - y0) * regW - x0
    local prev = -10
    for gx = x0, x1 do
      local idx = base + gx
      while p < oN and oIdx[p] < idx do restore(p); p = p + 1 end
      local old = nil
      if p < oN and oIdx[p] == idx then old = p; p = p + 1 end
      local d = 0
      if dist[db + gx] > TOUCH or (zoneRow and gx >= zx0 and gx <= zx1) then d = depthAt(gx, gy) end
      if d > 0 then
        if old and abs((oRaw[old] - oBase[old]) - d) < 1e-4 then
          P.recordSink(idx, oRaw[old], oLift0[old], oBase[old])
          P.sinkLift[P.sinkCount - 1] = oLift[old]
          map[old] = P.sinkCount - 1
          local sf = oShort[idx]
          if sf then P.shortfall[idx] = sf end
          if oLow[idx] then P.lowDrawn[idx] = true end
          nKept = nKept + 1
        else
          local raw = old and oRaw[old] or tb:getHeightGrid(gx, gy)
          local cur = raw
          if old then
            cur = oBase[old] + oLift[old]
            if cur < clampRaw then cur = clampRaw end
          end
          local lift = ph and ph.initialLift(gx, gy, d) or 0
          local nr = raw - d + lift
          if nr < clampRaw then
            P.shortfall[idx] = clampRaw - nr
            nr = clampRaw
          end
          local lo = low and P.lowDrawHeight(ph, gx, gy, raw, d, lift, nr)
          if lo then low[idx] = nr end
          if lo or oLow[idx] or abs(nr - cur) > 1e-4 then
            tb:setHeightGrid(gx, gy, lo or nr)
            nWrites = nWrites + 1
            if gx < wx0 then wx0 = gx end
            if gx > wx1 then wx1 = gx end
            if gy < wy0 then wy0 = gy end
            if gy > wy1 then wy1 = gy end
          end
          P.recordSink(idx, raw, lift, raw - d)
          nNew = nNew + 1
        end
        if gx < bx0 then bx0 = gx end
        if gx > bx1 then bx1 = gx end
        if gy < by0 then by0 = gy end
        if gy > by1 then by1 = gy end
        -- the sectors of a run of vertices in a row only change at sector edges
        local m = gx % span
        if gx ~= prev + 1 or m <= 1 then P.markLowered(gx, gy) end
        prev = gx
      elseif old then
        restore(old)
      end
    end
  end
  while p < oN do restore(p); p = p + 1 end
  P.sinkBox = P.sinkCount > 0 and { bx0, by0, bx1, by1 } or nil
  local sinkMs = t0:stopAndReset()
  if nWrites > 0 then P.updateGrid(wx0, wy0, wx1, wy1) end
  -- low-drawn vertices get their floor back for physics only (as in the sink pass)
  if low and next(low) then
    for idx, hz in pairs(low) do
      tb:setHeightGrid(idx % S, floor(idx / S), hz)
      P.lowDrawn[idx] = true
    end
    ph.physicsOnlyUpdate()
  end
  local nLow = 0
  for _ in pairs(P.lowDrawn) do nLow = nLow + 1 end
  P.stats.lowDrawn = nLow
  local gridMs = t0:stopAndReset()
  if ph and ph.remapRecords then ph.remapRecords(map, oN) end

  P.shiftTail(fx, fy, { ox0, oy0, ox1, oy1 }, { x0, y0, x1, y1 }, 0, t0, loadMs, sinkMs, gridMs,
    sfmt('%d kept, %d new, %d gone, %d height writes', nKept, nNew, nGone, nWrites))
end

-- Coarse terrain shift: the real vertices' lowering of the new region in place of the
-- per-vertex sink records (no rut floor to keep).
function P.shiftCoarse(fx, fy, c, ob, t0, loadMs)
  P.setRegion(c)
  P.regionData = c
  local n = P.coarseSink(c)
  local sinkMs = t0:stopAndReset()
  -- a real vertex's lowering depends on the mud within K virtual squares of it
  P.shiftTail(fx, fy, ob, { c.x0, c.y0, c.x1, c.y1 }, 2 * ter.K, t0, loadMs, sinkMs, 0,
    sfmt('%d real vertices lowered, %d height writes (coarse)', P.stats.sunkVertices, n))
end

-- After a shift: tiles and sectors outside the stable box (inside both regions, the
-- feather reach plus extra squares from their borders) go; roads follow the soft ground.
function P.shiftTail(fx, fy, ob, nb, extra, t0, loadMs, sinkMs, gridMs, what)
  local m = ceil(distCap / 3) + 2 + extra
  local sx0, sy0 = max(ob[1], nb[1]) + m, max(ob[2], nb[2]) + m
  local sx1, sy1 = min(ob[3], nb[3]) - m, min(ob[4], nb[4]) - m
  local drop = {}
  for _, t in pairs(tiles) do
    if t.gx0 < sx0 or t.gy0 < sy0 or t.gx0 + TS > sx1 or t.gy0 + TS > sy1 then drop[#drop + 1] = t end
  end
  for _, t in ipairs(drop) do P.dropTile(t) end
  P.emptyTiles = {}
  tclear(P.frameVertexCache)
  P.mudBounds, P.boundsT = nil, 0
  local fm = P.mod('farMesh')
  if fm and fm.markDirtyOutside then fm.markDirtyOutside(sx0, sy0, sx1, sy1) end
  local tileMs = t0:stopAndReset()

  -- roads: soft ground moved with the region
  local mode = P.roadMode()
  if mode == 'off' or mode == 'shader' then P.coverRoads(true, true) end
  local ovr = P.mod('overlay')
  if ovr and mode == 'shader' and ovr.restartRoads then ovr.restartRoads() end
  local rcp = P.mod('roadCopy')
  if rcp and mode == 'copy' and rcp.isEnabled and rcp.isEnabled() then rcp.stop(); pcall(rcp.start, M) end
  local dec = P.mod('decals')
  if dec and mode == 'overlay' and dec.isEnabled and dec.isEnabled() then dec.stop(true); pcall(dec.start, M) end
  if mode == 'drape' and not P.reg.drapeWarned then
    P.reg.drapeWarned = true
    log('W', logTag, 'region mode: decal roads stay draped as at start (roads.mode drape)')
  end
  local roadMs = t0:stop()

  local st = P.stats
  st.regionShifts = (st.regionShifts or 0) + 1
  if ter.K == 1 then st.sunkVertices = P.sinkCount end
  local total = loadMs + sinkMs + gridMs + tileMs + roadMs
  st.regionShiftMs = total
  st.regionShiftMaxMs = max(st.regionShiftMaxMs or 0, total)
  local bg = P.reg.coMs and sfmt(', loaded before in %d frames, %.0f ms', P.reg.coFrames, P.reg.coMs) or ''
  P.reg.coMs = nil
  log('I', logTag, sfmt('region moved to %.0f, %.0f: %s, %d tiles dropped; '
    .. '%.0f ms (layers + distance %.0f, sink %.0f, terrain update %.0f, tiles %.0f, roads %.0f)%s',
    fx, fy, what, #drop, total, loadMs, sinkMs, gridMs, tileMs, roadMs, bg))
end

-- twice a second: recentre the region once the player is shiftAt m off its centre (or
-- outside it, after a teleport)
-- The new region's layer map and distance field load in a coroutine, region.loadBudgetMs
-- per frame (nothing of the current region changes meanwhile); the switch itself (sink
-- records, height writes, tiles) runs in one frame.
function P.regionFail(err)
  P.reg.failed, P.reg.co = true, nil
  P.stats.lastError = 'region shift: ' .. tostring(err)
  log('E', logTag, 'region shift failed, region stays: ' .. tostring(err))
end
function P.updateRegion(dtReal)
  local r = P.reg
  if not r or not r.on or r.failed then return end
  if not r.co then
    r.t = (r.t or 0) - (dtReal or 0)
    if r.t > 0 then return end
    r.t = tonumber(cfg.region.checkEvery) or 0.5
    if P.drape then return end
    local fx, fy = P.regionFocus()
    local gx, gy = (fx - ter.ox) / ter.sq, (fy - ter.oy) / ter.sq
    local outside = gx < regX0 or gx > regX1 or gy < regY0 or gy > regY1
    if not outside and max(abs(fx - r.cx), abs(fy - r.cy)) <= (tonumber(cfg.region.shiftAt) or 500) then return end
    local x0, y0, x1, y1 = P.regionBox(fx, fy)
    if x0 == regX0 and y0 == regY0 and x1 == regX1 and y1 == regY1 then r.cx, r.cy = fx, fy; return end
    r.fx, r.fy = fx, fy
    r.co = coroutine.create(function() return P.loadRegion(x0, y0, x1, y1) end)
    r.coFrames, r.coMs = 0, 0
    r.coBudget = tonumber(cfg.region.loadBudgetMs) or 4
  end
  r.coT = newTimer()
  local ok, c = coroutine.resume(r.co)
  r.coFrames, r.coMs = r.coFrames + 1, r.coMs + r.coT:stop()
  if not ok then return P.regionFail(c) end
  if coroutine.status(r.co) ~= 'dead' then return end
  r.co = nil
  local okS, err = pcall(P.shiftRegion, r.fx, r.fy, c)
  if not okS then P.regionFail(err) end
end
M.shiftRegionForTests = function(x, y) return P.shiftRegion(x, y) end
-- region mode is loading the next area (GUI status light)
function M.regionLoading() return P.reg ~= nil and P.reg.co ~= nil end
function M.regionMode() return P.reg ~= nil and P.reg.on == true end

-------------------------------------------------------------------------------
-- materials
-------------------------------------------------------------------------------
-- Create a Material unless one with this name exists. fields: list of {name, value,
-- stage} (stage = material layer index, default 0).
function M.createMaterial(name, fields)
  local m = scenetree.findObject(name)
  if m then
    if P.ownedMaterials[name] == nil then P.ownedMaterials[name] = false end
    return m
  end
  m = createObject('Material')
  if not m then return nil end
  m:setField('mapTo', 0, name)
  for _, f in ipairs(fields) do
    if f[2] ~= nil and f[2] ~= '' then m:setField(f[1], f[3] or 0, tostring(f[2])) end
  end
  m.canSave = false
  m:registerObject(name)
  P.ownedMaterials[name] = true
  return m
end

-- BeamNG picks the texture colour space from the file name (*.color.* = sRGB).
-- Copy uncoloured base maps once per level so object materials read them as sRGB.
-- A *.color.<ext>.link file in the user folder that points at the original map.
-- Same format the engine's asset deduplicator writes (editor/assetDeduplicator.lua:90,
-- FS:isLinkFile). No 100 MB copy; whether the texture loader takes the colour space from
-- the link name is checked in game (the log says which method is used).
function P.srgbLink(path, dst)
  local ok = pcall(function()
    jsonWriteFile(dst .. '.link', { path = path, type = 'normal' }, true)
  end)
  return ok and FS.isLinkFile ~= nil and FS:isLinkFile(dst)
end

function P.srgbCopy(path)
  if not path or path == '' then return path end
  local method = cfg.materials.srgbMethod or 'copy'
  if method == 'off' or path:lower():find('.color.', 1, true) then return path end
  local base, ext = path:match('([^/\\]+)%.([^%./\\]+)$')
  if not base then return path end
  local dir = '/temp/deepnode/' .. tostring(P.levelName)
  local dst = dir .. '/' .. base .. '.color.' .. ext
  local srcSize = FS.fileSize and FS:fileSize(path) or nil
  local function good()
    if not FS:fileExists(dst) then return false end
    if FS.isLinkFile and FS:isLinkFile(dst) then return true end
    return not srcSize or not FS.fileSize or FS:fileSize(dst) == srcSize
  end
  if good() then return dst end
  pcall(function() FS:directoryCreate(dir, true) end)
  local how = nil
  if method == 'link' then
    if P.srgbLink(path, dst) then how = 'link' end
  else
    pcall(function() FS:copyFile(path, dst) end)
    if good() then
      how = 'FS:copyFile'
    else
      -- byte copy through the game's file system (io.open reads mods and zips and
      -- writes into the user folder), 4 MB at a time
      pcall(function()
        local fi = io.open(path, 'rb')
        if not fi then return end
        local fo = io.open(dst, 'wb')
        if not fo then fi:close(); return end
        local guard = 0
        while guard < 10000 do
          guard = guard + 1
          local chunk = fi:read(4194304)
          if not chunk or #chunk == 0 then break end
          fo:write(chunk)
        end
        fi:close()
        fo:close()
      end)
      if good() then
        how = 'io copy'
      elseif P.srgbLink(path, dst) then
        how = 'link (copies failed)'
      end
    end
  end
  if how then
    log('I', logTag, sfmt('sRGB copy of %s -> %s (%s, %.1f MB)', path, dst, how, (srcSize or 0) / 1048576))
    return dst
  end
  log('W', logTag, 'could not make an sRGB copy of ' .. path .. '; colours may look washed out')
  return path
end

function P.createFallbackMaterial()
  M.createMaterial(P.FALLBACK_MAT, {
    { 'version', '1.5' },
    { 'baseColorFactor', '0.23 0.17 0.11 1' },
    { 'roughnessFactor', '0.85' },
    { 'metallicFactor', '0' },
    { 'castShadows', '0' },
  })
end

-- terrain material field, '' when empty or "0" (unset texture slots read "0")
function P.texField(m, name)
  local v = P.mtlField(m, name)
  if v == '0' then return '' end
  if v ~= '' and not P.terTexFits(v, name) then
    P.terTexDropped = P.terTexDropped or {}
    P.terTexDropped[#P.terTexDropped + 1] = name .. ' ' .. v
    return ''
  end
  return v
end

-- Pixel size of a PNG or DDS from its header (nil when unknown)
P.texDimCache = {}
function P.texDims(path)
  local c = P.texDimCache[path]
  if c ~= nil then return c[1], c[2] end
  local w, h = nil, nil
  local f = io.open(path, 'rb')
  local head = f and f:read(24)
  if f then f:close() end
  if head and #head >= 24 then
    if head:sub(2, 4) == 'PNG' then
      w = ((byte(head, 17) * 256 + byte(head, 18)) * 256 + byte(head, 19)) * 256 + byte(head, 20)
      h = ((byte(head, 21) * 256 + byte(head, 22)) * 256 + byte(head, 23)) * 256 + byte(head, 24)
    elseif head:sub(1, 4) == 'DDS ' then
      h = byte(head, 13) + byte(head, 14) * 256 + byte(head, 15) * 65536 + byte(head, 16) * 16777216
      w = byte(head, 17) + byte(head, 18) * 256 + byte(head, 19) * 65536 + byte(head, 20) * 16777216
    end
  end
  P.texDimCache[path] = { w, h }
  return w, h
end

-- The terrain draws a layer texture only when its size is the one its slot (base, macro,
-- detail) declares in the level's TerrainMaterialTextureSet; others are left out (log:
-- "dont have required size of ... declared in TerrainMaterialTextureSet"). huge_desert's
-- t_sand_nm (2048) as normal detail (1024 slot): the terrain drew only the macro normal,
-- the mud drew the detail one too and looked different. Unknown sizes count as fitting.
function P.terTexFits(path, field)
  local set = P.terTexSet
  if set == nil then
    set = false
    local tb = ter and ter.tb
    local okN, n = pcall(function() return tb and tostring(tb:getField('materialTextureSet', 0) or '') end)
    local o = okN and n and n ~= '' and scenetree.findObject(n)
    if o then
      set = {}
      for _, k in ipairs({ 'base', 'detail', 'macro' }) do
        local okF, v = pcall(function() return tostring(o:getField(k .. 'TexSize', 0) or '') end)
        local a, b = (okF and v or ''):match('^%s*(%d+)%s+(%d+)')
        if a then set[k] = { tonumber(a), tonumber(b) } end
      end
    end
    P.terTexSet = set
  end
  if not set then return true end
  local slot = field:find('Base', 1, true) and 'base' or (field:find('Macro', 1, true) and 'macro')
    or (field:find('Detail', 1, true) and 'detail') or nil
  local want = slot and set[slot]
  if not want then return true end
  local w, h = P.texDims(path)
  if not w then return true end
  return w == want[1] and h == want[2]
end

-- Tyre lump material of a soft layer: the layer's own patch textures (so mud on the
-- tyres is the mud the tyre drove through), darker by the kind's `wet` factor, with a
-- fixed roughness (wet mud is glossy, sand matte) and no roughness/AO maps.
P.clodMatNames = {}
function P.createClodMaterial(e, L, fields, tint)
  local ks = cfg.clods.kinds or {}
  local K = ks[L.kind or 'mud'] or ks.mud or {}
  local wet = tonumber(K.wet) or 0.7
  local cf = {}
  local hasBase = false
  for _, f in ipairs(fields) do
    local n = f[1]
    if n == 'baseColorMap' then hasBase = true end
    if n ~= 'baseColorFactor' and n ~= 'roughnessMap' and n ~= 'roughnessFactor' and n ~= 'ambientOcclusionMap' then
      cf[#cf + 1] = f
    end
  end
  if not hasBase then return end -- no texture: the lumps keep the generic clod material
  cf[#cf + 1] = { 'baseColorFactor', sfmt('%g %g %g 1', (tint[1] or 1) * wet, (tint[2] or 1) * wet, (tint[3] or 1) * wet) }
  cf[#cf + 1] = { 'roughnessFactor', sfmt('%g', tonumber(K.roughness) or 0.4) }
  local name = sfmt('deepnode_clod_%s_L%d', tostring(P.levelName), e)
  if M.createMaterial(name, cf) then P.clodMatNames[e] = name end
end

-- lump material and UV mapping of soft layer e (nil when the layer has none)
function M.clodMaterial(e)
  local n = e and P.clodMatNames[e]
  if not n then return nil end
  local uv = P.matUV[e]
  return n, uv and uv.size or 4
end

-- soft layer index and kind under a world point (zones: the zone layer, mud)
function M.mudLayerAt(x, y)
  if not ter then return nil, 'mud' end
  local gx, gy = floor((x - ter.ox) / ter.sq + 0.5), floor((y - ter.oy) / ter.sq + 0.5)
  local e = layerAt(gx, gy)
  if layerSoft[e] == 0 then
    e = layerAt(gx - 1, gy)
    if layerSoft[e] == 0 then e = layerAt(gx, gy - 1) end
    if layerSoft[e] == 0 then e = P.zoneMat end
  end
  local L = layers[e]
  return e, (L and L.soft and L.kind) or 'mud'
end

-- Patch material of each soft layer, built to read like the terrain shader
-- (shaders/common/terrain/terrain.h.hlsl, calculateValue):
--   colour    = base + (macro * 2 - 1) * macroStrength + (detail * 2 - 1) * detailStrength
--   roughness, AO: the same with their own maps and strengths
--   normal    = base normal, blended towards the macro and then the detail normal
-- The base map spans baseColorBaseTexSize metres with V flipped (fixBaseCoords); macro
-- and detail tile every *TexSize metres, not flipped. An object material layer reads
--   colour = factor * saturate(map + (detailMap * 2 - 1) * detailStrength)
-- (shaders/common/material/shadergen/defaultMat.hlsl, blendDetail) and later layers
-- blend in by their opacity. Layer 0 has the macro as its detail map, layer 1 the detail map
-- at terrain strength / opacity. The detail UVs are the base UVs times detailScale; a negative
-- V scale undoes the base flip (else the detail, e.g. sand ripples, is mirrored).
-- The terrain fades the detail with distance (terrain.h.hlsl calculateStrenth): layer 1's
-- opacity follows it through P.fadeTexture. The macro (slow fade) is taken at materials.viewDistance.
function P.terrainStrength(s0, s1, dist, atten, d)
  if not s1 or #dist < 4 then return s0 end
  local function sat(a, b) return b > a and clamp((d - a) / (b - a), 0, 1) or (d > a and 1 or 0) end
  local nf, mf, ff = sat(dist[1], dist[2]), sat(dist[2], dist[3]), sat(dist[3], dist[4])
  local a0, a1 = 1 - (atten[1] or 0), 1 - (atten[2] or 0)
  local n = s0 * (a0 + (1 - a0) * nf)
  local f = s1 * (1 + (a1 - 1) * ff)
  return n + (f - n) * mf
end

-- Distance fade as a texture: every mip level is one flat value, so the mip the GPU picks
-- (texel size against pixel size) turns the distance into an opacity, per pixel. As the
-- layer's opacityDetailMap (strength 1) it multiplies the opacity by 2 x its value.
-- tile: metres per repeat; fade(d) -> 0..1. DXT1, written once per content (the name holds
-- the values: a texture file a live material uses must never be rewritten).
-- shortcut: mips are matched to the resolution at start and a 60 degree view, fix when upscaling shows a wrong fade
P.FADE_SIZE = 1024
function P.fadeLevels(tile, fade, height)
  local lv, size, m = {}, P.FADE_SIZE, 0
  local d0 = 2 * tile / size * height / (2 * math.tan(math.rad(30))) -- 2: the game samples one mip sharper (measured)
  while size >= 1 do
    lv[#lv + 1] = floor(clamp(fade(d0 * 2 ^ m), 0, 1) * 0.5 * 93 + 0.5) -- DXT1 red: 31 steps x 3
    size, m = size / 2, m + 1
  end
  return lv
end

function P.fadeDDS(lv)
  local function le(...)
    local o = {}
    for i, v in ipairs({ ... }) do
      o[i] = string.char(v % 256, floor(v / 256) % 256, floor(v / 65536) % 256, floor(v / 16777216) % 256)
    end
    return table.concat(o)
  end
  local S = P.FADE_SIZE
  local out = { 'DDS ', le(124, 0xA1007, S, S, S * S / 2, 0, #lv), string.rep('\0', 44), le(32, 4), 'DXT1', string.rep('\0', 20),
    le(0x401008, 0, 0, 0, 0) }
  for i, v in ipairs(lv) do
    local r = min(floor(v / 3), 30)
    local c0, c1 = (r + 1) * 0x841, r * 0x841 -- grey 5:6:5, c0 > c1: thirds between them
    local idx = ({ [0] = 0x55, [1] = 0xFF, [2] = 0xAA, [3] = 0 })[v - 3 * r]
    local block = string.char(c0 % 256, floor(c0 / 256), c1 % 256, floor(c1 / 256), idx, idx, idx, idx)
    out[#out + 1] = string.rep(block, max(1, S / 2 ^ (i + 1)) ^ 2)
  end
  return table.concat(out)
end

function P.fadeTexture(tile, fade)
  local ok, vm = pcall(function() return GFXDevice.getVideoMode() end)
  local lv = P.fadeLevels(tile, fade, ok and vm and tonumber(vm.height) or 1080)
  local path = '/temp/deepnode/fade_' .. table.concat(lv, '_') .. '.data.dds'
  if not FS:fileExists(path) then
    pcall(function() FS:directoryCreate('/temp/deepnode', true) end)
    local f = io.open(path, 'wb')
    if not f then return nil end
    f:write(P.fadeDDS(lv))
    f:close()
  end
  return path
end

function P.terrainLayerMaps(m)
  local function tex(name) return P.texField(m, name) end
  local function num(name) return tonumber(P.mtlField(m, name)) or 0 end
  -- strengths: the terrain shader gets them packed as 0..1 (terrain.h.hlsl unpackFloat4N):
  -- huge_desert's normalDetailStrength 8 draws as 1 on the terrain, unclamped it made the
  -- mud's normals 16x and the patch looked rough and dark
  local function nums(name)
    local o = {}
    for v in tostring(P.mtlField(m, name) or ''):gmatch('[-%d%.eE+]+') do o[#o + 1] = tonumber(v) end
    return o
  end
  local vd = tonumber(cfg.materials.viewDistance) or 10
  local function at(name, def, d)
    local v = nums(name)
    if not v[1] then return def end
    local k = name:find('Macro') and 'macro' or 'detail'
    return P.terrainStrength(clamp(v[1], 0, 1), v[2] and clamp(v[2], 0, 1), nums(k .. 'Distances'), nums(k .. 'DistAtten'), d)
  end
  -- detail strengths at the distance where the detail is strongest; fade(d) = share of it at d
  local fadeBy, peak, peakD = nil, 0, vd
  for _, name in ipairs({ 'baseColorDetailStrength', 'normalDetailStrength' }) do
    for i = -1, 8 do
      local s = at(name, 0, 2 ^ i)
      if s > peak + 1e-6 then fadeBy, peak, peakD = name, s, 2 ^ i end
    end
    if fadeBy then break end
  end
  local cut = min(250, nums('detailDistances')[4] or 250) -- terrainImpl.hlsl useMacroDetail
  local function near(name, def) return at(name, def, name:find('Macro') and vd or peakD) end
  local r = {
    base = tex('baseColorBaseTex'), baseSize = num('baseColorBaseTexSize'),
    detail = tex('baseColorDetailTex'), detailSize = num('baseColorDetailTexSize'), detailStr = near('baseColorDetailStrength', nil),
    macro = tex('baseColorMacroTex'), macroSize = num('baseColorMacroTexSize'), macroStr = near('baseColorMacroStrength', 0),
    nrm = tex('normalBaseTex'), nrmDetail = tex('normalDetailTex'), nrmDetailSize = num('normalDetailTexSize'),
    nrmDetailStr = near('normalDetailStrength', nil), nrmMacro = tex('normalMacroTex'), nrmMacroSize = num('normalMacroTexSize'),
    nrmMacroStr = near('normalMacroStrength', 0),
    rough = tex('roughnessBaseTex'), roughDetail = tex('roughnessDetailTex'), roughDetailStr = near('roughnessDetailStrength', 0),
    roughMacro = tex('roughnessMacroTex'), roughMacroStr = near('roughnessMacroStrength', 0),
    ao = tex('aoBaseTex'), aoDetail = tex('aoDetailTex'), aoDetailStr = near('aoDetailStrength', 0),
    aoMacro = tex('aoMacroTex'), aoMacroStr = near('aoMacroStrength', 0),
    fade = function(d)
      if not fadeBy then return 1 end
      return d < cut and at(fadeBy, 0, d) / peak or 0
    end,
  }
  return r
end

function P.createLayerMaterials()
  P.terTexSet, P.terTexDropped = nil, nil
  P.matNames = {}
  P.matUV = {}
  P.clodMatNames = {}
  local maxBase = 0
  local mc = cfg.materials
  for e, L in pairs(layers) do
    if L.soft then
      local m = L.mtl
      local name = sfmt('deepnode_%s_L%d', tostring(P.levelName), e)
      local t = P.terrainLayerMaps(m)
      -- The terrain shader's *TexSize values count heightmap squares, not metres
      -- (terrainImpl.hlsl: uv = terrainUv * layerSize, then uv / size): on Johnson Valley
      -- (0.75 m squares) the 4096 base map spans the 3072 m terrain. Spanning it over
      -- 4096 m put the base map's dark patches in the wrong places.
      local sq = ter.realSq
      t.macroSize = (t.macroSize or 0) * sq
      local base, bsize = t.base, t.baseSize * sq
      local detail, dsize = t.detail, t.detailSize * sq
      local dstr = t.detailStr or mc.defaultDetailStrength or 0.5
      local nrmDStr = clamp(t.nrmDetailStr or mc.defaultNormalDetailStrength or 0.8, 0, 1)
      if base == '' then
        -- legacy (v1) terrain material
        base = m.getDiffuseMap and tostring(m:getDiffuseMap() or '') or ''
        bsize = m.getDiffuseSize and tonumber(m:getDiffuseSize()) or bsize
        detail = m.getDetailMap and tostring(m:getDetailMap() or '') or ''
        dsize = m.getDetailSize and tonumber(m:getDetailSize()) or dsize
        dstr = m.getDetailStrength and tonumber(m:getDetailStrength()) or dstr
        t.nrm = m.getNormalMap and tostring(m:getNormalMap() or '') or ''
        t.nrmDetail, t.rough, t.ao, t.macro, t.nrmMacro, t.roughMacro, t.aoMacro, t.roughDetail, t.aoDetail = '', '', '', '', '', '', '', '', ''
      end
      if dsize <= 0 then dsize = mc.defaultDetailSize or 2 end
      local uvBase = true
      if mc.baseSizeFrom ~= 'layer' or bsize <= 0 then bsize = ter.worldSize end
      if base == '' and detail ~= '' then
        -- detail-only layer (spinMud): tile the detail texture as the colour map
        base, bsize, detail, uvBase = detail, dsize, '', false
      end
      if uvBase and bsize > maxBase then maxBase = bsize end
      P.matUV[e] = { size = bsize, base = uvBase }
      local tint = mc.tint or { 1, 1, 1 }
      -- detail UV scale for a texture tiling every `size` m; V negated against the flipped
      -- base V (only when the base is in terrain UV)
      local function scale(size)
        local s = bsize / max(size, 0.01)
        return sfmt('%g %g', s, (uvBase and mc.flipV) and -s or s)
      end
      local useMacro = mc.macro ~= false and t.macro ~= '' and (t.macroSize or 0) > 0 and uvBase
      local useDetail = mc.useDetail and detail ~= '' and dsize > 0
      local twoStages = useDetail
      -- Normals: the terrain lerps base -> macro (factor mF) -> detail (dF) (terrain.h.hlsl);
      -- an object layer scales its base normal by normalMapStrength and adds the detail normal
      -- (defaultMat.hlsl), then lerps to the next layer. Layer 0 = base and macro, layer 1 at
      -- opacity dF = the detail alone: the terrain's lerp (a dF outside 0.5..0.9 leaves a share
      -- of the base normal in layer 1, the colour strengths would clip at a lower opacity).
      local mF = (useMacro and t.nrmMacro ~= '') and (t.nrmMacroStr or 0) or 0
      local dF = (useDetail and t.nrmDetail ~= '') and nrmDStr or 0
      local op = clamp(dF, 0.5, 0.9)
      local fadeTex = useDetail and P.fadeTexture(dsize, t.fade) or nil
      -- strength factors: what the other layer's opacity takes away
      local kM = useDetail and 1 / (1 - op * (fadeTex and t.fade(mc.viewDistance or 10) or 1)) or 1
      local kD = 1 / op
      -- x 1.414: the terrain's decodeNormalBC5 takes z from the undecoded xy (0.707 when flat)
      local sM, sD = 1.414 * mF, 1.414 * min(1, dF * kD)
      local F = {}
      local function add(field, value, stage) F[#F + 1] = { field, value, stage or 0 } end
      local baseMap = base ~= '' and (uvBase and P.srgbCopy(base) or base) or nil
      local nst = twoStages and 2 or 1
      for st = 0, nst - 1 do
        if baseMap then
          add('baseColorMap', baseMap, st)
          add('baseColorFactor', sfmt('%g %g %g 1', tint[1] or 1, tint[2] or 1, tint[3] or 1), st)
        else
          add('baseColorFactor', '0.23 0.17 0.11 1', st)
        end
        local sB = 1.414 * (1 - mF) * (st == 0 and 1 or 1 - min(1, dF * kD))
        if t.nrm ~= '' and mc.normalMaps ~= false and sB > 0.01 then
          add('normalMap', t.nrm, st)
          add('normalMapStrength', sfmt('%g', sB), st)
        end
        local rOver = tonumber(mc.roughness) or -1
        if rOver >= 0 then
          add('roughnessFactor', sfmt('%g', rOver), st)
        elseif t.rough ~= '' then
          add('roughnessMap', t.rough, st)
        else
          add('roughnessFactor', '0.8', st)
        end
        if t.ao ~= '' and mc.aoMaps ~= false then add('ambientOcclusionMap', t.ao, st) end
        -- stage 0: macro; stage 1: detail
        local isMacro = st == 0
        local k = isMacro and kM or kD
        local dm = isMacro and (useMacro and t.macro or '') or detail
        if dm ~= '' then
          local str = isMacro and t.macroStr or dstr * (mc.detailStrength or 1)
          add('detailMap', dm, st)
          add('detailScale', scale(isMacro and t.macroSize or dsize), st)
          add('detailBaseColorMapStrength', sfmt('%g', str * k), st)
          local nd = isMacro and t.nrmMacro or t.nrmDetail
          if nd ~= '' and mc.normalMaps ~= false then
            add('detailNormalMap', nd, st)
            add('detailNormalMapStrength', sfmt('%g', isMacro and sM or sD), st)
          end
          local rd = isMacro and t.roughMacro or t.roughDetail
          if rd ~= '' and rOver < 0 and t.rough ~= '' then
            add('roughnessDetailMap', rd, st)
            add('detailRoughnessMapStrength', sfmt('%g', (isMacro and t.roughMacroStr or t.roughDetailStr) * k), st)
          end
          local ad = isMacro and t.aoMacro or t.aoDetail
          if ad ~= '' and t.ao ~= '' and mc.aoMaps ~= false then
            add('ambientOcclusionDetailMap', ad, st)
            add('detailAoMapStrength', sfmt('%g', (isMacro and t.aoMacroStr or t.aoDetailStr) * k), st)
          end
        end
        if st > 0 then
          add('opacityFactor', sfmt('%g', op), st)
          if fadeTex then
            add('opacityDetailMap', fadeTex, st)
            add('detailOpacityMapStrength', '1', st)
          end
        end
      end
      add('version', '1.5')
      add('castShadows', '0')
      add('translucent', '0')
      if twoStages then add('activeLayers', '2') end
      log('I', logTag, sfmt('patch material %s: base %s (%g m, %s), macro %s (%g m, %g), detail %s (%g m, %g)', name, base,
        P.matUV[e].size, P.matUV[e].base and 'terrain UV' or 'tiled', useMacro and t.macro or '-', t.macroSize or 0,
        t.macroStr or 0, useDetail and detail or '-', dsize, dstr))
      if M.createMaterial(name, F) then P.matNames[e] = name end
      -- tyre lumps: one plain layer (base + detail), see createClodMaterial
      local cf = {}
      for _, f in ipairs(F) do
        if (f[3] or 0) == 0 and f[1] ~= 'activeLayers' and f[1] ~= 'opacityFactor' then cf[#cf + 1] = { f[1], f[2] } end
      end
      P.createClodMaterial(e, L, cf, tint)
      -- source maps of the terrain colour (tyre coat colour, see P.initGroundColors)
      P.matUV[e].src = base
      P.matUV[e].macro, P.matUV[e].macroStr = useMacro and t.macro or '', t.macroStr or 0
      P.matUV[e].detail, P.matUV[e].detailStr = useDetail and detail or '', dstr * (mc.detailStrength or 1)
    end
  end
  P.baseSize = maxBase > 0 and maxBase or ter.worldSize
  if P.terTexDropped then
    log('I', logTag, 'terrain textures the terrain leaves out (size not as in its texture set), left out of the mud too: '
      .. table.concat(P.terTexDropped, ', '))
  end
end

-- GPU ruts (deepnode_gpuTiles, tiles.gpu): the soft layers' terrain maps as the terrain shader
-- reads them (sizes in heightmap squares, strengths and distances raw)
function P.gpuLayer(L)
  local m = L.mtl
  local function nums(name, n, def)
    local o = {}
    for v in P.mtlField(m, name):gmatch('[-%d%.eE+]+') do o[#o + 1] = tonumber(v) end
    for i = 1, n do o[i] = o[i] or def[i] end
    return o
  end
  local function str(name) -- packed as 0..1 on the terrain
    local o = nums(name, 1, { 0 })
    return clamp(o[1], 0, 1), clamp(o[2] or o[1], 0, 1)
  end
  local function kind(k, def, srgb)
    local r = { tex = {}, size = {}, def = def, srgb = srgb }
    for i, part in ipairs({ 'Base', 'Macro', 'Detail' }) do
      r.tex[i] = P.texField(m, k .. part .. 'Tex')
      r.size[i] = tonumber(P.mtlField(m, k .. part .. 'TexSize')) or 0
      if r.size[i] <= 0 then r.tex[i] = '' end
    end
    local a, b = str(k .. 'MacroStrength')
    local c, d = str(k .. 'DetailStrength')
    r.str = { a, b, c, d }
    return r
  end
  local g = { color = kind('baseColor', 0, true), normal = kind('normal', 0.5), rough = kind('roughness', 0.9), ao = kind('ao', 0.5),
    macroDist = nums('macroDistances', 4, { 0, 0, 0, 0 }), detailDist = nums('detailDistances', 4, { 0, 0, 0, 0 }),
    tint = cfg.materials.tint or { 1, 1, 1 } }
  -- the terrain samples roughness with the normal maps' sizes and AO with the colour maps' (terrainImpl.hlsl)
  for i = 1, 3 do
    if g.normal.size[i] > 0 then g.rough.size[i] = g.normal.size[i] end
    if g.color.size[i] > 0 then g.ao.size[i] = g.color.size[i] end
  end
  local a, b = nums('macroDistAtten', 2, { 0, 0 }), nums('detailDistAtten', 2, { 0, 0 })
  g.att = { a[1], a[2], b[1], b[2] }
  if g.color.tex[1] == '' then return nil end -- old (v1) terrain material
  -- layer means for the reflections: base + strength x (map - 0.5) x 2 of every map
  local function mean(q, def)
    local v = def
    for i = 1, 3 do
      local bmp = q.tex[i] ~= '' and M.loadBitmap(q.tex[i])
      local _, raw = nil, nil
      if bmp then _, raw = P.bitmapMean(bmp, 32) end
      if raw then v = i == 1 and raw[1] or clamp(v + (raw[1] * 2 - 1) * q.str[i == 2 and 1 or 3], 0, 1) end
    end
    return v
  end
  g.meanRough, g.meanAO = mean(g.rough, 0.9), mean(g.ao, 0.5)
  M.releaseBitmaps()
  return g
end

function P.startGpu()
  local g, tm = P.mod('gpuTiles'), P.mod('tileMesh')
  P.gpu, P.gpuWhy = nil, nil -- gpuWhy: why the mesh uploads are used instead (GUI)
  if not (g and cfg.tiles.gpu) then return false end
  local L = {}
  for e, l in pairs(layers) do
    if l.soft then
      local ok, q = pcall(P.gpuLayer, l)
      if not ok or not q then
        P.gpuWhy = 'ground layer ' .. tostring(l.name) .. ' not supported'
        log('W', logTag, 'GPU ruts off: ' .. P.gpuWhy .. (ok and '' or ' ' .. tostring(q)))
        return false
      end
      L[#L + 1] = { e = e, map = q }
    end
  end
  -- org: the terrain's textures start half a square before its first height (M.uvOf)
  -- fewest pixels the scene is drawn in: DLSS / FSR ultra performance (1/3), else performance (1/2)
  local ok, vm = pcall(function() return GFXDevice.getVideoMode() end)
  local px = ok and vm and (tonumber(vm.width) or 0) * (tonumber(vm.height) or 0) or 0
  local ran, on, why = pcall(g.start, { N = N, cps = CPS, ts = TS, cell = CELL, sq = ter.realSq, org = { ter.ox - ter.realSq * 0.5, ter.oy - ter.realSq * 0.5 }, jitter = cfg.stamp.jitterXY,
    pixels = px / 4, layers = L },
    { tileHeights = function(t, rule) return tm.tileHeights(t, 0, rule) end, hash01 = tm.hash01, tileGroup = tm.getGroup, deferRelease = tm.deferRelease })
  if ran and on then
    P.gpu = g
    if P.mod('overlay') then P.mod('overlay').setNormals('#deepnode_gpuNrm') end
  else
    P.gpuWhy = tostring(ran and why or on)
    log('W', logTag, 'GPU ruts off, using mesh uploads: ' .. P.gpuWhy)
    pcall(g.stop, true)
  end
  return P.gpu ~= nil
end

-- on/off while running: tiles go back to normal meshes before the GPU path stops
function M.setGpuRuts(on)
  cfg.tiles.gpu = on and true or false
  if not running then return cfg.tiles.gpu end
  if P.gpu then P.stopGpu(true) end
  if on then P.startGpu() end
  for _, t in pairs(P.act) do if t.rutted then t.dirty = true end end
  return P.gpu ~= nil
end

function P.stopGpu(objectsAlive)
  local g = P.mod('gpuTiles')
  if not g then return end
  local tm = P.mod('tileMesh')
  for _, t in pairs(tiles) do
    if objectsAlive and g.slotOf(t.obj) then
      local o = t.obj
      t.obj, t.geoN = nil, nil
      tm.present(t, tm.buildTile(t, P.borderRule(t, false), true))
      g.release(o)
    end
  end
  P.gpu = nil
  if P.mod('overlay') then P.mod('overlay').setNormals(nil) end
  tm.dropDeferred(g.slotOf) -- g.stop deletes them
  g.stop(objectsAlive)
end

-- Terrain colour under a point, for the tyre coat (wheelMud takes the colour of the ground
-- it drove through). The terrain shader's colour is
--   base + (macro * 2 - 1) * macroStrength + (detail * 2 - 1) * detailStrength
-- with the base sRGB-decoded and macro/detail added as data. Macro and detail tile every
-- few metres, so a tyre sees their mean: one offset per layer. The base map is kept as a
-- coarse grid (linear RGB, groundGrid cells a side); a tiled base (detail-only layer) is
-- one mean colour. Read once at start with GBitmap (PNG/JPG/DDS as the engine loads them).
P.groundCols = {}
local function srgbLin(c)
  c = c / 255
  if c <= 0.04045 then return c / 12.92 end
  return ((c + 0.055) / 1.055) ^ 2.4
end

-- mean of a bitmap over n x n samples: linear RGB (sRGB-decoded) and raw 0..1;
-- byAlpha: weighted by the alpha (tyre textures: coverage order, so the mean of what
-- shows first, the packed part)
function P.bitmapMean(bmp, n, byAlpha)
  local w, h = bmp:getWidth(), bmp:getHeight()
  if not w or w <= 0 or not h or h <= 0 then return nil end
  local c = ColorI(0, 0, 0, 0)
  local lr, lg, lb, rr, rg, rb, k = 0, 0, 0, 0, 0, 0, 0
  for i = 0, n - 1 do
    for j = 0, n - 1 do
      if bmp:getColor(floor((i + 0.5) / n * w), floor((j + 0.5) / n * h), c) then
        local wt = byAlpha and c.a / 255 or 1
        lr, lg, lb = lr + srgbLin(c.r) * wt, lg + srgbLin(c.g) * wt, lb + srgbLin(c.b) * wt
        rr, rg, rb = rr + c.r / 255 * wt, rg + c.g / 255 * wt, rb + c.b / 255 * wt
        k = k + wt
      end
    end
  end
  if k <= 0 then return nil end
  return { lr / k, lg / k, lb / k }, { rr / k, rg / k, rb / k }
end

local bitmapCache = {}
function M.loadBitmap(path)
  if not path or path == '' or not GBitmap then return nil end
  if bitmapCache[path] == nil then
    local b = GBitmap()
    local ok = pcall(function() return b:loadFile(path) end) and b:getWidth() and b:getWidth() > 0
    bitmapCache[path] = ok and b or false
  end
  return bitmapCache[path] or nil
end
function M.releaseBitmaps() bitmapCache = {} end

-- mean linear colour { r, g, b } of a texture file (nil when it cannot be read)
function M.textureMean(path, byAlpha)
  local b = M.loadBitmap(path)
  local lin = b and P.bitmapMean(b, 32, byAlpha)
  bitmapCache[path] = nil
  return lin
end

function P.initGroundColors()
  P.groundCols = {}
  if cfg.clods.groundColor == false or not GBitmap then return end
  local t0 = newTimer()
  local N = cfg.clods.groundGrid or 128
  for e, L in pairs(layers) do
    local uv = P.matUV[e]
    if L.soft and uv and uv.src and uv.src ~= '' then
      local off = { 0, 0, 0 }
      for _, m in ipairs({ { uv.macro, uv.macroStr }, { uv.detail, uv.detailStr } }) do
        local b = (m[1] or '') ~= '' and (m[2] or 0) ~= 0 and M.loadBitmap(m[1])
        local _, raw = b and P.bitmapMean(b, 32)
        if raw then for i = 1, 3 do off[i] = off[i] + (raw[i] * 2 - 1) * m[2] end end
      end
      local bmp = M.loadBitmap(uv.src)
      if bmp then
        local G = { off = off }
        if uv.base then
          local w, h = bmp:getWidth(), bmp:getHeight()
          local c = ColorI(0, 0, 0, 0)
          local grid = {}
          for j = 0, N - 1 do
            for i = 0, N - 1 do
              local q = (j * N + i) * 3
              if bmp:getColor(floor((i + 0.5) / N * w), floor((j + 0.5) / N * h), c) then
                grid[q + 1], grid[q + 2], grid[q + 3] = srgbLin(c.r), srgbLin(c.g), srgbLin(c.b)
              else
                grid[q + 1], grid[q + 2], grid[q + 3] = 0.2, 0.17, 0.13
              end
            end
          end
          G.grid, G.n = grid, N
        else
          G.mean = P.bitmapMean(bmp, 32)
        end
        if G.grid or G.mean then P.groundCols[e] = G end
      end
    end
  end
  M.releaseBitmaps()
  P.stats.groundColorMs = t0:stopAndReset()
end

-- linear terrain colour at a world point on soft layer e; nil when unknown
function M.groundColorAt(x, y, e)
  local G = e and P.groundCols[e]
  if not G then return nil end
  local r, g, b
  if G.grid then
    local u, v = M.uvOf(x, y, e)
    local n = G.n
    local i = floor((u - floor(u)) * n) % n
    local j = floor((v - floor(v)) * n) % n
    local q = (j * n + i) * 3
    r, g, b = G.grid[q + 1], G.grid[q + 2], G.grid[q + 3]
  else
    r, g, b = G.mean[1], G.mean[2], G.mean[3]
  end
  local o = G.off
  return max(0.005, r + o[1]), max(0.005, g + o[2]), max(0.005, b + o[3])
end

function P.allMaterialNames()
  local list = { P.FALLBACK_MAT }
  for _, n in pairs(P.matNames) do list[#list + 1] = n end
  for _, n in pairs(P.clodMatNames) do list[#list + 1] = n end
  local w = P.mod('wheelMud')
  if w and w.materialNames then for _, n in ipairs(w.materialNames()) do list[#list + 1] = n end end
  local dec = P.mod('decals')
  if dec and dec.materialNames then for _, n in ipairs(dec.materialNames()) do list[#list + 1] = n end end
  return list
end

-- One small mesh 20 m under the terrain referencing every mod material, kept until
-- Stop, so entering a new mud area never stalls on texture or shader work (pitfall 7).
function P.createPreload()
  local names = P.allMaterialNames()
  local subs = {}
  local h = 40
  for i, n in ipairs(names) do
    local o = (i - 1) * 0.5
    subs[#subs + 1] = {
      verts = { { x = -h + o, y = -h, z = 0 }, { x = -h + o, y = h, z = 0 }, { x = h + o, y = h, z = 0 } },
      normals = { { x = 0, y = 0, z = 1 }, { x = 0, y = 0, z = 1 }, { x = 0, y = 0, z = 1 } },
      uvs = { { u = 0, v = 0 }, { u = 0, v = 1 }, { u = 1, v = 1 } },
      faces = { { v = 0, n = 0, u = 0 }, { v = 1, n = 1, u = 1 }, { v = 2, n = 2, u = 2 } },
      material = n,
    }
  end
  local o = createObject('ProceduralMesh')
  if not o then return end
  o.canSave = false
  o:registerObject(sfmt('deepnode_preload_%d', P.session))
  local tm = P.mod('tileMesh')
  local grp = tm and tm.getGroup and tm.getGroup() or scenetree.MissionGroup
  if grp then
    if grp.addObject then grp:addObject(o.obj) elseif grp.add then grp:add(o.obj) end
  end
  o:createMesh({ subs })
  P.preloadObj = o
  P.preloadTimer = 0
end

function P.updatePreload(dt)
  if not P.preloadObj then return end
  P.preloadTimer = P.preloadTimer - dt
  if P.preloadTimer > 0 then return end
  P.preloadTimer = 2
  local x, y = core_camera.getPositionXYZ()
  if not (isFinite(x) and isFinite(y)) then return end
  local z = ter.tb:getHeight(vec3(x, y, 0))
  if not isFinite(z) then return end
  P.preloadObj:setPosition(vec3(x, y, z - 20))
end

function P.deleteOwnedMaterials(objectsAlive)
  if objectsAlive then
    for name, owned in pairs(P.ownedMaterials) do
      if owned then
        local m = scenetree.findObject(name)
        if m then m:delete() end
      end
    end
  end
  P.ownedMaterials = {}
end

-------------------------------------------------------------------------------
-- tiles
-------------------------------------------------------------------------------
P.vbufN = 0
P.vbRest = nil
P.vbFloor = nil
P.vbMem = nil
P.vbDep = nil
function P.ensureVBuf(n)
  if n > P.vbufN then
    P.vbufN = n
    P.vbRest = ffi.new('float[?]', n); P.vbFloor = ffi.new('float[?]', n)
    P.vbMem = ffi.new('uint8_t[?]', n); P.vbDep = ffi.new('uint8_t[?]', n)
  end
end

function P.inTerrain(tx, ty)
  local S = ter.size
  return tx >= 0 and ty >= 0 and tx * TS < S - 1 and ty * TS < S - 1
end

-- terrain vertex data of tile (tx,ty) into the given arrays; returns patched count
function P.computeTileTerrain(tx, ty, vRest, vFloor, vMem, patched, mats)
  local S = ter.size
  local W = TS + 1
  local gx0, gy0 = tx * TS, ty * TS
  P.ensureVBuf(W * W)
  for j = 0, TS do
    for i = 0, TS do
      local idx = j * W + i
      local rest, flo, d, mem = vertexInfo(gx0 + i, gy0 + j)
      vRest[idx] = rest
      if vFloor then vFloor[idx] = flo end
      P.vbMem[idx] = mem and 1 or 0
      if vMem then vMem[idx] = P.vbMem[idx] end
      P.vbDep[idx] = d > 0 and 1 or 0
    end
  end
  local count = 0
  for sj = 0, TS - 1 do
    for si = 0, TS - 1 do
      local q = sj * TS + si
      local gx, gy = gx0 + si, gy0 + sj
      local p = 0
      if gx < S - 1 and gy < S - 1 then
        local a = sj * W + si
        local b, c = a + 1, a + W
        local d = c + 1
        if P.vbMem[a] ~= 0 and P.vbMem[b] ~= 0 and P.vbMem[c] ~= 0 and P.vbMem[d] ~= 0
          and (P.vbDep[a] + P.vbDep[b] + P.vbDep[c] + P.vbDep[d]) > 0 then
          p = 1
        end
      end
      patched[q] = p
      if p == 1 then
        count = count + 1
        mats[q] = squareMaterial(gx, gy)
      else
        mats[q] = 255
      end
    end
  end
  return count
end

function M.fillTerrainTile(tx, ty, zRest, patched, mats)
  if not P.inTerrain(tx, ty) then return 0 end
  local key = ty * KEY + tx
  if P.emptyTiles[key] then return 0 end
  local count = P.computeTileTerrain(tx, ty, zRest, nil, nil, patched, mats)
  if count == 0 then P.emptyTiles[key] = true end
  return count
end

P.scratchRest = nil
P.scratchPatched = nil
P.scratchMats = nil
function P.isTileEmpty(tx, ty)
  if not P.inTerrain(tx, ty) then return true end
  local key = ty * KEY + tx
  if P.emptyTiles[key] then return true end
  if tiles[key] then return false end
  local W = TS + 1
  -- sized by the tile size, which changes with the level's square size: a buffer kept
  -- from the previous level (5 squares on gridmap, 7 on Johnson Valley) overflowed, and
  -- the error repeated every frame
  if (P.scratchN or 0) < W * W then
    P.scratchN = W * W
    P.scratchRest = ffi.new('float[?]', W * W)
    P.scratchPatched = ffi.new('uint8_t[?]', W * W)
    P.scratchMats = ffi.new('uint8_t[?]', W * W)
  end
  local c = P.computeTileTerrain(tx, ty, P.scratchRest, nil, nil, P.scratchPatched, P.scratchMats)
  if c == 0 then P.emptyTiles[key] = true; return true end
  return false
end

function P.prepareTile(tx, ty)
  if not P.inTerrain(tx, ty) then return nil end
  local key = ty * KEY + tx
  local W = TS + 1
  local vRest, vFloor = arrN(W * W), arrN(W * W)
  local vMem = arrN(W * W)
  local sqPatched, sqMat = arrN(TS * TS), arrN(TS * TS)
  local count = P.computeTileTerrain(tx, ty, vRest, vFloor, vMem, sqPatched, sqMat)
  P.stats.prepared = P.stats.prepared + 1
  if count == 0 then P.emptyTiles[key] = true; return nil end

  local NW = N + 1
  local rest, flo = arrN(NW * NW), arrN(NW * NW)
  local rut, track = arrN(NW * NW, 128), arrN(NW * NW)
  local soft = arrN(N * N)
  local peakLo, peakHi = arrN(NW * NW, 128), arrN(NW * NW, 128)
  -- soil memory (stamp.soil): passes, last wheel and time, first-pass depth (2.5 mm steps)
  local passN, passKey, passT, z1 = nil, nil, nil, nil
  if cfg.stamp.soil and cfg.stamp.soil.enabled then
    passN, z1 = arrN(NW * NW), arrN(NW * NW)
    passKey, passT = arrN(NW * NW), arrN(NW * NW)
  end
  -- pre-rutted decal roads: the cell's own offset replaces the bilinear one of the
  -- vertices (vRest carries the vertex offsets, see vertexInfo)
  local po = preOff and preOff[key]
  -- squares carrying a pre-rut offset: never merged to one quad nor left to the terrain
  -- (both lost the road's ruts the moment the tile got its own mesh)
  local preSq = nil
  if po then
    preSq = arrN(TS * TS)
    for j = 0, N do
      for i = 0, N do
        local o = po[j * NW + i]
        if o > 0.002 or o < -0.002 then
          for sj = max(0, floor((j - 1) / CPS)), min(TS - 1, floor(j / CPS)) do
            for si = max(0, floor((i - 1) / CPS)), min(TS - 1, floor(i / CPS)) do preSq[sj * TS + si] = 1 end
          end
        end
      end
    end
  end
  for j = 0, N do
    local s = j / CPS
    local sj = floor(s); if sj > TS - 1 then sj = TS - 1 end
    local fj = s - sj
    for i = 0, N do
      local r = i / CPS
      local si = floor(r); if si > TS - 1 then si = TS - 1 end
      local fi = r - si
      local a = sj * W + si
      local w00, w10, w01, w11 = (1 - fi) * (1 - fj), fi * (1 - fj), (1 - fi) * fj, fi * fj
      local idx = j * NW + i
      rest[idx] = vRest[a] * w00 + vRest[a + 1] * w10 + vRest[a + W] * w01 + vRest[a + W + 1] * w11
      flo[idx] = vFloor[a] * w00 + vFloor[a + 1] * w10 + vFloor[a + W] * w01 + vFloor[a + W + 1] * w11
      if po and vMem[a] + vMem[a + 1] + vMem[a + W] + vMem[a + W + 1] > 0 then
        local c00 = sj * CPS * NW + si * CPS
        local c01 = c00 + CPS * NW
        local vb = po[c00] * w00 + po[c00 + CPS] * w10 + po[c01] * w01 + po[c01 + CPS] * w11
        rest[idx] = rest[idx] + po[idx] - vb
      end
    end
  end
  local matSet, matList = {}, {}
  for cj = 0, N - 1 do
    local sqRow = floor(cj / CPS) * TS
    for ci = 0, N - 1 do
      local q = sqRow + floor(ci / CPS)
      if sqPatched[q] ~= 0 then
        soft[cj * N + ci] = 1
        local m = sqMat[q]
        if not matSet[m] then matSet[m] = true; matList[#matList + 1] = m end
      end
    end
  end
  local t = {
    key = key, tx = tx, ty = ty, gx0 = tx * TS, gy0 = ty * TS,
    x0 = ter.ox + tx * TILE, y0 = ter.oy + ty * TILE,
    ts = TS, cps = CPS, N = N, cell = CELL,
    vRest = vRest, vFloor = vFloor, vMem = vMem, sqPatched = sqPatched, sqMat = sqMat, preSq = preSq,
    rest = rest, floor = flo, rut = rut, track = track, soft = soft,
    peakLo = peakLo, peakHi = peakHi, relaxing = false, bermMaxC = 0,
    passN = passN, passKey = passKey, passT = passT, z1 = z1,
    matList = matList, rutted = false, dirty = true, state = 'active',
    lastUse = simTime, lastBuild = -huge, obj = nil, built = false,
  }
  P.tileFlush(t)
  return t
end
M.prepareTileForTests = P.prepareTile

-- Pre-rutted decal road tiles (deepnode_preRut) are kept as frozen tile data from the
-- start: their sector draws them at full resolution (one quad per terrain square would
-- lose the tracks). They are not counted against ring.frozenLimit while undug, and an idle
-- reset puts a dug one back to its pre-rutted state instead of dropping it.
function P.pinPreTile(key)
  if tiles[key] then return false end
  local tx, ty = key % KEY, floor(key / KEY)
  local t = P.prepareTile(tx, ty)
  if not t then return false end
  t.pre, t.rutted, t.state, t.dirty = true, true, 'frozen', false
  t.lastUse = simTime
  tiles[key] = t
  P.prePinned = (P.prePinned or 0) + 1
  local sk = P.sectorKeyOfTile(tx, ty)
  P.frozenCount = P.frozenCount + 1
  P.frozenPerSector[sk] = (P.frozenPerSector[sk] or 0) + 1
  local fm = P.mod('farMesh')
  if fm then fm.markDirty(sk) end
  return true
end

function P.pinPreTiles()
  if not preOff then return 0 end
  local n, cap = 0, (cfg.roads and cfg.roads.preTileMax) or 4000
  for key in pairs(preOff) do
    if n >= cap then break end
    if P.pinPreTile(key) then n = n + 1 end
  end
  P.stats.preTiles = n
  return n
end

P.NB = { { -1, 0 }, { 1, 0 }, { 0, -1 }, { 0, 1 }, { -1, -1 }, { 1, -1 }, { -1, 1 }, { 1, 1 } }

-- Only the neighbours' border rows change (1.5 cm, sectors.drop): borderDirty waits
-- ring.borderRebuildGap s or rides along with the next real rebuild. Rebuilding them at
-- once was ~7 full tile uploads per second for one truck.
function P.markNeighboursDirty(t)
  for k = 1, 8 do
    local n = tiles[(t.ty + P.NB[k][2]) * KEY + t.tx + P.NB[k][1]]
    if n and n.state == 'active' and not n.dirty then n.borderDirty = true end
  end
end

-- Border rule codes (see tileMesh.borderCode) for an active tile, or for a frozen
-- tile drawn inside a sector (forSector). Seam rule (pitfall 9): without cover a
-- shared vertex lifts only when every tile sharing it exists; with cover it stays
-- lifted (lowered by the sector drop so both surfaces meet).
function P.borderRule(t, forSector)
  local rule = {}
  for k = 1, 8 do
    local tx, ty = t.tx + P.NB[k][1], t.ty + P.NB[k][2]
    local code = 0
    if P.inTerrain(tx, ty) then
      local n = tiles[ty * KEY + tx]
      if n then
        if not forSector then
          if not n.obj then code = 1 end -- active or frozen, a tile with its own mesh meets this one
        end
      elseif not P.isTileEmpty(tx, ty) then
        -- the sector draws the neighbour's mud at the same height
        code = forSector and 0 or 1
      end
    end
    rule[k] = code
  end
  return rule
end
M.borderRule = P.borderRule

function P.notifyVehiclesDrop(key)
  for vid, vs in pairs(P.vehs) do
    if vs.sent[key] then
      vs.sent[key] = nil
      local veh = getObjectByID(vid)
      if veh then veh:queueLuaCommand(sfmt('if deepnode_vehicle then deepnode_vehicle.dropTile(%d) end', key)) end
    end
  end
end

-- A new tile without a mesh of its own changes no neighbour's border rule (an empty
-- neighbour drawn by its sector and a tile drawn by its sector read the same), so the
-- neighbours are not rebuilt here; they are when this tile gets its own mesh.
-- P.act: active tiles, P.own: frozen tiles that kept their own mesh. The per-frame
-- passes walk these instead of every tile (up to ring.frozenLimit frozen ones).
P.act, P.own = {}, {}
function P.addActive(t)
  tiles[t.key] = t
  P.act[t.key] = t
  t.state = 'active'
  P.activeCount = P.activeCount + 1
end

function P.reactivate(t)
  local sk = P.sectorKeyOfTile(t.tx, t.ty)
  t.state = 'active'
  P.act[t.key] = t
  P.own[t.key] = nil
  P.frozenCount = P.frozenCount - 1
  P.activeCount = P.activeCount + 1
  P.frozenPerSector[sk] = (P.frozenPerSector[sk] or 1) - 1
  if P.frozenPerSector[sk] <= 0 then P.frozenPerSector[sk] = nil end
  local fm = P.mod('farMesh')
  if t.obj then
    -- kept its own mesh while frozen: the sector already leaves it out
    P.frozenOwnCount = P.frozenOwnCount - 1
  elseif fm then
    -- Without its old mesh back the sector keeps drawing this tile (rutted cells) until
    -- the tile gets its own mesh, which marks the sector then: no rebuild needed now.
    -- With it back, a sector build that started before took the tile in: redo it.
    local o = fm.reclaim(sk, t.key)
    if o then
      t.obj = o
      t.geoN = nil -- not the mesh tileMesh.present last saw for this tile: upload again
      fm.markDirty(sk, true)
      -- neighbours' border rules follow whether this tile has its own mesh
      P.markNeighboursDirty(t)
    end
  end
  -- Nothing to rebuild otherwise: the data did not change, and without its own mesh
  -- the sector keeps drawing it until a tyre writes into it (writeOne marks it) or it
  -- comes within ownMeshRadius of a vehicle. Before, every old rut tile entering a
  -- look-ahead box got a mesh upload plus a sector rebuild (~11 uploads/s, 1 truck).
  t.lastUse = simTime
  P.changedTiles[t.key] = true
end

-- An active tile leaves the ring: frozen when rutted, released otherwise. Its mesh
-- is handed to the sector and destroyed only after the sector was rebuilt.
-- A rutted tile near the camera keeps its own mesh while frozen (ring.frozenOwnMesh*):
-- re-meshing a whole sector to take over its ruts cost 10-15 ms per rebuild in game
-- (one createMesh of thousands of vertices), every time a vehicle drove on.
P.frozenOwnCount = 0
function P.camDist2(t)
  if not P.camx then return 0 end
  local cx, cy = t.x0 + TILE * 0.5, t.y0 + TILE * 0.5
  return (cx - P.camx) ^ 2 + (cy - P.camy) ^ 2
end

function P.demote(t)
  local sk = P.sectorKeyOfTile(t.tx, t.ty)
  local o = t.obj
  P.act[t.key] = nil
  t.pendSince, t.visSince = nil, nil -- rut lag readout: the sector takes it over
  P.activeCount = P.activeCount - 1
  P.finishRelax(t)
  t.outSince = nil
  local fm = P.mod('farMesh')
  local r = cfg.ring.frozenOwnMeshRadius or 0
  if t.rutted and o and r > 0 and P.frozenOwnCount < 4 * (cfg.ring.frozenOwnMeshMax or 150) and P.camDist2(t) < r * r then
    -- keeps its mesh: the neighbours' border rules do not change (no rebuilds), and the
    -- spare object goes back to the pool (a frozen tile rebuilds at most once more)
    if t.decalWait then
      -- its decal copies were left out while it was dug and the quiet rebuild has not run:
      -- a frozen tile is not rebuilt again, so build them now (one upload)
      t.decalWait = nil
      local tm = P.mod('tileMesh')
      local meshes = tm.buildTile(t, P.borderRule(t, false), true)
      if meshes then tm.present(t, meshes) end
      o = t.obj
    end
    t.state = 'frozen'
    t.lastUse = simTime
    P.frozenCount = P.frozenCount + 1
    P.frozenPerSector[sk] = (P.frozenPerSector[sk] or 0) + 1
    P.frozenOwnCount = P.frozenOwnCount + 1
    P.own[t.key] = t
    if fm and fm.sectorState and fm.sectorState(sk) == 'hidden' then o:setHidden(true) end
    -- the GPU's slots are for tiles being dug: this one gets a normal mesh
    if P.gpu and P.gpu.slotOf(o) then t.dirty = true end
    if not t.dirty then P.mod('tileMesh').dropSpare(t) end
    P.changedTiles[t.key] = true
    return
  end
  t.obj = nil
  P.mod('tileMesh').dropSpare(t)
  if t.rutted and not o and fm then
    -- dug but never meshed (rebuild budget used up): only the sector can draw these
    -- ruts now, and until it does there is a hole down to the hard floor
    fm.markDirty(sk, true)
  end
  if t.rutted then
    t.state = 'frozen'
    t.lastUse = simTime
    P.frozenCount = P.frozenCount + 1
    P.frozenPerSector[sk] = (P.frozenPerSector[sk] or 0) + 1
  else
    tiles[t.key] = nil
    P.notifyVehiclesDrop(t.key)
  end
  -- An untouched tile that the sector still draws (secOut false: sectors leave out
  -- rutted tiles only) just drops its mesh: same surface, no sector rebuild.
  local sectorHasIt = not t.rutted and not t.secOut
  if o then
    if fm and not sectorHasIt then
      fm.handover(sk, o, t.key)
    else
      P.mod('tileMesh').deferRelease(o)
    end
  end
  -- an untouched tile without its own mesh was drawn by the sector all along
  if fm and (o or t.rutted) and not sectorHasIt then fm.markDirty(sk) end
  P.markNeighboursDirty(t)
  P.changedTiles[t.key] = true
end

-- A frozen tile with its own mesh hands it to its sector (far from the camera now).
function P.handoverFrozen(t)
  local o = t.obj
  if not o then return end
  t.obj = nil
  P.own[t.key] = nil
  P.mod('tileMesh').dropSpare(t)
  P.frozenOwnCount = P.frozenOwnCount - 1
  local sk = P.sectorKeyOfTile(t.tx, t.ty)
  local fm = P.mod('farMesh')
  if fm then
    fm.handover(sk, o, t.key)
    fm.markDirty(sk)
  else
    P.mod('tileMesh').deferRelease(o)
  end
  P.markNeighboursDirty(t)
end

-- A frozen tile drops its own mesh without a sector taking it over (its sector is not
-- loaded: it draws the tile from the data when it loads again).
function P.dropFrozenMesh(t)
  local o = t.obj
  if not o then return end
  t.obj = nil
  P.own[t.key] = nil
  P.frozenOwnCount = P.frozenOwnCount - 1
  local tm = P.mod('tileMesh')
  tm.dropSpare(t)
  tm.deferRelease(o)
  P.markNeighboursDirty(t)
end

-- Frozen tiles keep their own mesh as long as their sector is loaded (shown or kept
-- hidden in the sector cache: the tile meshes hide and show with it, see
-- M.onSectorShown). Handing a mesh over costs a sector rebuild, and before, tiles were
-- handed over one by one as the camera moved off (25 m): ~4 sector rebuilds per second
-- with one truck. Once a second: the oldest over frozenOwnMeshMax go to their sectors
-- (in batches, a sector's tiles froze together), tiles of unloaded sectors drop theirs.
P.ownCheck = 0
-- sort orders made once (a closure per call stops LuaJIT traces: FNEW / UCLO)
function P.byLastUse(a, b) return a.lastUse < b.lastUse end
function P.byD(a, b) return a.d < b.d end
function P.byDesiredDist(a, b) return P.desiredDist[a] < P.desiredDist[b] end
function P.byPrio(a, b) return a.prio < b.prio end
function P.updateFrozenOwn(dt)
  if P.frozenOwnCount <= 0 then return end
  P.ownCheck = P.ownCheck + dt
  if P.ownCheck < 1 then return end
  P.ownCheck = 0
  local fm = P.mod('farMesh')
  -- the cap counts the meshes drawn now: those of hidden (cached) sectors cost nothing
  -- per frame and go with their sector when the cache drops it
  local list, drop = nil, nil
  for _, t in pairs(P.own) do
    if t.state == 'frozen' and t.obj then
      local st = fm and fm.sectorState and fm.sectorState(P.sectorKeyOfTile(t.tx, t.ty))
      if fm and not st then
        drop = drop or {}
        drop[#drop + 1] = t
      elseif st ~= 'hidden' then
        list = list or {}
        list[#list + 1] = t
      end
    end
  end
  if drop then for _, t in ipairs(drop) do P.dropFrozenMesh(t) end end
  if not list then return end
  local over = #list - (cfg.ring.frozenOwnMeshMax or 150)
  if over <= 0 then return end
  table.sort(list, P.byLastUse)
  for i = 1, over do P.handoverFrozen(list[i]) end
end

-- farMesh: a sector was hidden (left the load radius, kept in the cache) or shown again
function M.onSectorShown(sk, shown)
  local sx, sy = sk % KEY, floor(sk / KEY)
  for ty = sy * SEC, sy * SEC + SEC - 1 do
    for tx = sx * SEC, sx * SEC + SEC - 1 do
      local t = tiles[ty * KEY + tx]
      if t and t.obj then t.obj:setHidden(not shown) end
    end
  end
end

function P.releaseFrozen(t)
  local sk = P.sectorKeyOfTile(t.tx, t.ty)
  local ovc = P.overlayClear
  if ovc then ovc(t.x0, t.y0, t.x0 + TILE, t.y0 + TILE) end
  if t.obj then
    P.mod('tileMesh').deferRelease(t.obj)
    t.obj = nil
    P.own[t.key] = nil
    P.frozenOwnCount = P.frozenOwnCount - 1
  end
  P.mod('tileMesh').dropSpare(t)
  tiles[t.key] = nil
  P.frozenCount = P.frozenCount - 1
  if t.pre then P.prePinned = max(0, (P.prePinned or 1) - 1) end
  P.frozenPerSector[sk] = (P.frozenPerSector[sk] or 1) - 1
  if P.frozenPerSector[sk] <= 0 then P.frozenPerSector[sk] = nil end
  local fm = P.mod('farMesh')
  if fm then fm.markDirty(sk) end
  P.notifyVehiclesDrop(t.key)
  P.changedTiles[t.key] = true
  if P.liftOn then P.markFloor(t, 'reset') end
  P.markNeighboursDirty(t)
end

function P.enforceFrozenLimit()
  -- pinned pre-rutted road tiles do not count (they are never released while undug)
  local limit = cfg.ring.frozenLimit + (P.prePinned or 0)
  local guard = 0
  while P.frozenCount > limit and guard < 64 do
    guard = guard + 1
    local oldest, ot = nil, huge
    for _, t in pairs(tiles) do
      if t.state == 'frozen' and t.lastUse < ot and not (t.pre and not t.lastStamp) then oldest, ot = t, t.lastUse end
    end
    if not oldest then break end
    P.releaseFrozen(oldest)
  end
end

function M.frozenInSector(sk) return (P.frozenPerSector[sk] or 0) > 0 end
function M.loweredSector(sk) return P.loweredSectors[sk] == true end
function M.frozenSectors() return P.frozenPerSector end
function M.getLoweredSectors() return P.loweredSectors end

-------------------------------------------------------------------------------
-- surface sampling (clods, camera rays)
-------------------------------------------------------------------------------
P.frameVertexCache = {}

function P.cachedRest(gx, gy)
  local k = gy * (ter.size + 1) + gx
  local v = P.frameVertexCache[k]
  if v then return v[1], v[2] end
  local _, member = depthAt(gx, gy)
  if member then
    local rest, _, d = vertexInfo(gx, gy)
    v = { rest, d > 0 and 2 or 1 }
  else
    v = { 0, 0 } -- not mud: skip the terrain height read
  end
  P.frameVertexCache[k] = v
  return v[1], v[2]
end

-- surface height of a cell vertex as drawn (rut code plus the track jitter)
function P.meshZ(t, idx, gcx, gcy)
  local z = decodeZ(t, idx)
  local tr = t.track[idx]
  if tr > 0 then
    z = z + (P.hash01(gcx, gcy, 7) * 2 - 1) * cfg.stamp.jitterZ * tr / 255
  end
  return z
end

-- Mud surface z at a world point, or nil where there is no drawn mud.
-- Active and frozen tiles return the rutted surface; the remaining patched squares
-- return the sector cover height.
local function surfaceAt(x, y)
  if not running then return nil end
  local fx, fy = (x - ter.ox) / CELL, (y - ter.oy) / CELL
  local cx, cy = floor(fx), floor(fy)
  local tx, ty = floor(cx / N), floor(cy / N)
  local t = tiles[ty * KEY + tx]
  if t then
    local i, j = cx - tx * N, cy - ty * N
    if t.soft[j * N + i] == 0 then return nil end
    local u, v = fx - cx, fy - cy
    local W = N + 1
    local a = j * W + i
    local gc0, gr0 = t.gx0 * CPS + i, t.gy0 * CPS + j
    local z = P.meshZ(t, a, gc0, gr0) * (1 - u) * (1 - v) + P.meshZ(t, a + 1, gc0 + 1, gr0) * u * (1 - v)
      + P.meshZ(t, a + W, gc0, gr0 + 1) * (1 - u) * v + P.meshZ(t, a + W + 1, gc0 + 1, gr0 + 1) * u * v
    if t.state == 'frozen' and not t.obj then z = z - cfg.sectors.drop end
    return z
  end
  local gfx, gfy = (x - ter.ox) / ter.sq, (y - ter.oy) / ter.sq
  local gx, gy = floor(gfx), floor(gfy)
  local S = ter.size
  if gx < 0 or gy < 0 or gx >= S - 1 or gy >= S - 1 then return nil end
  local r00, m00 = P.cachedRest(gx, gy)
  if m00 == 0 then return nil end
  local r10, m10 = P.cachedRest(gx + 1, gy)
  local r01, m01 = P.cachedRest(gx, gy + 1)
  local r11, m11 = P.cachedRest(gx + 1, gy + 1)
  if m10 == 0 or m01 == 0 or m11 == 0 then return nil end
  if m00 + m10 + m01 + m11 <= 4 then return nil end -- no corner with depth: not patched
  local u, v = gfx - gx, gfy - gy
  return r00 * (1 - u) * (1 - v) + r10 * u * (1 - v) + r01 * (1 - u) * v + r11 * u * v - cfg.sectors.drop
end
M.surfaceAt = surfaceAt

-- Rut relief at a point: drawn surface minus the undisturbed rest surface (0 where no
-- tile was dug). Used by the heavy physics rut guide.
function P.reliefAt(x, y)
  local fx, fy = (x - ter.ox) / CELL, (y - ter.oy) / CELL
  local cx, cy = floor(fx), floor(fy)
  local tx, ty = floor(cx / N), floor(cy / N)
  local t = tiles[ty * KEY + tx]
  if not t or not t.rutted then return 0 end
  local i, j = cx - tx * N, cy - ty * N
  local u, v = fx - cx, fy - cy
  local W = N + 1
  local a = j * W + i
  local rest = t.rest
  return (decodeZ(t, a) - rest[a]) * (1 - u) * (1 - v) + (decodeZ(t, a + 1) - rest[a + 1]) * u * (1 - v)
    + (decodeZ(t, a + W) - rest[a + W]) * (1 - u) * v + (decodeZ(t, a + W + 1) - rest[a + W + 1]) * u * v
end

-- Heavy physics rut guide (physics.heavy.rutGuide): the terrain under the mud is a 0.75-1 m
-- grid and cannot hold a 0.3 m wide rut, so the rut walls of the mud mesh act on the
-- tyres as the ground would: a tyre resting across a slope s of the rut relief gets the
-- lateral part of its ground force, -load x s along its axle (gain x, |s| <= maxSlope).
-- Sampled across the tyre at the contact point before the wheel's own stamp; sent to the
-- vehicle, which applies it to the hub nodes (deepnode_vehicle.setGuide).
P.guideS = { -1, -0.5, 0, 0.5, 1 }
function P.rutGuide(px, py, axx, axy, Wt, load)
  local g = cfg.physics.heavy and cfg.physics.heavy.rutGuide
  if not g or g.enabled == false then return 0 end
  local half = Wt * 0.5 + (g.edge or 0.05)
  local sxz, sxx = 0, 0
  for _, f in ipairs(P.guideS) do
    local o = f * half
    local z = P.reliefAt(px + axx * o, py + axy * o)
    sxz = sxz + o * z
    sxx = sxx + o * o
  end
  local slope = sxz / sxx
  local m = g.maxSlope or 1
  if slope > m then slope = m elseif slope < -m then slope = -m end
  return -(g.gain or 1) * load * slope
end

-- Bulldozing resistance (physics.plow, Bekker 1960 / Wong "Theory of Ground Vehicles"):
-- force per m of plowing face at sinkage z for soil kind K (c Pa, phi deg, gamma N/m^3).
-- Bearing factors (Vesic): Nq = e^(pi tan phi) tan^2(45 + phi / 2), Nc = (Nq - 1) cot phi,
-- Ngamma = 2 (Nq + 1) tan phi; cached on K. Loose soil (K.loose) fails in local shear
-- (Terzaghi, Wong): 2/3 c and phi' = atan(2/3 tan phi).
function P.plowPerWidth(K, z)
  if not (K and K.c and z > 0) then return 0 end
  if not K.plowKc then
    local ph = math.rad(max(1, K.phi or 10))
    local kc = K.loose and 2 / 3 or 1
    ph = math.atan(kc * math.tan(ph))
    local t, c2 = math.tan(ph), math.cos(ph) ^ 2
    local Nq = math.exp(math.pi * t) * math.tan(math.pi / 4 + ph / 2) ^ 2
    K.plowKc = kc * ((Nq - 1) / t - t) * c2
    K.plowKg = (4 * (Nq + 1) + 1) * c2 -- 2 Ngamma / tan phi + 1 with Ngamma = 2 (Nq + 1) tan phi
  end
  return 0.67 * K.c * z * K.plowKc + 0.5 * (K.gamma or 16000) * z * z * K.plowKg
end

-- Plow force magnitude (N) on a face of width b whose bottom is at zb, moving along
-- (vx, vy): the drawn mud ahead (ahead m along the motion) above zb, without the first
-- `free` m (kinds.*.plowFree), capped at cap N.
-- Only the size goes to the vehicle: it applies it against its own current velocity each
-- frame (deepnode_vehicle.setPlow). A direction from these report positions lagged and
-- jittered with the suspension, so the drag pushed a parked car about (wiggle, 2026-12-02).
function P.plowForce(K, x, y, zb, vx, vy, b, ahead, cap, free)
  local sp = sqrt(vx * vx + vy * vy)
  if sp < 0.02 then return 0 end
  local s = surfaceAt(x + vx / sp * ahead, y + vy / sp * ahead)
  if not s then return 0 end
  local z = min(s - zb, ahead * 2)
  free = free or 0
  if not (z > max(0.005, free)) then return 0 end
  return min(cap, (cfg.physics.plow.gain or 1) * b * (P.plowPerWidth(K, z) - P.plowPerWidth(K, free)))
end

-- Ground model (cfg.ground). load N, b tyre width m, R radius m, pg Pa ground pressure of the
-- flattened tyre (nil = unknown, rigid), K the soil kind.

-- sinkage relative to the reference wheel's (1 = same depth)
function P.sinkScale(K, load, b, R, pg)
  local g = cfg.ground
  local z0 = K.sinkRef
  if not z0 then return 1 end
  local q, q0 = load / (b * sqrt(2 * R)), g.refLoad / (g.refWidth * sqrt(g.refDiameter))
  local rel
  if g.snow and K.pw then
    -- snow cover: z ~ 1 - exp(-p / pw), p over the arc sqrt(D z0) or of the flattened tyre
    local p, p0 = q / sqrt(z0), q0 / sqrt(z0)
    if pg and pg < p then p = pg end
    rel = (1 - math.exp(-p / K.pw)) / (1 - math.exp(-p0 / K.pw))
  else
    local n = K.soilN or 0.5
    local e = 2 / (2 * n + 1)
    rel = (q / q0) ^ e
    if pg then
      -- soil stiffness the reference depth implies; a tyre flattens at (pg / k)^(1/n)
      local k = 3 * q0 / ((3 - n) * z0 ^ (1 / e))
      rel = min(rel, (pg / k) ^ (1 / n) / z0)
    end
  end
  return clamp(rel, g.sinkMin, g.sinkMax)
end

-- thrust / load the soil can give at slip i with the tyre d deep (Wong 11.38, Janosi-Hanamoto)
function P.soilThrust(K, load, b, R, d, pg, i)
  local l = clamp(max(pg and load / (b * pg) or 0, sqrt(2 * R * max(d, 0))), 0.1, 1.6 * R)
  local x = i * l / (K.shearK or 0.025)
  return (K.c * b * l / load + math.tan(math.rad(K.phi or 10))) * (1 - (1 - math.exp(-x)) / x)
end
-- tyre friction factor from it, relative to the reference wheel at gripRefSlip
function P.soilGrip(K, load, b, R, d, pg, i)
  local g = cfg.ground
  if not (K and K.c and K.sinkRef) then return 1 end
  local ref = P.soilThrust(K, g.refLoad, g.refWidth, g.refDiameter * 0.5, K.sinkRef, nil, g.gripRefSlip)
  return clamp(P.soilThrust(K, load, b, R, d, pg, clamp(i, g.gripMinSlip, 1)) / ref, g.gripMin, g.gripMax)
end

-- extra sinkage at slip i as a share of the sinkage; the same as the old curve at 20 % slip
function P.slipSink(beta, i)
  if not (beta and beta > 0 and i > 0) then return 0 end
  if not cfg.ground.slipCurve then return i > 0.02 and beta * i / (i + 0.2) or 0 end
  i = min(i, 0.95)
  return min(cfg.ground.slipMax, beta * 0.5 * (4 * i / (1 - i)) ^ 1.074)
end

-- drag (N) of a tyre z deep compacting the soil from z0 (already packed) down to z:
-- load x 3 sqrt(z / D) / ((n + 1)(3 - n)) (Wong 11.14 with 11.21) for the new share
function P.compactDrag(K, load, R, z, z0)
  if not (z > max(z0, 0.005)) then return 0 end
  local n = K and K.soilN or 0.5
  return load * 3 * sqrt(z / (2 * R)) / ((n + 1) * (3 - n)) * (1 - (max(z0, 0) / z) ^ (n + 1))
end

-- soil wedge pushed aside, N per m of tyre side h deep (Hegedus, Altair eq. 16 at alpha' = 0)
function P.sidePerWidth(K, h)
  if not (K and K.c and h > 0) then return 0 end
  local ph = math.rad(K.phi or 10)
  local X = math.pi / 4 - ph / 2
  local cot = 1 / math.tan(X)
  return (cot + math.tan(X + ph)) * (h * K.c + 0.5 * (K.gamma or 16000) * h * h * (cot + cot * cot * math.tan(ph)))
end

-- Mud surface or terrain height.
function M.groundAt(x, y)
  local z = surfaceAt(x, y)
  if z then return z end
  if ter then return ter.tb:getHeight(vec3(x, y, 0)) end
  return nil
end

-------------------------------------------------------------------------------
-- stamping
-------------------------------------------------------------------------------
-- active tile + vertex index of a global cell vertex
local function vertexRef(gcx, gcy)
  local tx, ty = floor(gcx / N), floor(gcy / N)
  local t = tiles[ty * KEY + tx]
  if not t or t.state ~= 'active' then return nil end
  return t, (gcy - ty * N) * (N + 1) + (gcx - tx * N)
end

-- undisturbed mud surface height at world (x, y) (nil off active tiles): the screen-space
-- overlay measures rut depth (puddles) from it
function P.restAt(x, y)
  local t, idx = vertexRef(floor((x - ter.ox) / CELL + 0.5), floor((y - ter.oy) / CELL + 0.5))
  return t and t.rest and t.rest[idx] or nil
end
-- the ground before the pre-rutted road carved it (rest minus the road's offset)
-- (any tile state: pinned pre-rutted tiles are frozen); nil without a tile
function P.preGroundAt(x, y)
  local gcx, gcy = floor((x - ter.ox) / CELL + 0.5), floor((y - ter.oy) / CELL + 0.5)
  local tx, ty = floor(gcx / N), floor(gcy / N)
  local t = tiles[ty * KEY + tx]
  if t and t.rest then
    local idx = (gcy - ty * N) * (N + 1) + (gcx - tx * N)
    local po = preOff and preOff[t.key]
    return t.rest[idx] - (po and po[idx] or 0)
  end
  return nil
end

-- Rut lag: time from the first vertex write into a tile until the tile's new mesh is
-- shown, split by camera distance (near = within 50 m). At 40 km/h a
-- wheel covers 1.1 m per 0.1 s. Read and reset with deepnode_main.rutLag(true).
P.LAG_EDGES = { 0.05, 0.1, 0.2, 0.35, 0.5, 1, huge }
function P.newLag()
  local function part() return { n = 0, sum = 0, max = 0, hist = { 0, 0, 0, 0, 0, 0, 0 } } end
  return { near = part(), far = part(), fresh = part(), writes = 0, missFrozen = 0, missAbsent = 0, t0 = os.clock() }
end
P.lag = P.newLag()
function P.noteLag(dt, camD2)
  local L = camD2 <= 2500 and P.lag.near or P.lag.far
  L.n = L.n + 1
  L.sum = L.sum + dt
  if dt > L.max then L.max = dt end
  local e = P.LAG_EDGES
  for k = 1, #e do
    if dt < e[k] then L.hist[k] = L.hist[k] + 1; break end
  end
end
function M.rutLag(reset)
  local L = P.lag
  local function out(p)
    return { n = p.n, avg = p.n > 0 and p.sum / p.n or 0, max = p.max, hist = p.hist }
  end
  local r = { near = out(L.near), far = out(L.far), fresh = out(L.fresh), lead = P.stampLead, writes = L.writes, missFrozen = L.missFrozen,
    missAbsent = L.missAbsent, secs = os.clock() - L.t0, edges = P.LAG_EDGES }
  if reset then P.lag = P.newLag() end
  return r
end

local function writeOne(tx, ty, i, j, z, tr)
  local t = tiles[ty * KEY + tx]
  if not t or t.state ~= 'active' then
    -- rut lost: the wheel reached mud whose tile was not active yet (counted for the
    -- rut lag readout; absent tiles only count on soft ground)
    local L = P.lag
    if t then
      L.missFrozen = L.missFrozen + 1
    elseif not P.emptyTiles[ty * KEY + tx] and P.softAtWorld(ter.ox + (tx * N + i) * CELL, ter.oy + (ty * N + j) * CELL) then
      L.missAbsent = L.missAbsent + 1
    end
    return
  end
  local idx = j * (N + 1) + i
  local c = encodeZ(t, idx, z)
  -- nothing changed: no rebuild (every upload costs frame time and collision memory kept
  -- until the next collision compaction).
  local old = t.rut[idx]
  local settle = cfg.stamp.instantSettle
  if settle then
    -- settled at once: the share of the deepest rut / highest berm that relaxation
    -- keeps (stamp.relaxKeep*). The separate settling pass re-meshed every tile once
    -- or twice more after the tyres left it (~7 uploads/s with one truck).
    -- (branch-free: peakLo <= 128 <= peakHi always, so min / max leave the other side as
    -- it was; the rut / berm branches here aborted LuaJIT side traces, see decodeZ)
    -- berms: the peak only; clamping every write to relaxKeepBerm x the new peak held a
    -- berm built from many small deposits at ~4 deposits (2-3 cm, measured 2026-11-08).
    -- It settles once when the tile freezes (P.finishRelax; bermMaxC > 128 marks a berm).
    local lo = min(t.peakLo[idx], c)
    t.peakLo[idx] = lo
    local q, rb = 128 - lo, P.kRebound
    if rb then -- ground.rebound: rb / depth metres, in rut codes
      local span = max(t.rest[idx] - t.floor[idx], 0.01)
      c = max(c, floor(lo + min(0.3 * q, rb * 16384 / (max(q, 1) * span * span)) + 0.5))
    else
      c = max(c, floor(128 - cfg.stamp.relaxKeep * q + 0.5))
    end
    t.peakHi[idx] = max(t.peakHi[idx], c)
    t.bermMaxC = max(t.bermMaxC, c)
  end
  if c == old and tr <= t.track[idx] then return end
  -- a visible step (first tyre through, new berm) or only a few mm (the axles behind
  -- deepen the same rut by a few cm): see ring.smallChangeWait
  -- (liquid flow is neither: its changes wait like small ones, see P.liqWriting)
  local liq = P.liqWriting
  if not liq and not t.bigChange and (c - old >= P.bigCode or old - c >= P.bigCode) then t.bigChange, t.bigSince = true, simTime end
  -- the front of a rut: untouched mud carved now (the axles behind only deepen it).
  -- Tiles with a fresh front in view get the fast rebuild path (P.rebuildTiles).
  if not liq and old == 128 and t.track[idx] == 0 and 128 - c >= P.bigCode then
    t.lastFresh = simTime
    t.freshPend = t.freshPend or simTime
  end
  t.rut[idx] = c
  -- remember the deepest rut / highest berm reached: relaxation keeps a share of it
  t.peakLo[idx] = min(t.peakLo[idx], c)
  t.peakHi[idx] = max(t.peakHi[idx], c)
  t.track[idx] = max(t.track[idx], tr)
  t.rutted = true
  -- liquid flow is not a tyre: its tiles rebuild at the settling rate (as tyre-dug ones
  -- they rebuilt at the dig rate for the whole flow life, +20 % uploads, 4 trucks)
  if P.liqWriting then t.liqDirty = true else t.lastStamp = simTime; t.stampDirty = true end
  local pd = P.poolDirty
  if pd then pd[t] = true end
  t.pendSince = t.pendSince or simTime
  P.lag.writes = P.lag.writes + 1
  -- terrain squares written since the last build, see P.dirtyHidden (not the flow's: it
  -- reaches past the body box and kept tiles under a truck from waiting for it)
  if not liq then
    local sq = floor(j / CPS) * (TS + 1) + floor(i / CPS)
    local ds = t.dsq
    if not ds then ds = {}; t.dsq = ds end
    if not ds[sq] then ds[sq] = true; t.ndsq = (t.ndsq or 0) + 1 end
  end
  t.relaxing = not settle
  t.dirty = true
  P.changedTiles[t.key] = true
  if P.liftOn then P.markFloor(t, 'lower') end
end

-- write a vertex into every active tile sharing it (tile borders are duplicated)
local vWrites = 0 -- vertex writes so far (a stamp that wrote nothing needs no slump pass)
local function writeVertex(gcx, gcy, z, tr)
  vWrites = vWrites + 1
  local tx, ty = floor(gcx / N), floor(gcy / N)
  local i, j = gcx - tx * N, gcy - ty * N
  writeOne(tx, ty, i, j, z, tr)
  if i == 0 then writeOne(tx - 1, ty, N, j, z, tr) end
  if j == 0 then writeOne(tx, ty - 1, i, N, z, tr) end
  if i == 0 and j == 0 then writeOne(tx - 1, ty - 1, N, N, z, tr) end
end

-- Wheel support (stamp.bellySupport): the deepest level a tyre carved a vertex to, in rut
-- codes (128 = none). The physics floor follows it, not the drawn surface, so a body or
-- hull dent is drawn but does not lower the floor: a truck that digs its wheels down comes
-- to rest on its belly on the mud between them (high-centred), as a real one does.
local function supOne(tx, ty, i, j, z)
  local t = tiles[ty * KEY + tx]
  if not t or t.state ~= 'active' then return end
  local idx = j * (N + 1) + i
  local s = t.sup
  if not s then
    s = arrN((N + 1) * (N + 1), 128)
    t.sup = s
  end
  local c = encodeZ(t, idx, z)
  if c < s[idx] then s[idx] = c end
end
local function supVertex(gcx, gcy, z)
  local tx, ty = floor(gcx / N), floor(gcy / N)
  local i, j = gcx - tx * N, gcy - ty * N
  supOne(tx, ty, i, j, z)
  if i == 0 then supOne(tx - 1, ty, N, j, z) end
  if j == 0 then supOne(tx, ty - 1, i, N, z) end
  if i == 0 and j == 0 then supOne(tx - 1, ty - 1, N, N, z) end
end

local bermGX, bermGY, bermW = {}, {}, {}
local BODY_HOLD = 0.2 -- s a body part's height over a vertex counts after its stamp

function P.distributeBerm(nB, wsum, amount)
  if nB == 0 or wsum <= 0 or amount <= 0 then return end
  local k = amount / wsum
  for b = 1, nB do
    local t, idx = vertexRef(bermGX[b], bermGY[b])
    if t then
      local cur = decodeZ(t, idx)
      local cap = t.rest[idx] + (P.kBermCap or bermMax)
      -- no berm inside a body standing there: piled up in it and cut out by its next stamp, the
      -- ground under the vehicle jumped by up to 200 mm between two frames
      local bt = t.bodyT and t.bodyT[idx]
      if bt and simTime - bt < BODY_HOLD then cap = min(cap, t.bodyZ[idx]) end
      if cur < cap then
        local nz = min(cap, cur + k * bermW[b])
        writeVertex(bermGX[b], bermGY[b], nz, 0)
      end
    end
  end
end

-- carve one vertex towards `bottom`; returns the removed height
local function carve(gcx, gcy, t, idx, bottom, tr, dig, digFloor, fb)
  if P.bodyStamp then
    -- lowest body part over the vertex in this report (distributeBerm)
    local bt, bz = t.bodyT, t.bodyZ
    if not bt then bt, bz = {}, {}; t.bodyT, t.bodyZ = bt, bz end
    if bt[idx] ~= simTime or bottom < bz[idx] then bt[idx], bz[idx] = simTime, bottom end
  end
  local rest = t.rest[idx]
  local fl = min(t.floor[idx], rest)
  -- soil memory (stamp.soil): this pass may carve down to z1 x N^e at most
  local soil = P.soil
  if soil and t.passN then
    local want = rest - bottom
    if want > 0 then
      -- passN counts quarter passes (4 = one full pass)
      local n = t.passN[idx]
      local pk, age = t.passKey[idx], simTime - t.passT[idx]
      if n == 0 or pk ~= soil.key or age > soil.gap then
        local w = 4
        if n > 0 and floor(pk / 32) == floor(soil.key / 32) and age < soil.trainGap then w = soil.trainW end
        n = min(255, n + w)
        t.passN[idx] = n
        t.passKey[idx] = soil.key
      end
      t.passT[idx] = simTime
      -- first pass: z1 follows the deepest point of the tyre's own passage
      if n <= 4 then
        t.z1[idx] = max(t.z1[idx], min(255, ceil(want / 0.0025)))
      else
        local np = n * 0.25
        local allowed = t.z1[idx] * 0.0025 * np ^ soil.e * (1 + soil.soften * (np - 1))
        bottom = max(bottom, rest - allowed)
      end
    end
  end
  local cur = decodeZ(t, idx)
  -- spinning tyre: dig below the current surface, at most down to digFloor
  if dig and dig > 0 then
    bottom = min(bottom, max(cur - dig, digFloor or bottom))
  end
  local target = max(bottom, fl) -- never below the floor
  local sup = P.supOn and not P.bodyStamp
  -- under 2 mm (one rut code step is ~2.7 mm): the flow-back rest of an earlier pass, nothing
  -- to draw; skipping it lets the slump pass be skipped too
  if target >= cur - 0.002 then
    -- a tyre rolling through a deeper body dent rests at its own bottom there
    if sup and target < rest - 0.002 then supVertex(gcx, gcy, target) end
    return 0
  end
  local nz = target + (fb or cfg.stamp.flowBack) * (cur - target)
  writeVertex(gcx, gcy, nz, tr)
  local now = decodeZ(t, idx)
  if sup then supVertex(gcx, gcy, now) end
  -- what was really removed (instantSettle stores less than nz, or nothing)
  return cur - now
end

-- smooth bump 0..1..0 over u in 0..1 (berm cross-section without a ridge), highest at
-- u = peak (0.5 symmetric; small: the berm leans against the tyre)
local function bump(u, peak)
  if u <= 0 or u >= 1 then return 0 end
  peak = peak or 0.5
  if peak ~= 0.5 then
    if u < peak then u = 0.5 * u / peak else u = 0.5 + 0.5 * (u - peak) / (1 - peak) end
  end
  local s = math.sin(math.pi * u)
  return s * s
end

-- Wet mud cannot hold steep walls: limit the slope between neighbouring vertices
-- inside the stamped box. Material moves from the high to the low vertex, so a rut
-- partly fills back and its rim rounds off. Local and only where stamped (not a blur
-- of the whole tile), so older ruts elsewhere keep their shape.
function P.slump(gx0, gy0, gx1, gy1)
  local st = cfg.stamp
  local maxStep = (P.kSlope or st.maxSlope) * CELL
  local rate = st.slumpRate
  if rate <= 0 or gx1 < gx0 or gy1 < gy0 or gx1 - gx0 > 300 or gy1 - gy0 > 300 then return end
  local W = N + 1
  -- One pass per tile row segment: a vertex and its +x / +y neighbours lie in the same
  -- tile (tiles hold their border column/row), so no lookup per neighbour except on the
  -- tile's far border, where the neighbour tile must be active too (else its copy of
  -- the shared vertex would not follow: crack).
  for _ = 1, st.slumpPasses do
    for gcy = gy0, gy1 do
      local ty = floor(gcy / N)
      local j = gcy - ty * N
      local gcx = gx0
      while gcx <= gx1 do
        local tx = floor(gcx / N)
        local segEnd = min(gx1, tx * N + N - 1)
        local t = tiles[ty * KEY + tx]
        if t and t.state == 'active' then
          local rest, flo, rut = t.rest, t.floor, t.rut
          for i = gcx - tx * N, segEnd - tx * N do
            local idx = j * W + i
            local r1 = rest[idx]
            local f1 = flo[idx]
            if r1 - f1 > 0.002 then
              local z = nil
              for q = 1, 2 do
                local idx2 = q == 1 and idx + 1 or idx + W
                local border = (q == 1 and i + 1 == N) or (q == 2 and j + 1 == N)
                local ok = true
                if border then
                  local t2 = vertexRef(tx * N + i + (q == 1 and 1 or 0), gcy + (q == 2 and 1 or 0))
                  ok = t2 ~= nil
                end
                local r2, f2 = rest[idx2], flo[idx2]
                if ok and r2 - f2 > 0.002 then
                  z = z or decodeZ(t, idx)
                  local z2 = decodeZ(t, idx2)
                  local d = z - z2
                  local ad = abs(d)
                  if ad > maxStep then
                    local m = (ad - maxStep) * 0.5 * rate
                    if d < 0 then m = -m end
                    local nz, nz2 = z - m, z2 + m
                    local fa, fb = min(f1, r1), min(f2, r2)
                    if nz >= fa and nz <= r1 + bermMax and nz2 >= fb and nz2 <= r2 + bermMax then
                      local gx, gy = tx * N + i, gcy
                      writeVertex(gx, gy, nz, 0)
                      writeVertex(gx + (q == 1 and 1 or 0), gy + (q == 2 and 1 or 0), nz2, 0)
                      z = decodeZ(t, idx)
                    end
                  end
                end
              end
            end
          end
        end
        gcx = segEnd + 1
      end
    end
  end
end

-- static tyre footprint at hub (cx,cy,cz); axle/forward are horizontal unit vectors.
-- tyres: { {o = offset along the axle from the hub, w = width} } -- one entry for a
-- single tyre, two for a dual wheel. Each tyre cuts its own rounded rut; between the
-- tyres of a dual the mud squeezes up into a low ridge; rim and berms run along the
-- outer edges of the whole tyre group. Returns the cell box it covered.
local function stampFootprint(cx, cy, cz, axx, axy, fwx, fwy, R, tyres, tr, dig, digMax)
  local st = cfg.stamp
  local nt = #tyres
  local lo, hi, minW = huge, -huge, huge
  for k = 1, nt do
    local ty = tyres[k]
    lo, hi = min(lo, ty.o - ty.w * 0.5), max(hi, ty.o + ty.w * 0.5)
    minW = min(minW, ty.w)
  end
  local rs = max(CELL * 0.5, minW * st.shoulderFactor)
  local ridge = rs * ((cfg.dually and cfg.dually.ridge) or 0.6)
  local rimW = max(CELL, st.rimCells * CELL)
  local bw = max(CELL, (hi - lo) / nt * (P.kBermW or st.bermWidthFactor))
  local latExt = max(abs(lo), abs(hi)) + rimW + bw
  local ex = abs(axx) * latExt + abs(fwx) * R
  local ey = abs(axy) * latExt + abs(fwy) * R
  local gx0, gx1 = ceil((cx - ex - ter.ox) / CELL), floor((cx + ex - ter.ox) / CELL)
  local gy0, gy1 = ceil((cy - ey - ter.oy) / CELL), floor((cy + ey - ter.oy) / CELL)
  if gx1 - gx0 > 200 or gy1 - gy0 > 200 then return nil end
  local removed, nB, wsum = 0, 0, 0
  local R2 = R * R
  for gcy = gy0, gy1 do
    local y = ter.oy + gcy * CELL
    for gcx = gx0, gx1 do
      local x = ter.ox + gcx * CELL
      local rx, ry = x - cx, y - cy
      local f = rx * fwx + ry * fwy
      local s = rx * axx + ry * axy
      if f * f < R2 and s >= lo - rimW - bw and s <= hi + rimW + bw then
        local t, idx = vertexRef(gcx, gcy)
        if t and t.rest[idx] - t.floor[idx] > 0.002 then
          local bottom0 = cz - sqrt(R2 - f * f)
          -- which tyre covers this vertex (a: distance from that tyre's centre line)
          local inT, aIn, hwIn, edgeD = nil, 0, 0, huge
          for k = 1, nt do
            local ty = tyres[k]
            local a = abs(s - ty.o)
            local hw = ty.w * 0.5
            if a <= hw then inT, aIn, hwIn = k, a, hw; break end
            if a - hw < edgeD then edgeD = a - hw end
          end
          if inT then
            local bottom = bottom0
            local sh = aIn - (hwIn - rs)
            if sh > 0 then bottom = bottom + rs - sqrt(max(0, rs * rs - sh * sh)) end
            removed = removed + carve(gcx, gcy, t, idx, bottom, tr, dig, bottom0 - (digMax or 0))
          elseif s > lo and s < hi then
            -- between the tyres of a dual: carved down to a low rounded ridge
            local bottom = bottom0 + rs + ridge * min(1, edgeD / max(1e-3, rs))
            removed = removed + carve(gcx, gcy, t, idx, bottom, tr)
          else
            local aa = (s < lo) and (lo - s) or (s - hi) -- distance outside the tyre group
            if P.bermAtWall then
              local w = bump(aa / (rimW + bw), P.kPeak)
              if w > 0 then
                nB = nB + 1
                bermGX[nB], bermGY[nB], bermW[nB] = gcx, gcy, w
                wsum = wsum + w
              end
            elseif aa <= rimW then
              -- soft rim: the mud beside the tyre sags towards the tyre edge,
              -- fully at the edge, not at all rimW away (cosine falloff)
              local edge = bottom0 + rs
              local cur = decodeZ(t, idx)
              if edge < cur then
                local w = 0.5 * (1 + math.cos(math.pi * aa / rimW)) * (P.kRim or st.rimDepth)
                local fl = min(t.floor[idx], t.rest[idx])
                local target = cur + (max(fl, edge) - cur) * w
                if target < cur then
                  writeVertex(gcx, gcy, target, floor(tr * w))
                  removed = removed + (cur - decodeZ(t, idx))
                end
              end
            else
              local w = bump((aa - rimW) / bw, P.kPeak)
              if w > 0 then
                nB = nB + 1
                bermGX[nB], bermGY[nB], bermW[nB] = gcx, gcy, w
                wsum = wsum + w
              end
            end
          end
        end
      end
    end
  end
  P.distributeBerm(nB, wsum, removed * (P.kBerm or st.bermFraction))
  return gx0, gy0, gx1, gy1
end

-- Swept footprint in one pass (rolling tyre): every vertex is carved once, at the
-- point of the path where the tyre centre passes it (deepest bottom), with the effect
-- of the k footprints of the sampled sweep that would have covered it (flow-back
-- fb^k, rim sag 1-(1-w)^k, spin dig k/n). The sampled sweep evaluated the whole
-- footprint every CELL along the path: ~2R/CELL (6-7) visits per vertex; measured
-- 0.09 ms per wheel report, ~1 ms per frame with 7 trucks.
-- Returns the cell box, or nil when the tyre moves sideways (caller samples instead).
local function stampSwept(p0x, p0y, p0z, dx, dy, dz, L, axx, axy, fwx, fwy, R, tyres, tr, dig, digMax, n)
  local dfw = dx * fwx + dy * fwy
  if dfw < 0 then fwx, fwy, dfw = -fwx, -fwy, -dfw end
  if dfw < 0.5 * L then return nil end
  local dax = dx * axx + dy * axy
  local st = cfg.stamp
  local nt = #tyres
  local lo, hi, minW = huge, -huge, huge
  for k = 1, nt do
    local ty = tyres[k]
    lo, hi = min(lo, ty.o - ty.w * 0.5), max(hi, ty.o + ty.w * 0.5)
    minW = min(minW, ty.w)
  end
  local rs = max(CELL * 0.5, minW * st.shoulderFactor)
  local ridge = rs * ((cfg.dually and cfg.dually.ridge) or 0.6)
  local rimW = max(CELL, st.rimCells * CELL)
  local bw = max(CELL, (hi - lo) / nt * (P.kBermW or st.bermWidthFactor))
  local latExt = max(abs(lo), abs(hi)) + rimW + bw
  -- bow wave: berm ahead of the tyre's front, in the direction it rolls (fw points there)
  local bowW, bowL = P.kBow or 0, (P.kBowLen or st.bowLen or 0.5) * R
  local ahead = bowW > 0 and R + bowL or R
  local ex = abs(axx) * latExt + abs(fwx) * ahead
  local ey = abs(axy) * latExt + abs(fwy) * ahead
  local gx0 = ceil((min(p0x, p0x + dx) - ex - ter.ox) / CELL)
  local gx1 = floor((max(p0x, p0x + dx) + ex - ter.ox) / CELL)
  local gy0 = ceil((min(p0y, p0y + dy) - ey - ter.oy) / CELL)
  local gy1 = floor((max(p0y, p0y + dy) + ey - ter.oy) / CELL)
  if gx1 - gx0 > 300 or gy1 - gy0 > 300 then return nil end
  local sLo, sHi = lo - rimW - bw, hi + rimW + bw
  local fb0 = st.flowBack
  local rimDepth = P.kRim or st.rimDepth
  local removed, nB, wsum = 0, 0, 0
  local R2 = R * R
  local invD = 1 / dfw
  for gcy = gy0, gy1 do
    local ry0 = ter.oy + gcy * CELL - p0y
    for gcx = gx0, gx1 do
      local rx0 = ter.ox + gcx * CELL - p0x
      local f0 = rx0 * fwx + ry0 * fwy
      local u = f0 * invD
      if u < 0 then u = 0 elseif u > 1 then u = 1 end
      local f = f0 - u * dfw
      if bowW > 0 and f >= R and f < R + bowL then
        -- ahead of the end footprint: the bow wave, a rounded mound bow x the tyre's sink
        -- depth high (a shape, not shared volume: shared, it was carved again and recycled
        -- at the berm share every step and stayed ~1 cm)
        local s = rx0 * axx + ry0 * axy - dax
        local u2 = (s - lo + rimW) / (hi - lo + 2 * rimW)
        if u2 > 0 and u2 < 1 then
          local t, idx = vertexRef(gcx, gcy)
          -- untouched ground only: raised in the rut of the axle ahead it was carved away
          -- again a moment later, and the rut flashed (2026-12-22)
          if t and t.track[idx] == 0 and t.rest[idx] - t.floor[idx] > 0.002 then
            local rest = t.rest[idx]
            local dep = rest - (p0z + dz - R)
            if dep > 0 then
              local h = min(P.kBermCap or bermMax, bowW * dep * bump((f - R) / bowL, 0.3) * bump(u2))
              if rest + h > decodeZ(t, idx) + 0.004 then writeVertex(gcx, gcy, rest + h, 0) end
            end
          end
        end
      elseif f * f < R2 then
        local s = rx0 * axx + ry0 * axy - u * dax
        if s >= sLo and s <= sHi then
          local t, idx = vertexRef(gcx, gcy)
          if t and t.rest[idx] - t.floor[idx] > 0.002 then
            -- footprints of the sampled sweep covering this vertex
            local ua, ub = (f0 - R) * invD, (f0 + R) * invD
            if ua < 0 then ua = 0 end
            if ub > 1 then ub = 1 end
            local k = (ub - ua) * n
            if k < 1 then k = 1 end
            local bottom0 = p0z + dz * u - sqrt(R2 - f * f)
            local inT, aIn, hwIn, edgeD = nil, 0, 0, huge
            for q = 1, nt do
              local ty = tyres[q]
              local a = abs(s - ty.o)
              local hw = ty.w * 0.5
              if a <= hw then inT, aIn, hwIn = q, a, hw; break end
              if a - hw < edgeD then edgeD = a - hw end
            end
            if inT then
              local bottom = bottom0
              local sh = aIn - (hwIn - rs)
              if sh > 0 then bottom = bottom + rs - sqrt(max(0, rs * rs - sh * sh)) end
              removed = removed + carve(gcx, gcy, t, idx, bottom, tr, dig and dig * k / n, bottom0 - (digMax or 0), fb0 ^ k)
            elseif s > lo and s < hi then
              local bottom = bottom0 + rs + ridge * min(1, edgeD / max(1e-3, rs))
              removed = removed + carve(gcx, gcy, t, idx, bottom, tr, nil, nil, fb0 ^ k)
            else
              local aa = (s < lo) and (lo - s) or (s - hi)
              if P.bermAtWall then
                local w = bump(aa / (rimW + bw), P.kPeak)
                if w > 0 then
                  nB = nB + 1
                  bermGX[nB], bermGY[nB], bermW[nB] = gcx, gcy, w
                  wsum = wsum + w
                end
              elseif aa <= rimW then
                local edge = bottom0 + rs
                local cur = decodeZ(t, idx)
                if edge < cur then
                  local w = 0.5 * (1 + math.cos(math.pi * aa / rimW)) * rimDepth
                  local wk = 1 - (1 - w) ^ k
                  local fl = min(t.floor[idx], t.rest[idx])
                  local target = cur + (max(fl, edge) - cur) * wk
                  if target < cur then
                    writeVertex(gcx, gcy, target, floor(tr * w))
                    removed = removed + (cur - decodeZ(t, idx))
                  end
                end
              else
                local w = bump((aa - rimW) / bw, P.kPeak)
                if w > 0 then
                  nB = nB + 1
                  bermGX[nB], bermGY[nB], bermW[nB] = gcx, gcy, w
                  wsum = wsum + w
                end
              end
            end
          end
        end
      end
    end
  end
  P.distributeBerm(nB, wsum, removed * (P.kBerm or st.bermFraction))
  return gx0, gy0, gx1, gy1
end

-- Per-kind stamp rules (stamp.kinds) for the stamps that follow: berm share, wall slope
-- and the soil memory state of one wheel (key = vehicle and wheel: a pass identity).
P.soilState = {}
function P.setStampKind(kind, depth, key)
  local st = cfg.stamp
  local K = st.kinds and st.kinds[kind] or nil
  local bf = K and K.bermFraction or st.bermFraction
  if K and (K.bermDepthRef or 0) > 0 then bf = bf * clamp((depth or 0) / K.bermDepthRef, 0.4, 1.6) end
  P.kBerm = bf
  P.kSlope = K and K.maxSlope or st.maxSlope
  local so = st.soil
  if key and so and so.enabled and K and K.soilN then
    local S = P.soilState
    S.key, S.gap = key, so.passGap or 0.6
    S.trainGap = so.trainGap or 10
    S.trainW = max(1, floor((so.trainWeight or 0.25) * 4 + 0.5))
    S.e, S.soften = cfg.ground.snow and K.passE or 2 / (2 * K.soilN + 1), K.soften or 0
    P.soil = S
  else
    P.soil = nil
  end
  P.kRebound = cfg.ground.rebound and K and K.rebound or nil
  P.kRim = K and K.rimDepth or st.rimDepth
  P.kBermCap = min(bermMax, K and K.bermCap or st.bermCap or bermMax)
  P.kPeak = K and K.bermPeak or st.bermPeak or 0.5
  P.kBermW = K and K.bermWidthFactor or nil
  P.kBow = K and K.bow or st.bow or 0
  P.kBowLen = K and K.bowLen or st.bowLen or 0.5
  -- no rim sag: the berm band starts at the tyre wall
  P.bermAtWall = P.kRim <= 0
  return K
end

function P.kindAtWorld(x, y)
  return M.layerKindAt(floor((x - ter.ox) / ter.sq + 0.5), floor((y - ter.oy) / ter.sq + 0.5))
end

-- swept tyre stamp from the previous report to the current one (continuous at speed)
-- W: tyre width (single tyre) or a tyre list (see stampFootprint)
function P.stampWheel(p0x, p0y, p0z, p1x, p1y, p1z, axx, axy, fwx, fwy, R, W, tr, includeStart, dig, digMax)
  if type(W) == 'number' then W = { { o = 0, w = W } } end
  -- screen-space rut overlay (deepnode_overlay sets it while running)
  local ovs = P.overlayStamp
  if ovs then ovs(p0x, p0y, p0z, p1x, p1y, p1z, axx, axy, R, W) end
  if P.printOnly then return end -- not a physical vehicle (P.isPhysical): prints only
  local dx, dy, dz = p1x - p0x, p1y - p0y, p1z - p0z
  local L = sqrt(dx * dx + dy * dy)
  local n = max(1, min(64, ceil(L / CELL)))
  if includeStart and L < 1e-6 then n = 0 end
  local w0 = vWrites
  if n >= 2 and cfg.stamp.sweep ~= false then
    local a, b, c, d = stampSwept(p0x, p0y, p0z, dx, dy, dz, L, axx, axy, fwx, fwy, R, W, tr, dig, digMax, n)
    if a then
      -- rear axles rolling in a finished rut carve nothing: no new wall to slump
      if not P.skipSlump and vWrites ~= w0 then P.slump(a - 1, b - 1, c + 1, d + 1) end
      P.stats.stamps = P.stats.stamps + 1
      return
    end
  end
  local bx0, by0, bx1, by1 = huge, huge, -huge, -huge
  local digStep = dig and dig / max(1, n) or nil
  for k = includeStart and 0 or 1, n do
    local s = k / n
    local a, b, c, d = stampFootprint(p0x + dx * s, p0y + dy * s, p0z + dz * s, axx, axy, fwx, fwy, R, W, tr,
      digStep, digMax)
    if a then bx0, by0, bx1, by1 = min(bx0, a), min(by0, b), max(bx1, c), max(by1, d) end
  end
  if bx0 <= bx1 and vWrites ~= w0 then P.slump(bx0 - 1, by0 - 1, bx1 + 1, by1 + 1) end
  P.stats.stamps = P.stats.stamps + 1
end

-- round dent under a submerged chassis node, swept from its previous position
function P.stampBody(x0, y0, z0, x1, y1, z1)
  local st = cfg.stamp
  local r, rw, skin = st.bodyRadius, st.bodyBermWidth, st.bodySkin
  local ext = r + rw
  local gx0, gx1 = ceil((min(x0, x1) - ext - ter.ox) / CELL), floor((max(x0, x1) + ext - ter.ox) / CELL)
  local gy0, gy1 = ceil((min(y0, y1) - ext - ter.oy) / CELL), floor((max(y0, y1) + ext - ter.oy) / CELL)
  if gx1 - gx0 > 200 or gy1 - gy0 > 200 then return end
  local sx, sy = x1 - x0, y1 - y0
  local l2 = sx * sx + sy * sy
  local removed, nB, wsum = 0, 0, 0
  local tr = floor(clamp(st.trackBase, 0, 1) * 255)
  P.bodyStamp = true
  for gcy = gy0, gy1 do
    local y = ter.oy + gcy * CELL
    for gcx = gx0, gx1 do
      local x = ter.ox + gcx * CELL
      local s = 0
      if l2 > 1e-8 then s = clamp(((x - x0) * sx + (y - y0) * sy) / l2, 0, 1) end
      local px, py = x0 + sx * s, y0 + sy * s
      local d = sqrt((x - px) ^ 2 + (y - py) ^ 2)
      if d < ext then
        local t, idx = vertexRef(gcx, gcy)
        if t and t.rest[idx] - t.floor[idx] > 0.002 then
          if d < r then
            local zc = z0 + (z1 - z0) * s
            local bottom = zc - skin + (r - sqrt(r * r - d * d))
            removed = removed + carve(gcx, gcy, t, idx, bottom, tr)
          else
            local w = bump((d - r) / rw)
            if w > 0 then
              nB = nB + 1
              bermGX[nB], bermGY[nB], bermW[nB] = gcx, gcy, w
              wsum = wsum + w
            end
          end
        end
      end
    end
  end
  P.bodyStamp = false
  P.distributeBerm(nB, wsum, removed * st.bodyBermFraction)
  P.slump(gx0 - 1, gy0 - 1, gx1 + 1, gy1 + 1)
end

-- Hull stamp: the lower envelope of one body collision triangle (bumper, sill, skid plate,
-- tank, panel), so every part of the vehicle in the mud plows it, not only the tyres and
-- the chassis nodes. A cell vertex under the triangle is carved to the triangle's height
-- there; next to it (vertical or steep panels, whose footprint is a line) to the nearest
-- point of the triangle rounded off over stamp.hullEdge m, like the edge of a plate. The
-- displaced volume goes into a berm round the footprint (bodyBermWidth, bodyBermFraction).
local hullPX, hullPY, hullPZ = {}, {}, {}
local function nearestOnSeg(px, py, ax, ay, az, bx, by, bz)
  local sx, sy = bx - ax, by - ay
  local l2 = sx * sx + sy * sy
  local t = 0
  if l2 > 1e-10 then
    t = ((px - ax) * sx + (py - ay) * sy) / l2
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
  end
  local qx, qy = ax + sx * t, ay + sy * t
  return (px - qx) ^ 2 + (py - qy) ^ 2, az + (bz - az) * t
end
function P.stampHullTri(x1, y1, z1, x2, y2, z2, x3, y3, z3)
  local st = cfg.stamp
  local r, rw, skin = st.hullEdge or 0.08, st.bodyBermWidth, st.hullSkin or 0.01
  local ext = r + rw
  local gx0 = ceil((min(x1, x2, x3) - ext - ter.ox) / CELL)
  local gx1 = floor((max(x1, x2, x3) + ext - ter.ox) / CELL)
  local gy0 = ceil((min(y1, y2, y3) - ext - ter.oy) / CELL)
  local gy1 = floor((max(y1, y2, y3) + ext - ter.oy) / CELL)
  if gx1 < gx0 or gy1 < gy0 or gx1 - gx0 > 60 or gy1 - gy0 > 60 then return end
  -- barycentric set-up in the ground plane (degenerate for a vertical panel: edges only)
  local e1x, e1y, e2x, e2y = x2 - x1, y2 - y1, x3 - x1, y3 - y1
  local den = e1x * e2y - e2x * e1y
  local flat = abs(den) > 1e-6
  local inv = flat and 1 / den or 0
  local removed, nB, wsum = 0, 0, 0
  local tr = floor(clamp(st.trackBase, 0, 1) * 255)
  for gcy = gy0, gy1 do
    local y = ter.oy + gcy * CELL
    for gcx = gx0, gx1 do
      local x = ter.ox + gcx * CELL
      local d2, zc = huge, 0
      if flat then
        local px, py = x - x1, y - y1
        local b = (px * e2y - e2x * py) * inv
        local c = (e1x * py - px * e1y) * inv
        if b >= 0 and c >= 0 and b + c <= 1 then d2, zc = 0, z1 + b * (z2 - z1) + c * (z3 - z1) end
      end
      if d2 > 0 then
        local da, za = nearestOnSeg(x, y, x1, y1, z1, x2, y2, z2)
        local db, zb = nearestOnSeg(x, y, x2, y2, z2, x3, y3, z3)
        local dc, zz = nearestOnSeg(x, y, x3, y3, z3, x1, y1, z1)
        d2, zc = da, za
        if db < d2 then d2, zc = db, zb end
        if dc < d2 then d2, zc = dc, zz end
      end
      if d2 < ext * ext then
        local t, idx = vertexRef(gcx, gcy)
        if t and t.rest[idx] - t.floor[idx] > 0.002 then
          local d = sqrt(d2)
          if d < r then
            removed = removed + carve(gcx, gcy, t, idx, zc - skin + (r - sqrt(r * r - d * d)), tr)
          else
            local w = bump((d - r) / rw)
            if w > 0 then
              nB = nB + 1
              bermGX[nB], bermGY[nB], bermW[nB] = gcx, gcy, w
              wsum = wsum + w
            end
          end
        end
      end
    end
  end
  P.distributeBerm(nB, wsum, removed * st.bodyBermFraction)
  return gx0, gy0, gx1, gy1
end

-- hull triangles of one report (stride 10: id, 3 x xyz), swept from their last report in
-- steps of at most hullStep m so a moving bumper leaves a continuous furrow
function P.stampHull(vs, tris)
  local st = cfg.stamp
  local stepMax = st.hullStep or 0.15
  local last = vs.lastTri
  if not last then last = {}; vs.lastTri = last end
  local bx0, by0, bx1, by1 = huge, huge, -huge, -huge
  P.bodyStamp = true
  for k = 1, #tris - 9, 10 do
    local id = tris[k]
    local ok = isFinite(id)
    for q = 1, 9 do if not isFinite(tris[k + q]) then ok = false end end
    if ok then
      for q = 0, 2 do
        hullPX[q + 1], hullPY[q + 1], hullPZ[q + 1] = tris[k + 1 + q * 3], tris[k + 2 + q * 3], tris[k + 3 + q * 3]
      end
      -- a triangle resting in its own dent cuts nothing new: skip it when its lowest corner
      -- is not under the drawn surface there (most reports of a parked or bogged body)
      local lq = 1
      if hullPZ[2] < hullPZ[lq] then lq = 2 end
      if hullPZ[3] < hullPZ[lq] then lq = 3 end
      local sz = surfaceAt(hullPX[lq], hullPY[lq])
      local prev = last[id]
      local moved = prev ~= nil and ((hullPX[lq] - prev[lq * 3 - 2]) ^ 2 + (hullPY[lq] - prev[lq * 3 - 1]) ^ 2 > 0.0025)
      if sz and hullPZ[lq] - (st.hullSkin or 0.01) >= sz and prev and not moved
        and simTime - prev.t < BODY_HOLD * 0.5 then ok = false end
    end
    if ok then
      P.setStampKind(P.kindAtWorld(hullPX[1], hullPY[1]))
      local prev = last[id]
      local n = 1
      if prev and simTime - prev.t < 0.35 then
        local m2 = 0
        for q = 1, 3 do m2 = max(m2, (hullPX[q] - prev[q * 3 - 2]) ^ 2 + (hullPY[q] - prev[q * 3 - 1]) ^ 2) end
        if m2 < st.maxSweep * st.maxSweep then n = min(8, max(1, ceil(sqrt(m2) / stepMax))) else prev = nil end
      else
        prev = nil
      end
      for s = (prev and 1 or n), n do
        local f = s / n
        local function lp(q, c, v) return prev and prev[q * 3 - 3 + c] + (v - prev[q * 3 - 3 + c]) * f or v end
        local gx0, gy0, gx1, gy1 = P.stampHullTri(
          lp(1, 1, hullPX[1]), lp(1, 2, hullPY[1]), lp(1, 3, hullPZ[1]),
          lp(2, 1, hullPX[2]), lp(2, 2, hullPY[2]), lp(2, 3, hullPZ[2]),
          lp(3, 1, hullPX[3]), lp(3, 2, hullPY[3]), lp(3, 3, hullPZ[3]))
        if gx0 then
          if gx0 < bx0 then bx0 = gx0 end
          if gy0 < by0 then by0 = gy0 end
          if gx1 > bx1 then bx1 = gx1 end
          if gy1 > by1 then by1 = gy1 end
        end
      end
      prev = last[id] or {}
      for q = 1, 3 do prev[q * 3 - 2], prev[q * 3 - 1], prev[q * 3] = hullPX[q], hullPY[q], hullPZ[q] end
      prev.t = simTime
      last[id] = prev
      P.stats.hullStamps = (P.stats.hullStamps or 0) + 1
    end
  end
  P.bodyStamp = false
  if bx0 <= bx1 then P.slump(bx0 - 1, by0 - 1, bx1 + 1, by1 + 1) end
end

-- Half-liquid mud: fresh ruts and berms settle back over a few seconds towards the
-- undisturbed surface but keep a share of their deepest/highest state, so a track
-- stays as a soft trough. Per vertex, active tiles only (frozen ruts stay as left).
function P.relaxTiles(dt)
  local st = cfg.stamp
  P.relaxAcc = (P.relaxAcc or 0) + dt
  if P.relaxAcc < 1 / max(0.5, st.relaxHz) then return end
  local alphaStep = 1 - math.exp(-P.relaxAcc / max(0.05, st.relaxTime))
  local alpha = alphaStep
  P.relaxAcc = 0
  local keepLo, keepHi = st.relaxKeep, st.relaxKeepBerm
  local NW = (N + 1) * (N + 1)
  -- settling runs at most relaxWindow s after a tile's last stamp, then snaps to its
  -- final shape in one step: no endless small changes (each change is a mesh rebuild)
  local window = st.relaxWindow or 2.5
  for _, t in pairs(P.act) do
    if t.state == 'active' and t.relaxing then
      if simTime - (t.lastStamp or 0) > window then alpha = 1 else alpha = alphaStep end
      local rut, lo, hi = t.rut, t.peakLo, t.peakHi
      local changed = false
      for k = 0, NW - 1 do
        local c = rut[k]
        if c < 128 then
          local target = 128 - keepLo * (128 - lo[k])
          if c < target - 0.5 then
            local d = floor((target - c) * alpha + 0.5)
            if d < 1 then d = 1 end
            c = min(c + d, floor(target + 0.5))
            rut[k] = c
            changed = true
          end
        elseif c > 128 then
          local target = 128 + keepHi * (hi[k] - 128)
          if c > target + 0.5 then
            local d = floor((c - target) * alpha + 0.5)
            if d < 1 then d = 1 end
            c = max(c - d, floor(target + 0.5))
            rut[k] = c
            changed = true
          end
        end
      end
      if changed then
        t.dirty = true
      end
      if not changed or alpha >= 1 then t.relaxing = false end
    end
  end
end

-- settle a tile to its end shape at once (it freezes now: frozen ruts do not settle)
function P.finishRelax(t)
  if not (t.relaxing or t.bermMaxC > 128) then return end
  local st = cfg.stamp
  local keepLo, keepHi = st.relaxKeep, st.relaxKeepBerm
  local rut, lo, hi = t.rut, t.peakLo, t.peakHi
  for k = 0, (N + 1) * (N + 1) - 1 do
    local c = rut[k]
    if c < 128 then
      -- (instantSettle: settled when written)
      local target = st.instantSettle and c or floor(128 - keepLo * (128 - lo[k]) + 0.5)
      if c < target then rut[k] = target end
    elseif c > 128 then
      local target = floor(128 + keepHi * (hi[k] - 128) + 0.5)
      if c > target then rut[k] = target end
    end
  end
  t.relaxing, t.bermMaxC = false, 0
  t.dirty = true
end

M.stampWheelForTests = P.stampWheel
M.stampBodyForTests = P.stampBody

-------------------------------------------------------------------------------
-- vehicles
-------------------------------------------------------------------------------
function P.newVehState(vid)
  return { id = vid, sent = {}, lastWheel = {}, lastNode = {}, configured = false, lastStream = 0,
    tyres = {}, lod = 1, stats = nil, box = nil }
end

-------------------------------------------------------------------------------
-- liquid mud (stamp.liquid)
-------------------------------------------------------------------------------
-- Wet mud flows. Round every vehicle in a liquid kind a window of the rut grid runs a
-- shallow-water pipe model (O'Brien & Hodgins 1995): every grid edge carries a flux that
-- the height difference accelerates (gravity) and viscosity damps, so the mud the tyre
-- pushes aside runs back round it, piles against it and sloshes before it settles. The
-- tyre is a solid obstacle (no flux into or out of the cells it fills): mud never sticks
-- to it, it flows round it and closes in behind the last axle (P.liquidHold). Bingham yield: below `yield` slope
-- the mud holds (ruts stay ruts); only disturbed mud (dug, berm, tyre track) gives mud
-- away, undisturbed mud (pre-rutted roads included) only receives. The window follows
-- the vehicle cell by cell (flow state carried) and keeps flowing `life` s after it left. Writes go through writeVertex (tile copies,
-- physics floor, rebuild flags), only once a change passes minStep; the rest is carried.
P.liqWin = {}     -- vehicle id -> its window
P.liqTyres = {}   -- wheel key -> its tyre at the last report (obstacle while fresh)

function P.liquidKind(x, y)
  local lc = cfg.stamp.liquid
  if not lc or lc.enabled == false then return nil end
  local f = lc.kinds and lc.kinds[P.kindAtWorld(x, y) or 'mud']
  return (f and f > 0) and f or nil
end

-- a wheel report: the tyre is an obstacle until the next one
-- lead: m along fw that the rut is already carved ahead of the tyre (predictive stamping)
function P.liquidTyre(vid, wi, px, py, pz, axx, axy, fwx, fwy, R, Wt, lead)
  local kf = P.liquidKind(px, py)
  if not kf then return end
  local lo, hi
  if type(Wt) == 'table' then
    lo, hi = huge, -huge
    for _, ty in ipairs(Wt) do lo, hi = min(lo, ty.o - ty.w * 0.5), max(hi, ty.o + ty.w * 0.5) end
  else
    lo, hi = -0.5 * (Wt or 0.3), 0.5 * (Wt or 0.3)
  end
  P.liqTyres[vid * 64 + wi] = { px, py, pz, axx, axy, fwx, fwy, R, lo, hi, simTime, vid, kf, lead or 0 }
end

-- Stretch of a tyre's track (from, to, m along its heading) where the mud holds still: up to
-- the next tyre ahead in the same track, and over the part carved ahead of the tyre. Mud that
-- ran back in between two axles was carved out again by the next one, and the rut flashed.
function P.liquidHold(ty)
  local f0, f1 = 0, 0
  local ld = ty[14]
  if ld > 0.02 then f1 = ld + ty[8] elseif ld < -0.02 then f0 = ld - ty[8] end
  local nxt = huge
  for _, o in pairs(P.liqTyres) do
    if o ~= ty and o[12] == ty[12] then
      local dx, dy = o[1] - ty[1], o[2] - ty[2]
      local f, s = dx * ty[6] + dy * ty[7], dx * ty[4] + dy * ty[5]
      if f > 0.1 and f < nxt and s + o[10] > ty[9] and s + o[9] < ty[10] then nxt = f end
    end
  end
  if nxt < huge then f1 = max(f1, nxt) end
  return f0, f1
end

-- window over [gx0, gx0 + Gx) x [gy0, gy0 + Gy); flow state of the old one carried over
local function liqWindow(old, gx0, gy0, Gx, Gy)
  local n = Gx * Gy
  -- plain 1-based Lua tables, not ffi arrays: since the 2026-11-21 game update (LuaJIT FFI
  -- bounds fix, CVE-2026-133528) no trace that indexes cdata compiles, so ffi loops run in
  -- the interpreter (this step: 0.37 -> 3.2 ms/frame, 8 trucks). Cell k (0-based) is [k + 1].
  local function arr() local t = tnew(n, 0) for k = 1, n do t[k] = 0 end return t end
  local w = {
    gx0 = gx0, gy0 = gy0, Gx = Gx, Gy = Gy, kf = old and old.kf or 1, last = old and old.last or simTime,
    acc = old and old.acc or 0, rep = old and old.rep or 0, -- s since the last step, report it followed
    h = arr(), fl = arr(), res = arr(), qx = arr(), qy = arr(), out = arr(), ok = arr(), obs = arr(), dist = arr(),
    seen = arr(), -- surface height after the last step
  }
  if old then
    for j = max(gy0, old.gy0), min(gy0 + Gy, old.gy0 + old.Gy) - 1 do
      for i = max(gx0, old.gx0), min(gx0 + Gx, old.gx0 + old.Gx) - 1 do
        local k, ko = (j - gy0) * Gx + (i - gx0), (j - old.gy0) * old.Gx + (i - old.gx0)
        w.res[k + 1], w.qx[k + 1], w.qy[k + 1] = old.res[ko + 1], old.qx[ko + 1], old.qy[ko + 1]
        w.seen[k + 1] = old.seen[ko + 1]
      end
    end
  end
  return w
end

local function liqStep(w, dt, lc)
  local Gx, Gy, h, fl, res, ok, obs, dist = w.Gx, w.Gy, w.h, w.fl, w.res, w.ok, w.obs, w.dist
  local qx, qy, out, seen = w.qx, w.qy, w.out, w.seen
  local gx0, gy0 = w.gx0, w.gy0
  local n = Gx * Gy
  local any = false
  -- sync from the tiles (the stamps wrote since the last step)
  for j = 0, Gy - 1 do
    for i = 0, Gx - 1 do
      local k = j * Gx + i
      local t, idx = vertexRef(gx0 + i, gy0 + j)
      if t and t.state == 'active' and t.rest[idx] - t.floor[idx] > 0.002 then
        h[k + 1] = decodeZ(t, idx) + res[k + 1]
        fl[k + 1] = min(t.floor[idx], t.rest[idx])
        ok[k + 1] = 1
        dist[k + 1] = (t.rut[idx] ~= 128 or t.track[idx] > 0) and 1 or 0
        any = true
      else
        ok[k + 1], res[k + 1], qx[k + 1], qy[k + 1] = 0, 0, 0, 0
      end
      obs[k + 1] = 0
    end
  end
  if not any then return false end
  -- obstacles: grid vertices inside a tyre
  for _, ty in pairs(P.liqTyres) do
    local px, py, pz, axx, axy, fwx, fwy, R, lo, hi = ty[1], ty[2], ty[3], ty[4], ty[5], ty[6], ty[7], ty[8], ty[9], ty[10]
    local f0, f1 = P.liquidHold(ty)
    local a, b, lat = min(f0, -R), max(f1, R), max(abs(lo), abs(hi)) + 0.03
    local ex, ey = lat * abs(axx), lat * abs(axy)
    local i0 = max(0, floor((px + min(a * fwx, b * fwx) - ex - ter.ox) / CELL) - gx0)
    local i1 = min(Gx - 1, ceil((px + max(a * fwx, b * fwx) + ex - ter.ox) / CELL) - gx0)
    local j0 = max(0, floor((py + min(a * fwy, b * fwy) - ey - ter.oy) / CELL) - gy0)
    local j1 = min(Gy - 1, ceil((py + max(a * fwy, b * fwy) + ey - ter.oy) / CELL) - gy0)
    for j = j0, j1 do
      for i = i0, i1 do
        local k = j * Gx + i
        if ok[k + 1] == 1 then
          local rx, ry = ter.ox + (gx0 + i) * CELL - px, ter.oy + (gy0 + j) * CELL - py
          local s = rx * axx + ry * axy
          local f = rx * fwx + ry * fwy
          if s > lo - 0.03 and s < hi + 0.03
            and (f > f0 and f < f1 or f * f < R * R and h[k + 1] > pz - sqrt(R * R - f * f) - 0.03) then
            obs[k + 1] = 1
          end
        end
      end
    end
  end
  -- fluxes: gravity on the height step beyond the yield step, viscous damping
  local g = (lc.gravity or 9.81) * (lc.depthRef or 0.12) * w.kf / CELL
  local yStep = (lc.yield or 0.45) * CELL
  local damp = max(0, 1 - (lc.damping or 2.5) * dt)
  local stop = max(0, 1 - 12 * dt)
  for j = 0, Gy - 1 do
    for i = 0, Gx - 1 do
      local k = j * Gx + i
      for e = 1, 2 do
        local k2 = e == 1 and k + 1 or k + Gx
        local q = e == 1 and qx or qy
        local inside = (e == 1 and i < Gx - 1) or (e == 2 and j < Gy - 1)
        if inside and ok[k + 1] == 1 and ok[k2 + 1] == 1 and obs[k + 1] == 0 and obs[k2 + 1] == 0 and (dist[k + 1] == 1 or dist[k2 + 1] == 1) then
          local d = h[k + 1] - h[k2 + 1]
          local v = q[k + 1]
          if d > yStep then v = v * damp + dt * g * (d - yStep)
          elseif d < -yStep then v = v * damp + dt * g * (d + yStep)
          else v = v * stop end
          -- undisturbed mud only receives
          if (v > 0 and dist[k + 1] == 0) or (v < 0 and dist[k2 + 1] == 0) then v = 0 end
          q[k + 1] = v
        else
          q[k + 1] = 0
        end
      end
    end
  end
  -- outflow per vertex at most its mud above the floor
  for k = 0, n - 1 do
    local o = 0
    if ok[k + 1] == 1 then
      if qx[k + 1] > 0 then o = o + qx[k + 1] end
      if qy[k + 1] > 0 then o = o + qy[k + 1] end
      if k % Gx > 0 and qx[k] < 0 then o = o - qx[k] end
      if k >= Gx and qy[k - Gx + 1] < 0 then o = o - qy[k - Gx + 1] end
    end
    out[k + 1] = o
  end
  for k = 0, n - 1 do
    local o = out[k + 1] * dt
    local avail = h[k + 1] - fl[k + 1]
    if o > 0 and o > avail then
      local s = max(0, avail) / o
      if qx[k + 1] > 0 then qx[k + 1] = qx[k + 1] * s end
      if qy[k + 1] > 0 then qy[k + 1] = qy[k + 1] * s end
      if k % Gx > 0 and qx[k] < 0 then qx[k] = qx[k] * s end
      if k >= Gx and qy[k - Gx + 1] < 0 then qy[k - Gx + 1] = qy[k - Gx + 1] * s end
    end
  end
  -- heights; a vertex is rewritten once its change passes minStep (the rest is carried), or with
  -- the stamp that just rewrote it: the berm of a report and the flow owed there show as one
  -- change (held back to minStep, the flow took two reports' berm away at once: a sawtooth)
  local minStep = lc.minStep or 0.01
  local moving = false
  P.liqWriting = true
  for j = 0, Gy - 1 do
    for i = 0, Gx - 1 do
      local k = j * Gx + i
      if ok[k + 1] == 1 and obs[k + 1] == 0 then
        local dh = -qx[k + 1] - qy[k + 1]
        if i > 0 then dh = dh + qx[k] end
        if j > 0 then dh = dh + qy[k - Gx + 1] end
        dh = dh * dt
        local r = res[k + 1] + dh
        local z = h[k + 1] - res[k + 1]
        if r > minStep or r < -minStep or (r > 1e-3 or r < -1e-3) and abs(z - seen[k + 1]) > 1e-4 then
          local nh = h[k + 1] + dh
          writeVertex(gx0 + i, gy0 + j, nh, 0)
          P.stats.liqWrites = (P.stats.liqWrites or 0) + 1
          local t, idx = vertexRef(gx0 + i, gy0 + j)
          seen[k + 1] = t and decodeZ(t, idx) or nh
          res[k + 1] = nh - seen[k + 1]
        else
          seen[k + 1] = z
          res[k + 1] = r
        end
        if dh > 2e-4 or dh < -2e-4 then moving = true end
      end
    end
  end
  P.liqWriting = nil
  return moving
end

function P.liquidStep(dt)
  local lc = cfg.stamp.liquid
  if not lc or lc.enabled == false or dt <= 0 then return end
  -- per vehicle: the box round its fresh tyres plus margin; the window follows it
  local box = {}
  for key, ty in pairs(P.liqTyres) do
    if simTime - ty[11] > 0.25 then
      P.liqTyres[key] = nil
    else
      local ext = max(abs(ty[9]), abs(ty[10])) + ty[8] + (lc.margin or 1.0)
      local b = box[ty[12]]
      if not b then b = { huge, huge, -huge, -huge, ty[13], 0 }; box[ty[12]] = b end
      b[6] = max(b[6], ty[11])
      b[1], b[2] = min(b[1], ty[1] - ext), min(b[2], ty[2] - ext)
      b[3], b[4] = max(b[3], ty[1] + ext), max(b[4], ty[2] + ext)
    end
  end
  local maxG = max(10, floor((lc.maxSize or 12) / CELL))
  for vid, b in pairs(box) do
    local gx0, gy0 = floor((b[1] - ter.ox) / CELL), floor((b[2] - ter.oy) / CELL)
    local Gx = min(maxG, ceil((b[3] - ter.ox) / CELL) - gx0 + 1)
    local Gy = min(maxG, ceil((b[4] - ter.oy) / CELL) - gy0 + 1)
    local w = P.liqWin[vid]
    if w then
      -- keep the size unless it must grow or can shrink a lot (fewer reallocations)
      if Gx <= w.Gx and Gx > w.Gx - 8 then gx0 = gx0 - floor((w.Gx - Gx) / 2); Gx = w.Gx end
      if Gy <= w.Gy and Gy > w.Gy - 8 then gy0 = gy0 - floor((w.Gy - Gy) / 2); Gy = w.Gy end
    end
    if not w or w.gx0 ~= gx0 or w.gy0 ~= gy0 or w.Gx ~= Gx or w.Gy ~= Gy then
      w = liqWindow(w, gx0, gy0, Gx, Gy)
      P.liqWin[vid] = w
    end
    w.last, w.kf = simTime, b[5]
  end
  -- A window flows right after its vehicle's report, so that the berm the report piled up and
  -- the flow that levels it reach the screen as one change (on a clock of its own the flow took
  -- 20-30 mm back between two reports: the mud beside a digging tyre flashed). Without reports
  -- it runs at hz. Steps of 1 / hz at most (stable for the wave speed on a 0.2 m grid).
  local h = 1 / max(10, lc.hz or 20)
  local life = lc.life or 1.5
  for vid, w in pairs(P.liqWin) do
    local b = box[vid]
    w.acc = min(0.1, w.acc + dt)
    if simTime - w.last > life then
      P.liqWin[vid] = nil
    elseif b and b[6] > w.rep or w.acc >= (b and 0.1 or h) then
      local n = ceil(w.acc / h - 1e-6)
      local moving
      for _ = 1, n do moving = liqStep(w, w.acc / n, lc) end
      w.acc, w.rep = 0, b and b[6] or w.rep
      -- a window whose vehicle left flows until it settles or its life ends
      if not moving and not b then P.liqWin[vid] = nil end
    end
  end
end

function P.configureVehicle(vid)
  local veh = getObjectByID(vid)
  if not veh then return end
  local vs = P.vehs[vid] or P.newVehState(vid)
  P.vehs[vid] = vs
  local payload = {
    ter = { ox = ter.ox, oy = ter.oy, sq = ter.sq, ts = TS, key = KEY },
    report = cfg.report,
    dually = cfg.dually,
    lod = vs.lod or 1,
  }
  veh:queueLuaCommand('extensions.load("deepnode_vehicle")')
  veh:queueLuaCommand('if deepnode_vehicle then deepnode_vehicle.configure(' .. serialize(payload) .. ') end')
  vs.sent = {}
  vs.lastWheel = {}
  vs.lastNode = {}
  vs.configured = true
  vs.lastStream = -huge
end

-- The rest/depth grid of a tile never changes while it lives, so its command string is
-- built once and shared by every vehicle it is sent to.
function P.tilePayload(t)
  if t.payload then return t.payload end
  local W = TS + 1
  local r, d = {}, {}
  for k = 0, W * W - 1 do
    local rest, flo = t.vRest[k], t.vFloor[k]
    r[k + 1] = sfmt('%.3f', rest)
    local dep = rest - flo
    d[k + 1] = sfmt('%.3f', (t.vMem[k] ~= 0 and dep > 0) and dep or 0)
  end
  t.payload = sfmt('if deepnode_vehicle then deepnode_vehicle.setTile(%d,%d,%d,{%s},{%s}) end',
    t.key, t.gx0, t.gy0, table.concat(r, ','), table.concat(d, ','))
  return t.payload
end

-- Stream rest-surface/depth grids of the tiles round each vehicle's footprint box to its
-- VM: the box plus boxMargin, plus the distance it covers in two stream intervals.
P.streamBox = {}
function P.streamTiles()
  local margin = (cfg.ring.boxMargin or 3) + 1
  local b = P.streamBox
  for vid, vs in pairs(P.vehs) do
    if vs.configured and simTime - vs.lastStream >= cfg.ring.streamInterval then
      vs.lastStream = simTime
      local veh = getObjectByID(vid)
      if veh then
        local p = veh:getPosition()
        if p and isFinite(p.x) and isFinite(p.y) then
          local want = {}
          b.cx, b.cy, b.fx, b.fy, b.hl, b.hw = P.vehicleBox(vs, veh, p)
          b.ex = abs(b.fx) * b.hl + abs(b.fy) * b.hw
          b.ey = abs(b.fy) * b.hl + abs(b.fx) * b.hw
          local v = veh:getVelocity()
          local sp = (v and isFinite(v.x) and isFinite(v.y)) and sqrt(v.x * v.x + v.y * v.y) or 0
          local R = margin + min(sp, 40) * 2 * cfg.ring.streamInterval
          local tx0, tx1 = floor((b.cx - b.ex - R - ter.ox) / TILE), floor((b.cx + b.ex + R - ter.ox) / TILE)
          local ty0, ty1 = floor((b.cy - b.ey - R - ter.oy) / TILE), floor((b.cy + b.ey + R - ter.oy) / TILE)
          if tx1 - tx0 <= 64 and ty1 - ty0 <= 64 then
            for ty = ty0, ty1 do
              for tx = tx0, tx1 do
                local t = tiles[ty * KEY + tx]
                if t then
                  local x0, y0 = ter.ox + tx * TILE, ter.oy + ty * TILE
                  if P.rectBoxDist2(x0, y0, x0 + TILE, y0 + TILE, b) <= R * R then want[t.key] = t end
                end
              end
            end
          end
          local sentNow = 0
          for key, t in pairs(want) do
            if not vs.sent[key] and sentNow < cfg.ring.maxTilesPerStream then
              veh:queueLuaCommand(P.tilePayload(t))
              vs.sent[key] = true
              sentNow = sentNow + 1
            end
          end
          for key in pairs(vs.sent) do
            if not want[key] then
              vs.sent[key] = nil
              veh:queueLuaCommand(sfmt('if deepnode_vehicle then deepnode_vehicle.dropTile(%d) end', key))
            end
          end
        end
      end
    end
  end
end

-- wheel definitions from the vehicle (array order; pitfall 5)
-- flat stride 13: index, hubNode1, hubNode2, treadNode, treadRadius, treadWidth,
-- tyre count (1 or 2), tyre 1 offset/width, tyre 2 offset/width (offsets along hub1->hub2),
-- rim radius (0 = unknown), 1 when the tyre widths are visual (from the tyre meshes)
P.DEF_STRIDE = 13
function M.onWheelDefs(vid, flat)
  if not running or type(flat) ~= 'table' then return end
  local vs = P.vehs[vid]
  local defs = {}
  local S = P.DEF_STRIDE
  for k = 1, #flat - S + 1, S do
    local i, n1, n2, tn, R, W = flat[k], flat[k + 1], flat[k + 2], flat[k + 3], flat[k + 4], flat[k + 5]
    if isFinite(i) and isFinite(n1) and isFinite(n2) and isFinite(tn) and isFinite(R) and isFinite(W)
      and R > 0.05 and R < 3 and W > 0.02 and W < 2 then
      local tyres = { { o = 0, w = W } }
      local nt, o1, w1, o2, w2 = flat[k + 6], flat[k + 7], flat[k + 8], flat[k + 9], flat[k + 10]
      local rimR, vis = flat[k + 11], flat[k + 12] == 1
      if nt == 2 and isFinite(o1) and isFinite(w1) and isFinite(o2) and isFinite(w2)
        and w1 > 0.03 and w2 > 0.03 and abs(o1) < 1.5 and abs(o2) < 1.5 then
        tyres = { { o = o1, w = w1, vis = vis }, { o = o2, w = w2, vis = vis } }
      elseif nt == 1 and isFinite(o1) and isFinite(w1) and w1 > 0.03 and abs(o1) < 1.5 then
        -- single tyre centred on its tread nodes (o1), visual width or jbeam-like width
        tyres = { { o = o1, w = w1, vis = vis } }
      end
      if not (isFinite(rimR) and rimR > 0.05 and rimR < R * 0.95) then rimR = nil end
      defs[#defs + 1] = { index = floor(i), n1 = floor(n1), n2 = floor(n2), tread = floor(tn), R = R, W = W, tyres = tyres,
        rimR = rimR }
      if vs then vs.tyres[floor(i)] = tyres end
    end
  end
  -- the road shader masks these tyres (overlay roadVehicles: hub nodes read every frame)
  if vs then vs.wheelDefs = defs end
  local wm = P.mod('wheelMud')
  if wm then wm.setWheelDefs(vid, defs) end
end

-- tyre water level per wheel from the vehicle: flat stride 2 (index, share 0..1)
function M.onWheelWater(vid, flat)
  if not running or type(flat) ~= 'table' then return end
  local wm = P.mod('wheelMud')
  if not wm or not wm.onWheelWater then return end
  for k = 1, #flat - 1, 2 do
    local i, f = flat[k], flat[k + 1]
    if isFinite(i) and isFinite(f) then wm.onWheelWater(vid, floor(i), clamp(f, 0, 1)) end
  end
end

-- once a second from each vehicle: wheels in mud, chassis candidates, mud tiles held,
-- vehicle Lua KB, LOD, footprint hull nodes
function M.onVehicleStats(vid, wheels, cands, ntiles, luaKB, lod, hull)
  local vs = P.vehs[vid]
  if not vs then return end
  local s = vs.stats or {}
  s.wheels, s.cands, s.tiles, s.luaKB, s.lod, s.hull =
    wheels or 0, cands or 0, ntiles or 0, luaKB or 0, lod or 1, hull or 0
  s.t = simTime
  vs.stats = s
end

-- Footprint of a vehicle's main body (parts that broke loose left out), oriented with its
-- heading: centre, forward unit vector, half length, half width. Sent at report.boxHz
-- when it moved. The active tiles are the tiles near these boxes.
-- px, py: the vehicle position the box was measured at; between two updates (and while
-- the message travels) the box moves with the vehicle.
function M.onVehicleBox(vid, cx, cy, fx, fy, hl, hw, px, py)
  if not running then return end
  local vs = P.vehs[vid]
  if not vs then return end
  if not (isFinite(cx) and isFinite(cy) and isFinite(fx) and isFinite(fy) and isFinite(hl) and isFinite(hw)) then return end
  local fl = sqrt(fx * fx + fy * fy)
  if fl < 0.5 or hl < 0 or hw < 0 or hl > 60 or hw > 60 then return end
  local b = vs.box or {}
  b.cx, b.cy, b.fx, b.fy, b.hl, b.hw = cx, cy, fx / fl, fy / fl, hl, hw
  if isFinite(px) and isFinite(py) then b.px, b.py = px, py else b.px, b.py = nil, nil end
  b.t = simTime
  vs.box = b
end

P.REPORT_STRIDE = 18
-- wheels flat stride 18: i, hub xyz, axle xyz, forward x y, wheel load (N, the wheel's own
-- down force), radius, width, immersion, slip, |omega|, drive torque (N m), tyre air
-- pressure over ambient (Pa, -1 = unknown), m the tyre is squashed under the hub
-- nodes flat stride 4: cid, x, y, z

-- Vehicles that change the ground (ring.physicalVehicles): 'all', 'player' (the player's
-- vehicle only) or 'near' (the player's and every vehicle within ring.physicalRange m of
-- the camera). The others only paint screen-space prints (overlay) and coat their tyres:
-- no stamps, so no rut meshes, uploads or floor writes for them.
function P.isPhysical(vid)
  local mode = cfg.ring.physicalVehicles or 'all'
  if mode == 'all' then return true end
  local pid = be:getPlayerVehicleID(0)
  if vid == pid then return true end
  if mode ~= 'near' or not P.camx then return false end
  local veh = getObjectByID(vid)
  local p = veh and veh:getPosition()
  if not p then return false end
  local r = cfg.ring.physicalRange or 40
  return (p.x - P.camx) ^ 2 + (p.y - P.camy) ^ 2 < r * r
end

function M.onMudReport(vid, w, nodes, tris)
  if not running then return end
  local vs = P.vehs[vid]
  if not vs then return end
  local st = cfg.stamp
  local phys = P.isPhysical(vid)
  P.printOnly = not phys
  local wm = P.mod('wheelMud')
  -- vehicles beyond meshRange (lod >= 3): no slump pass (half the stamp time); their
  -- ruts are only seen later, frozen
  P.skipSlump = (vs.lod or 1) >= 3
  local guide = nil
  local heavyGuide = cfg.physics.mode == 'heavy' and cfg.physics.heavy and cfg.physics.heavy.rutGuide
    and cfg.physics.heavy.rutGuide.enabled ~= false
  local plowCfg = cfg.physics.plow
  if plowCfg and plowCfg.enabled == false then plowCfg = nil end
  local plow, plowN = nil, nil
  local G = cfg.ground
  -- plow: the mud ahead is sampled along the vehicle's own (smooth) velocity, not along
  -- report-to-report positions of a hub or node (they jitter with the suspension)
  local pvx, pvy = 0, 0
  if plowCfg or G.side or G.grip then
    local veh = getObjectByID(vid)
    local vv = veh and veh:getVelocity()
    if vv and isFinite(vv.x) and isFinite(vv.y) then pvx, pvy = vv.x, vv.y end
  end
  if type(w) == 'table' then
    for k = 1, #w - P.REPORT_STRIDE + 1, P.REPORT_STRIDE do
      local wi = w[k]
      local px, py, pz = w[k + 1], w[k + 2], w[k + 3]
      local ax, ay, az = w[k + 4], w[k + 5], w[k + 6]
      local fx, fy = w[k + 7], w[k + 8]
      local load = w[k + 9]
      local R, W, d, slip, om = w[k + 10], w[k + 11], w[k + 12], w[k + 13], w[k + 14]
      local torque = w[k + 15]
      if not isFinite(torque) then torque = 0 end
      local air = w[k + 16]
      local pg = isFinite(air) and air >= 0 and air + G.carcass or nil
      local flat = isFinite(w[k + 17]) and w[k + 17] or 0
      local ok = isFinite(wi) and isFinite(px) and isFinite(py) and isFinite(pz) and isFinite(ax) and isFinite(ay)
        and isFinite(az) and isFinite(fx) and isFinite(fy) and isFinite(R) and isFinite(W) and isFinite(d)
        and isFinite(slip) and isFinite(om) and R > 0.05 and R < 3 and W > 0.02 and W < 2
      if ok then
        wi = floor(wi)
        local ah = sqrt(ax * ax + ay * ay)
        local prev = vs.lastWheel[wi]
        -- Predictive stamping: the rut is carved up to where the wheel will be when the
        -- new mesh shows (P.stampLead, the measured report-to-screen latency), so the rut
        -- front reaches the tyre instead of trailing it by speed x latency. The swept
        -- stamp starts at the last stamped (predicted) end, so the rut stays continuous.
        -- Velocity from the last two reports (actual positions), lightly smoothed.
        local tgx, tgy = px, py
        local pzs = pz -- hub height the stamp uses (lowered by slip sinkage below)
        if prev and prev.ax then
          local dtv = simTime - prev.at
          if dtv > 1e-3 and dtv < 0.3 then
            local vx, vy = (px - prev.ax) / dtv, (py - prev.ay) / dtv
            if prev.vx then vx, vy = prev.vx * 0.4 + vx * 0.6, prev.vy * 0.4 + vy * 0.6 end
            prev.vx, prev.vy = vx, vy
            local lead = P.stampLead or 0
            tgx, tgy = px + vx * lead, py + vy * lead
          end
        end
        if ah > 0.5 then -- axle roughly horizontal: the tyre rolls on the ground
          local axx, axy = ax / ah, ay / ah
          local fwx, fwy = -axy, axx
          if fwx * fx + fwy * fy < 0 then fwx, fwy = -fwx, -fwy end
          local spin = max(0, slip)
          -- a wheel standing still and not spinning has nothing new to carve: re-stamping
          -- it fights the settling pass (carve down, settle up, carve down...) and keeps
          -- its tiles rebuilding forever
          -- (prev.cx is the actual position at the last stamp, so slow creeping still adds up)
          local still = prev and prev.cx and (px - prev.cx) ^ 2 + (py - prev.cy) ^ 2 < 0.0004 and spin < 0.5
          local tr = floor(clamp(st.trackBase + st.trackSpinGain * spin + st.trackDepthGain * max(0, d), 0, 1) * 255)
          local Wt = vs.tyres[wi] or W
          if heavyGuide and phys and d > 0.01 then
            -- lateral force from the rut walls under this tyre (before its own stamp)
            local tw = W
            if type(Wt) == 'table' then
              local lo, hi = huge, -huge
              for _, ty in ipairs(Wt) do lo = min(lo, ty.o - ty.w * 0.5); hi = max(hi, ty.o + ty.w * 0.5) end
              if hi > lo then tw = hi - lo end
            end
            local f = P.rutGuide(px, py, axx, axy, tw, isFinite(load) and load or 3500)
            guide = guide or {}
            guide[#guide + 1] = sfmt('%d,%.0f', wi, f)
          end
          -- spin dig, scaled by this wheel's share of the vehicle weight
          local ref = st.refWheelLoad or 3500
          local ls = clamp((isFinite(load) and load > 0) and load / ref or 1, 0.3, 3)
          local rdt = prev and clamp(simTime - prev.t, 0, 0.1) or (1 / 30)
          local dig = (st.spinDigRate or 0) * spin * rdt * ls
          local digMax = sqrt(ls)
          -- drive torque digs: a driven wheel pulling hard (traction force over its load
          -- above torqueDigStart) churns the mud under it even before it spins, so under
          -- hard throttle the driven axle (the rear of a rear-wheel-drive car) squats into
          -- the mud while the free-rolling wheels stay on top
          local tq = st.torqueDigRate or 0
          if tq > 0 and d > 0 and abs(torque) > 0 then
            local q = abs(torque) / R / max(isFinite(load) and load or ref, ref * 0.2)
            local q0 = st.torqueDigStart or 0.25
            if q > q0 then dig = dig + tq * min(q - q0, 1.5) * rdt * ls end
          end
          -- slip ratio of a spinning wheel, skid ratio of a braked one (0..1)
          local sr = spin / max(0.5, om * R)
          local skid = clamp(-slip / max(1, om * R - slip), 0, 1)
          -- ground kind under the hub: berms, wall slope, soil memory, slip sinkage
          local K = P.setStampKind(P.kindAtWorld(px, py), d, (vid % 2000) * 32 + wi % 32)
          digMax = digMax * (K and K.spinDigMax or st.spinDigMax or 0)
          if K then
            local sd = K.spinDig or 1
            dig, digMax = dig * sd, digMax * sd
            -- slip sinkage: s = slip ratio (P.slipSink); a locked wheel digs like a spinning one
            local s = sr
            if G.skid then s = max(s, (skid - G.skidStart) / (1 - G.skidStart)) end
            local slipF = P.slipSink(K.slipBeta, s)
            if G.slipCurve then -- it takes some shear travel to build up
              local f0 = prev and prev.slipF or 0
              slipF = f0 + (slipF - f0) * (1 - math.exp(-rdt / G.slipTime))
              if prev then prev.slipF = slipF end
            end
            local rest = st.bearing ~= false and K.kphi and d > 0 and P.restAt(px, py)
            if rest then
              -- Bearing sinkage (Bekker rigid wheel, Wong "Theory of Ground Vehicles"):
              -- z = (3 W / ((3 - n) (kc + b kphi) sqrt(D)))^(2 / (2n + 1)) from the wheel's
              -- load W, width b and diameter D, deeper with slip. The rut is carved to that
              -- depth below the undisturbed surface, not to the tyre bottom: the tyre also
              -- sinks into the engine's soft layer, so carving to it compounded (floor
              -- lowered, tyre sank again: a parked Percheron went 0.25 -> 0.45 m, 2026-11-08).
              local n = K.soilN or 0.5
              local zb = (3 * (isFinite(load) and load > 0 and load or ref)
                / ((3 - n) * ((K.kc or 0) + W * K.kphi) * sqrt(2 * R))) ^ (2 / (2 * n + 1))
              pzs = rest - zb * (1 + slipF) + R
            elseif d > 0 then
              -- carve to the tyre bottom; ground.sinkScale: x the depth this wheel makes
              -- against the reference wheel, bounded, or floor and tyre chase each other down
              local z = d
              if G.sinkScale and K.sinkRef then
                z = min(max(d - flat, 0), G.sinkCap * K.sinkRef) * P.sinkScale(K, isFinite(load) and load > 0 and load or ref, W, R, pg)
              end
              local extra = slipF * min(z, R * 0.5)
              pzs = pz + d - z - extra
              -- spin digging goes on from there, not on top of it
              if G.slipCurve then digMax = max(0, digMax - extra) end
            end
          end
          if prev then prev.still, prev.spin, prev.R = still, spin, R end
          -- the predicted end follows the ground: with the height of here the rut came out
          -- too shallow (or missing) downhill and too deep uphill
          local r0, r1 = P.restAt(px, py), P.restAt(tgx, tgy)
          local dzl = r0 and r1 and r1 - r0 or 0
          -- bulldozing drag of the mud ahead of the tyre (before its own stamp carves it):
          -- from the predicted end, the last stamp already carved the ground up to there
          local fDrag, fSide, grip = 0, 0, 1
          local wl = (isFinite(load) and load > 0) and load or ref
          if phys and G.grip and K and d > 0 then
            local sp = sqrt(pvx * pvx + pvy * pvy)
            -- shear in any direction builds the grip: spin, skid or sliding sideways
            grip = P.soilGrip(K, wl, W, R, d - flat, pg, max(sr, skid, abs(pvx * axx + pvy * axy) / max(1, sp)))
            if sp < 0.3 and om * R < 0.3 then grip = max(1, grip) end -- standing: static grip
          end
          if plowCfg and phys then
            local b = W
            if type(Wt) == 'table' then
              local lo, hi = huge, -huge
              for _, ty in ipairs(Wt) do lo = min(lo, ty.o - ty.w * 0.5); hi = max(hi, ty.o + ty.w * 0.5) end
              if hi > lo then b = hi - lo end
            end
            local cap = (plowCfg.maxLoadShare or 0.6) * wl
            -- ahead along the tyre's heading, on the side the vehicle moves to
            local along = pvx * fwx + pvy * fwy
            local ahead = (plowCfg.lookAhead or 0.6) * R
            local bull = 1
            if G.compact then
              -- rolling: compaction of the soil not packed yet; bulldozing as the wheel locks
              bull = G.skid and clamp((skid - 0.5) / 0.4, 0, 1) or 0
              local sg = along < 0 and -1 or 1
              local s = abs(along) > 0.02 and surfaceAt(tgx + fwx * sg * ahead, tgy + fwy * sg * ahead)
              if s and K then
                -- (the squashed tyre's bottom is `flat` higher; d less the soil ahead is not)
                local z0 = max(d - (s - (pz - R + dzl)), K.plowFree or 0)
                fDrag = min(cap, G.compactGain * P.compactDrag(K, wl, R, min(d - flat, R), z0)) * (1 - bull)
              end
            end
            if bull > 0 then
              fDrag = fDrag + bull * P.plowForce(K, tgx, tgy, pz - R + dzl, fwx * along, fwy * along, b, ahead, cap,
                K and K.plowFree)
            end
            -- sideways: the tyre's length in the mud pushes the rut wall (the vehicle scales it
            -- by the sine of its slip angle)
            local across = pvx * axx + pvy * axy
            if G.side and K and abs(across) > 0.05 then
              local o = (b * 0.5 + 0.15) * (across < 0 and -1 or 1)
              local s = surfaceAt(px + axx * o, py + axy * o)
              local h = s and min(s - (pz - R), R) or 0
              local free = K.plowFree or 0
              if h > free then
                fSide = min(cap, G.sideGain * 2 * sqrt(max(0, h * (2 * R - h))) * (P.sidePerWidth(K, h) - P.sidePerWidth(K, free)))
              end
            end
          end
          if fDrag > 0 or fSide > 0 or grip ~= 1 then
            plow = plow or {}
            plow[#plow + 1] = sfmt('%d,%.0f,%.0f,%.3f', wi, fDrag, fSide, grip)
          end
          if still then
            -- skip
          elseif prev and simTime - prev.t < 0.35 and (tgx - prev.x) ^ 2 + (tgy - prev.y) ^ 2 < st.maxSweep * st.maxSweep then
            pzs = pzs + dzl
            P.stampWheel(prev.x, prev.y, prev.z, tgx, tgy, pzs, axx, axy, fwx, fwy, R, Wt, tr, false, dig, digMax)
          else
            tgx, tgy = px, py -- jump or first report: no prediction from a stale speed
            P.stampWheel(px, py, pzs, px, py, pzs, axx, axy, fwx, fwy, R, Wt, tr, true, dig, digMax)
          end
          -- the tyre is an obstacle for the liquid mud (inside this block: axx..fwy and Wt
          -- are its locals; called after it they were nil and liqStep threw every frame)
          if phys then P.liquidTyre(vid, wi, px, py, pz, axx, axy, fwx, fwy, R, Wt,
            (tgx - px) * fwx + (tgy - py) * fwy) end
        end
        -- tyre mud only on soft ground: the tile meshes (and so the vehicle's reports)
        -- also cover the hard squares at the mud's edge, where mudLayerAt falls back to
        -- the zone/default kind; a tyre rolling there picked up "mud" of that kind and
        -- changed its coat colour (and kind) out of the mud
        if wm and P.softAtWorld(px, py) then
          local e, kind = M.mudLayerAt(px, py)
          wm.onWheelMud(vid, wi, d, slip, om, R, simTime, kind, e, px, py)
        end
        if not (prev and prev.still) then
          prev = prev or {}
          prev.x, prev.y, prev.z = tgx, tgy, pzs
          prev.cx, prev.cy = px, py
        end
        prev.ax, prev.ay, prev.at = px, py, simTime
        prev.t = simTime
        vs.lastWheel[wi] = prev
      end
    end
  end
  if guide or vs.guided then
    local veh = getObjectByID(vid)
    if veh then
      veh:queueLuaCommand('if deepnode_vehicle then deepnode_vehicle.setGuide({' .. (guide and table.concat(guide, ',') or '') .. '}) end')
    end
    vs.guided = guide ~= nil
  end
  -- body dents only where they are drawn (vehicles within meshRange, lod < 3): the
  -- chassis nodes under the mud were ~25 stamps per frame with 7 trucks
  P.soil = nil
  if phys and type(nodes) == 'table' and (vs.lod or 1) < 3 then
    for k = 1, #nodes - 3, 4 do
      local cid, x, y, z = nodes[k], nodes[k + 1], nodes[k + 2], nodes[k + 3]
      if isFinite(cid) and isFinite(x) and isFinite(y) and isFinite(z) then
        local K = P.setStampKind(P.kindAtWorld(x, y)) -- wall slope of the kind (no soil memory)
        local prev = vs.lastNode[cid]
        -- the belly / axle / bumper plows the mud ahead of it (before its own dent)
        if plowCfg then
          local f = P.plowForce(K, x, y, z, pvx, pvy,
            plowCfg.bodyWidth or 0.12, plowCfg.bodyAhead or 0.3, plowCfg.nodeMax or 6000)
          if f > 0 then
            plowN = plowN or {}
            plowN[#plowN + 1] = sfmt('%d,%.0f', cid, f)
          end
        end
        if prev and simTime - prev.t < 0.35 and (x - prev.x) ^ 2 + (y - prev.y) ^ 2 < st.maxSweep * st.maxSweep then
          P.stampBody(prev.x, prev.y, prev.z, x, y, z)
        else
          P.stampBody(x, y, z, x, y, z)
        end
        prev = prev or {}
        prev.x, prev.y, prev.z, prev.t = x, y, z, simTime
        vs.lastNode[cid] = prev
      end
    end
  end
  -- body nodes come every bodyEvery-th report: their forces stay until the next ones (the
  -- vehicle keeps each list until it is replaced or 0.35 s old)
  if plow or plowN or vs.plowed then
    local veh = getObjectByID(vid)
    if veh then
      veh:queueLuaCommand(sfmt('if deepnode_vehicle and deepnode_vehicle.setPlow then deepnode_vehicle.setPlow({%s},%s,%.2f) end',
        plow and table.concat(plow, ',') or '', plowN and '{' .. table.concat(plowN, ',') .. '}' or 'nil', plowCfg and plowCfg.vRef or 0.4))
    end
    vs.plowed = plow ~= nil or plowN ~= nil
  end
  if phys and type(tris) == 'table' and #tris >= 10 and (vs.lod or 1) < 3 and cfg.stamp.hull ~= false then
    P.stampHull(vs, tris)
  end
  -- later stamps (relax, other callers) use the global rules
  P.soil, P.kBerm, P.kSlope, P.kRim, P.kRebound = nil, nil, nil, nil, nil
  P.kBermCap, P.kPeak, P.kBow, P.kBowLen, P.bermAtWall, P.kBermW = nil, nil, nil, nil, nil, nil
  P.printOnly, P.bodyStamp = false, false
end

-------------------------------------------------------------------------------
-- rings
-------------------------------------------------------------------------------
P.cxs = {}
P.cys = {}
P.ncent = 0
P.vehCenters = {}
P.boxes = {}
P.nbox = 0
P.desired = {}
P.desiredList = {}
P.desiredDist = {}

function P.addCenter(x, y)
  if not (isFinite(x) and isFinite(y)) then return end
  P.ncent = P.ncent + 1
  P.cxs[P.ncent], P.cys[P.ncent] = x, y
end

-- An oriented box in the ground plane: centre, forward unit vector, half length along
-- it, half width across. ex/ey: half extents of its axis-aligned bounds. Its centre is
-- also a centre point (sector loading follows the centre points) unless noCenter
-- (vehicles beyond ring.meshRange from the camera: their ruts are stamped, not meshed).
function P.addBox(cx, cy, fx, fy, hl, hw, noCenter)
  if not (isFinite(cx) and isFinite(cy)) then return nil end
  P.nbox = P.nbox + 1
  local b = P.boxes[P.nbox]
  if not b then b = {}; P.boxes[P.nbox] = b end
  b.cx, b.cy, b.fx, b.fy, b.hl, b.hw = cx, cy, fx, fy, hl, hw
  b.ex = abs(fx) * hl + abs(fy) * hw
  b.ey = abs(fy) * hl + abs(fx) * hw
  if not noCenter then P.addCenter(cx, cy) end
  return b
end

-- Current footprint box of a vehicle (world): the last box it sent, moved by how far the
-- vehicle went since. Before the first box arrives: a 5 m square round its position.
function P.vehicleBox(vs, veh, p)
  local b = vs and vs.box
  if b then
    local dx, dy = 0, 0
    if b.px and p then dx, dy = p.x - b.px, p.y - b.py end
    if dx * dx + dy * dy < 400 then return b.cx + dx, b.cy + dy, b.fx, b.fy, b.hl, b.hw end
  end
  local fx, fy = 1, 0
  local d = veh:getDirectionVector()
  if d and isFinite(d.x) and isFinite(d.y) then
    local l = sqrt(d.x * d.x + d.y * d.y)
    if l > 1e-3 then fx, fy = d.x / l, d.y / l end
  end
  return p.x, p.y, fx, fy, 2.5, 2.5
end

function P.gatherCenters()
  P.ncent = 0
  P.nbox = 0
  tclear(P.vehCenters)
  local camx, camy, camz = core_camera.getPositionXYZ()
  if not (isFinite(camx) and isFinite(camy)) then camx, camy = nil, nil end
  P.camx, P.camy = camx, camy
  local cand = {}
  for vid, vs in pairs(P.vehs) do
    local veh = getObjectByID(vid)
    if veh then
      local p = veh:getPosition()
      if p and isFinite(p.x) and isFinite(p.y) and isFinite(p.z) then
        local dc = camx and sqrt((p.x - camx) ^ 2 + (p.y - camy) ^ 2) or 0
        if dc <= cfg.ring.vehicleRange then
          local v = veh:getVelocity()
          local vx, vy = 0, 0
          if v and isFinite(v.x) and isFinite(v.y) then vx, vy = v.x, v.y end
          local cx, cy, fx, fy, hl, hw = P.vehicleBox(vs, veh, p)
          cand[#cand + 1] = { x = cx, y = cy, z = p.z, vx = vx, vy = vy, d = dc, vid = vid,
            fx = fx, fy = fy, hl = hl, hw = hw }
        end
      end
    end
  end
  table.sort(cand, P.byD)
  local R = cfg.ring.boxMargin or 3
  -- Vehicles beyond meshRange of the camera keep digging (tile data, stamps) but load
  -- no sectors and get no tile meshes: their uploads cost frame time and engine memory
  -- for ruts nobody can see at that distance. Meshes follow when the camera comes near.
  local meshR = cfg.ring.meshRange or huge
  for i = 1, min(#cand, cfg.ring.maxVehicles) do
    local c = cand[i]
    local far = c.d > meshR
    P.vehCenters[#P.vehCenters + 1] = c
    c.box = P.addBox(c.x, c.y, c.fx, c.fy, c.hl, c.hw, far)
    if c.box then c.box.own, c.box.veh = true, true end
    local s = sqrt(c.vx * c.vx + c.vy * c.vy)
    if s > 1 then
      -- the footprint moved ahead along the velocity: at least one box at any speed above
      -- 1 m/s, spaced so that neighbouring boxes plus their margins touch
      local ux, uy = c.vx / s, c.vy / s
      local look = max(s * cfg.ring.lookaheadTime, cfg.ring.minLookahead or 0)
      local along = abs(ux * c.fx + uy * c.fy) * c.hl + abs(-ux * c.fy + uy * c.fx) * c.hw
      local n = clamp(ceil(look / max(1, 2 * along + 2 * R)), 1, cfg.ring.maxLookaheadPoints)
      for k = 1, n do
        local o = look * k / n
        local b = P.addBox(c.x + ux * o, c.y + uy * o, c.fx, c.fy, c.hl, c.hw, far)
        if b then b.own, b.veh = k == 1, false end
      end
    end
  end
  P.updateLods()
  return camx, camy
end

-- Vehicles with an active ring run full-rate reports; the others run at 1/farLod
-- (they get no new tiles, but keep the ones they hold until the next stream).
P.lodCheck = 0
function P.updateLods()
  P.lodCheck = P.lodCheck - 1
  if P.lodCheck > 0 then return end
  P.lodCheck = 15 -- frames
  local far = max(1, floor(cfg.ring.farLod or 1))
  local nearD = cfg.ring.lodNearDist or 40
  local inRing = {}
  -- beyond meshRange nothing of the vehicle's ruts is drawn now: lowest rate (the swept
  -- stamp keeps the ruts continuous up to stamp.maxSweep per report)
  local meshR = cfg.ring.meshRange or huge
  for _, c in ipairs(P.vehCenters) do inRing[c.vid] = (c.d <= nearD) and 1 or (c.d > meshR and far or min(2, far)) end
  for vid, vs in pairs(P.vehs) do
    local want = inRing[vid] or far
    if vs.configured and vs.lod ~= want then
      vs.lod = want
      local veh = getObjectByID(vid)
      if veh then veh:queueLuaCommand('if deepnode_vehicle then deepnode_vehicle.setLod(' .. want .. ') end') end
    end
  end
end
M.getVehicleCenters = function() return P.vehCenters end
-- footprint and look-ahead box centres (sector loading follows these too)
M.getCenterPoints = function() return P.cxs, P.cys, P.ncent end
M.getBoxes = function() return P.boxes, P.nbox end

-- squared distance of a point to an oriented box (0 inside)
function P.pointBoxDist2(px, py, b)
  local dx, dy = px - b.cx, py - b.cy
  local f = abs(dx * b.fx + dy * b.fy) - b.hl
  local r = abs(-dx * b.fy + dy * b.fx) - b.hw
  if f < 0 then f = 0 end
  if r < 0 then r = 0 end
  return f * f + r * r
end

-- Squared distance between the axis-aligned rectangle x0..x1, y0..y1 and box b (0 when
-- they overlap). Separating axes: the rectangle's x and y, the box's forward and side.
-- When they are apart the closest pair is a corner of one against the other.
function P.rectBoxDist2(x0, y0, x1, y1, b)
  local cx, cy, fx, fy = b.cx, b.cy, b.fx, b.fy
  local apart = cx + b.ex < x0 or cx - b.ex > x1 or cy + b.ey < y0 or cy - b.ey > y1
  if not apart then
    local hx, hy = (x1 - x0) * 0.5, (y1 - y0) * 0.5
    local dx, dy = x0 + hx - cx, y0 + hy - cy
    if abs(dx * fx + dy * fy) > b.hl + abs(fx) * hx + abs(fy) * hy then
      apart = true
    elseif abs(-dx * fy + dy * fx) > b.hw + abs(fy) * hx + abs(fx) * hy then
      apart = true
    end
  end
  if not apart then return 0 end
  local best = huge
  local lx, ly, wx, wy = fx * b.hl, fy * b.hl, -fy * b.hw, fx * b.hw
  for k = 1, 4 do
    local sl = (k <= 2) and 1 or -1
    local sw = (k % 2 == 1) and 1 or -1
    local px, py = cx + sl * lx + sw * wx, cy + sl * ly + sw * wy
    local ex = max(x0 - px, 0, px - x1)
    local ey = max(y0 - py, 0, py - y1)
    local d = ex * ex + ey * ey
    if d < best then best = d end
  end
  local d = P.pointBoxDist2(x0, y0, b); if d < best then best = d end
  d = P.pointBoxDist2(x1, y0, b); if d < best then best = d end
  d = P.pointBoxDist2(x0, y1, b); if d < best then best = d end
  d = P.pointBoxDist2(x1, y1, b); if d < best then best = d end
  return best
end

-- squared distance of tile (tx,ty) to the nearest footprint or look-ahead box
-- (ownOnly: only vehicle boxes and their first look-ahead box; 'veh': vehicle boxes only)
function P.tileMinDist2(tx, ty, ownOnly)
  local best = huge
  local x0, y0 = ter.ox + tx * TILE, ter.oy + ty * TILE
  local x1, y1 = x0 + TILE, y0 + TILE
  for c = 1, P.nbox do
    local b = P.boxes[c]
    if ownOnly and not b.own then goto continue end
    if ownOnly == 'veh' and not b.veh then goto continue end
    -- lower bound from the box's axis-aligned bounds: skip boxes that cannot be nearer
    local gx = max(b.cx - b.ex - x1, 0, x0 - b.cx - b.ex)
    local gy = max(b.cy - b.ey - y1, 0, y0 - b.cy - b.ey)
    if gx * gx + gy * gy < best then
      local d = P.rectBoxDist2(x0, y0, x1, y1, b)
      if d < best then best = d end
      if best == 0 then return 0 end
    end
    ::continue::
  end
  return best
end

function P.updateRing()
  local R = cfg.ring.boxMargin or 3
  tclear(P.desired)
  tclear(P.desiredDist)
  local nd = 0
  for c = 1, P.nbox do
    local b = P.boxes[c]
    local tx0, tx1 = floor((b.cx - b.ex - R - ter.ox) / TILE), floor((b.cx + b.ex + R - ter.ox) / TILE)
    local ty0, ty1 = floor((b.cy - b.ey - R - ter.oy) / TILE), floor((b.cy + b.ey + R - ter.oy) / TILE)
    for ty = ty0, ty1 do
      for tx = tx0, tx1 do
        if P.inTerrain(tx, ty) then
          local key = ty * KEY + tx
          if not P.desired[key] and not P.emptyTiles[key] then
            local d2 = P.tileMinDist2(tx, ty)
            if d2 <= R * R then
              P.desired[key] = true
              nd = nd + 1
              P.desiredList[nd] = key
              P.desiredDist[key] = d2
            end
          end
        end
      end
    end
  end
  for k = nd + 1, #P.desiredList do P.desiredList[k] = nil end
  table.sort(P.desiredList, P.byDesiredDist)

  local timer = newTimer()
  local prepared = 0
  local canPrep = true
  for k = 1, nd do
    local key = P.desiredList[k]
    local t = tiles[key]
    if t then
      t.lastUse = simTime
      if t.state == 'frozen' then P.reactivate(t) end
    elseif canPrep then
      if prepared >= cfg.ring.maxPreparePerUpdate or timer:stop() > cfg.ring.prepBudgetMs then
        canPrep = false
      else
        local tx, ty = key % KEY, floor(key / KEY)
        local nt = P.prepareTile(tx, ty)
        prepared = prepared + 1
        if nt then P.addActive(nt) end
      end
    end
  end

  -- an active tile outside every box margin freezes after ring.freezeDelay s
  local delay = cfg.ring.freezeDelay or 1
  local toDemote = nil
  for _, t in pairs(P.act) do
    if t.state == 'active' then
      if P.desired[t.key] then
        t.outSince = nil
      else
        t.outSince = t.outSince or simTime
        if simTime - t.outSince >= delay then
          toDemote = toDemote or {}
          toDemote[#toDemote + 1] = t
        end
      end
    end
  end
  if toDemote then for _, t in ipairs(toDemote) do P.demote(t) end end
  if P.frozenCount > cfg.ring.frozenLimit + (P.prePinned or 0) then P.enforceFrozenLimit() end
end

P.bigCode = 7
-- Every terrain square written since the tile's last build lies under a vehicle body:
-- its footprint box grown by ring.bodyHideMargin (the truck hides them from a camera
-- above/behind; the margin takes in the berms beside the tyres).
function P.dirtyHidden(t)
  local hideM = cfg.ring.bodyHideMargin or 0.5
  local sqm = ter.sq
  local W = TS + 1
  for sq in pairs(t.dsq) do
    local px = t.x0 + (sq % W + 0.5) * sqm
    local py = t.y0 + (floor(sq / W) + 0.5) * sqm
    local inside = false
    for k = 1, P.nbox do
      local b = P.boxes[k]
      if b.veh then
        local dx, dy = px - b.cx, py - b.cy
        if abs(dx * b.fx + dy * b.fy) <= b.hl + hideM and abs(-dx * b.fy + dy * b.fx) <= b.hw + hideM then
          inside = true
          break
        end
      end
    end
    if not inside then return false end
  end
  return true
end

-- mesh replace tokens (cfg.ring.maxMeshBuildsPerSec)
P.buildTokens = 0
function P.refillBuildTokens(dt)
  local rate = cfg.ring.maxMeshBuildsPerSec or 0
  if rate <= 0 then P.buildTokens = huge; return end
  if P.buildTokens == huge then P.buildTokens = 0 end
  P.buildTokens = min(cfg.ring.meshBuildBurst or rate, P.buildTokens + rate * (dt or 0))
end
-- reserve: tokens that must stay after this one (kept for tiles being dug)
function P.takeBuildToken(reserve)
  if P.buildTokens < 1 + (reserve or 0) then return false end
  P.buildTokens = P.buildTokens - 1
  return true
end
M.takeBuildToken = function(reserve) return P.takeBuildToken(reserve) end

-- Camera view cone for the fast rut path (refreshed once per rebuild pass). A tile is in
-- view when its centre lies within the screen's diagonal half-angle (+8 degrees and its
-- own size); tiles right next to the camera always count.
P.view = { x = 0, y = 0, z = 0, fx = 0, fy = 1, fz = 0, cosA = 0.5, ok = false }
function P.viewConeCalc()
  local v = P.view
  local p, f = core_camera.getPosition(), core_camera.getForward()
  local l = sqrt(f.x * f.x + f.y * f.y + f.z * f.z)
  if l < 1e-6 then error('no forward') end
  v.x, v.y, v.z = p.x, p.y, p.z
  v.fx, v.fy, v.fz = f.x / l, f.y / l, f.z / l
  local fov = core_camera.getFovDeg and core_camera.getFovDeg() or 60
  local half = math.atan(math.tan(math.rad(fov) * 0.5) * 2.04) + math.rad(8)
  v.cosA = math.cos(min(half, math.rad(85)))
end
-- no closure per call (a new function per frame stopped LuaJIT traces, jit.v FNEW)
function P.updateViewCone()
  P.view.ok = pcall(P.viewConeCalc)
end
-- point (+ radius) inside the camera view cone (same cone as the fast rut path)
function M.pointInView(x, y, z, r)
  local v = P.view
  if not v.ok then return true end
  local dx, dy, dz = x - v.x, y - v.y, z - v.z
  local d = sqrt(dx * dx + dy * dy + dz * dz)
  if d < (r or 0) * 1.5 + 1 then return true end
  return (dx * v.fx + dy * v.fy + dz * v.fz) / d >= v.cosA - (r or 0) / d
end
function P.tileInView(t)
  local v = P.view
  if not v.ok then return true end
  local dx, dy = t.x0 + TILE * 0.5 - v.x, t.y0 + TILE * 0.5 - v.y
  local dz = (t.vRest and t.vRest[0] or v.z) - v.z
  local d = sqrt(dx * dx + dy * dy + dz * dz)
  if d < TILE * 1.5 then return true end
  return (dx * v.fx + dy * v.fy + dz * v.fz) / d >= v.cosA - TILE * 0.75 / d
end

-- Mesh-on-screen snapshot per tile (heights as last uploaded) for minVisibleChange.
function P.snapshotShown(t)
  local NW = N + 1
  local sh = t.shown
  if not sh then sh = arrN(NW * NW); t.shown = sh end
  for idx = 0, NW * NW - 1 do sh[idx] = decodeZ(t, idx) end
end

-- largest |height now - height on screen| of a tile (m); huge without a snapshot
function P.shownChange(t)
  local sh = t.shown
  if not sh then return huge end
  local mx = 0
  for idx = 0, (N + 1) * (N + 1) - 1 do
    local d = decodeZ(t, idx) - sh[idx]
    if d < 0 then d = -d end
    if d > mx then mx = d end
  end
  return mx
end

-- s a new rut stays covered after its upload: the replaced mesh (or the sector mesh, for a
-- tile's first mesh) is drawn pool.hideFrames longer and lies above it; 0 = same object
function P.heldTime(before, after)
  return after ~= before and (cfg.pool.hideFrames or 3) * (P.simDt or 0) or 0
end

P.rebuildList = {}
-- tiles built without their decal copies while dug (tileMesh.buildTile) rebuild once quiet
function P.decalQuiet()
  P.decalCheckT = (P.decalCheckT or 0) + 1
  if P.decalCheckT % 6 ~= 0 then return end
  for _, t in pairs(tiles) do
    local w = t.decalWait
    if w and simTime >= w and not t.dirty then
      if t.lastStamp and t.lastStamp + (cfg.roads.overlayQuiet or 1) > simTime then
        t.decalWait = t.lastStamp + (cfg.roads.overlayQuiet or 1)
      else
        t.decalWait = nil
        t.decalForce = true -- not a visible rut change: must not be skipped as too small
        t.dirty = true
      end
    end
  end
end

function P.rebuildTiles()
  local tm = P.mod('tileMesh')
  local gpu = P.gpu
  local n = 0
  P.decalQuiet()
  local minGap = 1 / max(1, cfg.ring.tileRebuildHz)
  -- Tiles within ownMeshRadius of a vehicle or its lookahead points get their own mesh
  -- before the wheels arrive, so their sector already leaves them out. Otherwise a fresh
  -- rut stays hidden under the sector surface (only 1.5 cm lower) until that sector is
  -- rebuilt, and ruts appear late while driving from tile to tile.
  local ownR = cfg.ring.ownMeshRadius or 3
  -- < 0: no own mesh for untouched tiles at all (the sector draws them; measured on
  -- gridmap_v2 with 8 trucks: ~54 uploads per 12 s run saved, same rut lag)
  local ownR2 = ownR >= 0 and ownR * ownR or -1
  -- Camera first: the mesh replace cap is shared by every vehicle, so tiles the player
  -- sees rebuild at tileRebuildHz while tiles far from the camera (AI digging 50 m away)
  -- drop to farRebuildHz; the rate falls off between camNearDist and camFarDist.
  local nearD, farD = cfg.ring.camNearDist or 30, cfg.ring.camFarDist or 90
  local farGap = 1 / max(0.5, cfg.ring.farRebuildHz or 3)
  local meshR = cfg.ring.meshRange or huge
  local meshR2 = (meshR + TILE) * (meshR + TILE)
  local settleGap = 1 / max(0.5, cfg.ring.settleRebuildHz or 2)
  local liqGap = 1 / max(0.2, cfg.stamp.liquid and cfg.stamp.liquid.rebuildHz or 1)
  local bodyWait = cfg.ring.bodyMaxWait or 1.5
  local bodyFreshGap = (cfg.ring.bodyFreshHz or 0) > 0 and 1 / cfg.ring.bodyFreshHz or nil
  local bodyFreshDist = cfg.ring.bodyFreshDist or 20
  local smallWait = cfg.ring.smallChangeWait or 0.4
  local borderGap = cfg.ring.borderRebuildGap or 1
  -- rut code steps (2.7 mm each for a 0.35 m deep mud) that count as a visible change
  P.bigCode = max(1, floor((cfg.ring.bigChange or 0.02) / max(0.05, cfg.layers.defaultSinkDepth or 0.3) * 128 + 0.5))
  -- fast path: a fresh rut front (P.lastFresh) near the camera and inside its view cone
  -- rebuilds at tileRebuildHz; every other change (axles behind deepening the rut,
  -- settling, tiles out of view or far away) at most at deepenRebuildHz
  local freshWin = cfg.ring.freshWindow or 0.25
  local deepenGap = 1 / max(0.5, cfg.ring.deepenRebuildHz or 8)
  local digNear = cfg.ring.digNearDist or 50
  P.updateViewCone()
  for pass = 1, 2 do for _, t in pairs(pass == 1 and P.act or P.own) do
    -- a frozen tile that kept its own mesh still gets the rebuild it was waiting for
    -- (a rut written across its edge just before it froze), else its edge stays cracked
    local frozenOwn = t.state == 'frozen' and t.obj ~= nil and t.dirty
    -- beyond meshRange: stays dirty (no mesh) until the camera comes near
    if (t.state == 'active' or frozenOwn) and P.camDist2(t) <= meshR2 then
      local need = t.dirty
      if not need and t.borderDirty and simTime - t.lastBuild >= borderGap then need = true; t.dirty = true end
      local d2 = nil
      if not need and not t.obj and t.state == 'active' then
        d2 = P.tileMinDist2(t.tx, t.ty, true)
        if d2 <= ownR2 then need = true; t.dirty = true end
      end
      if need then
        local dc = sqrt(P.camDist2(t))
        local f = clamp((dc - nearD) / max(1, farD - nearD), 0, 1)
        local gap = minGap + (max(minGap, farGap) - minGap) * f
        -- no tyre on it for 0.3 s: only settling changes it (relax), slowly
        if t.lastStamp and simTime - t.lastStamp > 0.3 then gap = max(gap, settleGap) end
        -- changed only by the liquid flow since its last build: liquid.rebuildHz
        if t.liqDirty and not t.stampDirty then gap = max(gap, liqGap) end
        local inView = P.tileInView(t)
        local seen = dc <= digNear and inView
        t.digNow = seen and t.lastFresh ~= nil and simTime - t.lastFresh < freshWin
        -- a rut being deepened in view (axles behind): first in line after the fresh fronts
        t.seenDeepen = seen and not t.digNow and t.rutted and t.lastStamp ~= nil and simTime - t.lastStamp < 1
        -- out of view, already meshed, no border change: defer (deadline below)
        if not inView and t.obj and t.built and t.pendSince and not t.borderDirty
          and simTime - t.pendSince < (cfg.ring.outViewMaxDefer or 4) then
          gap = huge
        end
        if not t.digNow then gap = max(gap, deepenGap) end
        -- new ruts all under a vehicle body (front/middle axles) are hidden by it: wait
        -- until they come out behind it (rut lag counts from then), at most bodyMaxWait
        local wait = false
        if t.obj and not t.bigChange and t.pendSince and simTime - t.pendSince < smallWait then
          wait = true
        elseif t.ndsq and t.ndsq > 0 and t.obj and P.dirtyHidden(t) then
          -- a fresh front in view is not hidden: the ground between the wheels shows from
          -- a side or chase camera (the front axle lies inside the box, so the rut showed
          -- only once it came out at mid truck); it rebuilds at bodyFreshHz instead
          if t.digNow and bodyFreshGap and dc <= bodyFreshDist then gap = max(gap, bodyFreshGap)
          else wait = simTime - (t.pendSince or simTime) < bodyWait end
        elseif t.pendSince and not t.visSince then
          t.visSince = simTime
        end
        -- a GPU tile takes every change at once: no upload to wait for
        t.gpu = gpu and gpu.wants(t) or nil
        if t.gpu or not wait and simTime - t.lastBuild >= gap or not t.built or not t.obj or t.uncovered and inView then
          n = n + 1
          P.rebuildList[n] = t
          t.sortD = d2 or P.tileMinDist2(t.tx, t.ty, true)
          -- tiles being dug right now first (nearest the camera first), then the rest;
          -- look-ahead meshes for untouched tiles come last
          local dug = t.rutted and t.lastStamp and simTime - t.lastStamp < 1
          -- order: fresh fronts in view (nearest first), then earliest deadline: the change
          -- became visible (visSince / pendSince) + the target latency of its class
          if t.digNow then
            t.prio = dc * dc + (dug and 0 or 1e7)
          else
            local since = t.visSince or t.pendSince or simTime
            local target = inView and (cfg.ring.inViewTarget or 0.3) or (cfg.ring.outViewTarget or 1.5)
            t.prio = 1e5 + (since + target - simTime) * 1e3 + dc + (dug and 0 or 1e7)
          end
          if t.gpu then t.prio = -1 end
        end
      end
    end
  end end
  for k = n + 1, #P.rebuildList do P.rebuildList[k] = nil end
  if n == 0 then return end
  table.sort(P.rebuildList, P.byPrio)
  local timer = newTimer()
  local fm = P.mod('farMesh')
  local reserve = cfg.ring.prebuildReserve or 0
  local done = 0
  -- Tiles being dug near the camera (rut speed first): they rebuild at tileRebuildHz
  -- whatever the frame-rate governor says, up to digMaxPerFrame per frame; their upload
  -- time is still charged to the shared account, so sectors and settling wait instead.
  local digR2 = (cfg.ring.digNearDist or 50) ^ 2
  -- 6, not 16: a burst of dig uploads made frames of 20-50 ms between frames under 13
  -- (4 Percherons, gridmap_v2, 2026-11-08: 16 -> 6 = 49.6 -> 52.5 fps, low1 27 -> 31, same
  -- rut lag; with a 60 fps cap 45.7 -> 45.8, low1 28 -> 31; 4: +2 fps more, front lag +20 ms)
  -- (3: no frames over 45 ms with 8 trucks but rut lag +45 ms: rejected, visuals first)
  local digMax = cfg.ring.digMaxPerFrame or 6
  -- only under a frame cap (vsync / fps limiter): uncapped it gained nothing and fresh-rut
  -- lag rose ~10 ms (2026-12-03)
  local digMsMax = P.frameCap and cfg.ring.digMsMax or 1e9
  local digDone = 0
  -- Every frame that draws a freshly uploaded mesh costs the engine ~1 ms (shadow pass,
  -- measured; size does not matter): dig uploads only every digEvery-th frame, all
  -- together (2 at 60-80 fps = 30-40 Hz).
  local digEvery = max(1, floor(cfg.ring.digEvery or 1))
  if digEvery > 1 and (tm.frame() % digEvery) ~= 0 then digMax = 0 end
  -- a frame reserved for a tyre material reload (wheelMud, ~17 ms with 8 trucks sharing the
  -- material) runs it alone: with the dig uploads on top those frames took 28-37 ms
  if tm.reservedFor and tm.reservedFor() == 'M' then digMax = 0 end
  -- ruts deepened in view by the axles behind take the fast path too (ring.deepenFast):
  -- through the shared budget they waited 0.6 s on average behind the fresh fronts
  -- (8 trucks, gridmap_v2, 2026-11-07), which read as ruts lagging the truck
  local deepenFast = cfg.ring.deepenFast ~= false
  for k = 1, n do
    local t = P.rebuildList[k]
    local dig = t.digNow and t.prio <= digR2 or deepenFast and t.seenDeepen
    if t.gpu then
      dig = false -- no upload: outside every budget below
    elseif dig then
      -- and at most digMsMax ms of uploads in the frame (at least one dig): six first meshes
      -- of fresh tiles made 8-11 ms upload frames that a 60 fps cap shows as stutter
      if digDone >= digMax or (digDone > 0 and tm.uploadMsThisFrame() >= digMsMax) then break end
    elseif done >= cfg.ring.maxTileBuildsPerFrame or (done > 0 and timer:stop() > cfg.ring.meshBudgetMs) then
      break
    end
    local obj0 = t.obj
    local hadMesh = obj0 ~= nil
    local prebuild = not t.rutted and not hadMesh
    if fm and prebuild and t.sortD > ownR2 then
      -- Untouched tile: its sector already draws exactly this surface.
      -- No own mesh (and no sector rebuild) until the first rut, which saves most
      -- rebuilds while driving: every mesh replace costs engine memory for good.
      t.dirty, t.uncovered = false, nil
      t.stampDirty, t.liqDirty = nil, nil
      t.lastBuild = simTime
      t.built = true
    elseif prebuild and P.buildTokens < reserve then
      -- keep the tokens for tiles that are being dug; this one stays dirty
    elseif not dig and not t.gpu and not tm.canUpload('T', t.lastVerts or 450) then
      break -- the frame's upload budget is used up: nearest first next frame
    elseif not dig and not t.gpu and not P.takeBuildToken() then
      break -- over the mesh replace cap: stays dirty, nearest first next frame
    else
      local minVis = cfg.ring.minVisibleChange or 0
      local skip = not t.gpu and minVis > 0 and hadMesh and t.built and t.state == 'active' and not t.borderDirty
        and not t.freshPend and not t.decalForce and not t.uncovered and P.shownChange(t) < minVis
      local meshes = nil
      local shown = t.gpu and gpu.present(t, P.borderRule(t, false))
      if shown then
        t.decalForce = nil
      elseif skip then
        -- change too small to see: no upload (the mesh keeps the snapshot's heights)
        P.stats.skippedSmall = (P.stats.skippedSmall or 0) + 1
        if not dig then P.buildTokens = P.buildTokens + 1 end -- the token was not used
        t.pendSince, t.visSince, t.bigChange = nil, nil, nil
        if t.ndsq and t.ndsq > 0 then tclear(t.dsq); t.ndsq = 0 end
        t.dirty = false
        t.stampDirty, t.liqDirty = nil, nil
        t.lastBuild = simTime
      else
        if dig then digDone = digDone + 1; P.buildTokens = max(0, P.buildTokens - 1) end
        done = done + 1
        t.gpu = nil
        meshes = tm.buildTile(t, P.borderRule(t, false), t.decalForce)
        t.decalForce = nil
      end
      if shown or meshes and tm.present(t, meshes) then
        if minVis > 0 and t.obj then P.snapshotShown(t) end
        -- a new object shows its rut only once the replaced mesh above it is hidden
        local held = P.heldTime(obj0, t.obj)
        -- rut lag readout: visible changes only, from when they were made (or came out
        -- from under the vehicle)
        if t.pendSince and t.bigChange then P.noteLag(simTime - max(t.bigSince or t.pendSince, t.visSince or 0) + held, P.camDist2(t)) end
        -- rut front latency (fresh carve to screen) of tiles in view near the camera
        if t.freshPend and t.digNow then
          local F, dt = P.lag.fresh, simTime - t.freshPend + held
          F.n, F.sum = F.n + 1, F.sum + dt
          if dt > F.max then F.max = dt end
          -- the front latency drives the stamp lead (predictive stamping, onMudReport)
          if dt < 1 then P.lagEma = (P.lagEma or dt) * 0.9 + dt * 0.1 end
        end
        t.freshPend = nil
        t.uncovered = nil
        t.pendSince = nil
        t.visSince, t.bigChange, t.borderDirty = nil, nil, nil
        if t.ndsq and t.ndsq > 0 then tclear(t.dsq); t.ndsq = 0 end
        -- ruts under a sector that still draws this tile's old surface 1.5 cm above them
        -- stay hidden: that sector rebuild cannot wait (secOut: set by the sector build)
        -- (none when that sector draws nothing here: measured ~9 needless sector uploads/s
        -- at 45 km/h on fresh JV ground, every first rut of a tile)
        if hadMesh and t.rutted and not t.secOut and fm then
          local sk = P.sectorKeyOfTile(t.tx, t.ty)
          if not fm.drawsTile or fm.drawsTile(sk, t.key) then fm.markDirty(sk, true) end
        end
        t.dirty = false
        t.stampDirty, t.liqDirty = nil, nil
        t.lastBuild = simTime
        t.built = true
        if not hadMesh and t.obj and fm then
          -- The sector must leave this tile out before ruts appear. Urgent (no rebuild
          -- gap) only when the tile is dug already or lies at a vehicle box: a tile
          -- prebuilt for the look-ahead box has ~2 s before the wheels come, so its
          -- sector rebuild batches with the others (measured: 257 urgent sector
          -- re-meshes in 30 s with 6 trucks, most for look-ahead tiles).
          -- An untouched tile needs no sector rebuild at all: the sector draws the same
          -- surface 1.5 cm lower under it, and only rutted tiles are left out (the
          -- first rut escalates below: hadMesh and not secOut). That were ~3 urgent
          -- sector re-meshes per second for look-ahead tiles that no tyre touched.
          if t.rutted then fm.markDirty(P.sectorKeyOfTile(t.tx, t.ty), true) end
          P.markNeighboursDirty(t)
        end
      else
        t.dirty = false
        t.stampDirty, t.liqDirty = nil, nil
        t.lastBuild = simTime
      end
    end
  end
end

-------------------------------------------------------------------------------
-- castRayStatic wrapper (camera collision with the render-only patch)
-------------------------------------------------------------------------------
function P.readXYZ(v) return v.x, v.y, v.z end

-- xy box of everything that draws mud: tiles and the lowered terrain
-- (twice a second: tiles only exist on lowered mud, inside the sink box; walking every
-- tile each frame cost 0.05-0.1 ms with ~1700 tiles)
P.boundsT = 0
function P.updateMudBounds(dtReal)
  P.boundsT = P.boundsT - (dtReal or 0)
  if P.boundsT > 0 and P.mudBounds then return end
  P.boundsT = 0.5
  local x0, y0, x1, y1 = huge, huge, -huge, -huge
  for _, t in pairs(tiles) do
    if t.x0 < x0 then x0 = t.x0 end
    if t.y0 < y0 then y0 = t.y0 end
    if t.x0 + TILE > x1 then x1 = t.x0 + TILE end
    if t.y0 + TILE > y1 then y1 = t.y0 + TILE end
  end
  local sb = P.sinkBox
  if sb then
    x0 = min(x0, ter.ox + (sb[1] - 1) * ter.sq); y0 = min(y0, ter.oy + (sb[2] - 1) * ter.sq)
    x1 = max(x1, ter.ox + (sb[3] + 1) * ter.sq); y1 = max(y1, ter.oy + (sb[4] + 1) * ter.sq)
  end
  if x0 > x1 then P.mudBounds = nil; return end
  local b = P.mudBounds or {}
  b[1], b[2], b[3], b[4] = x0, y0, x1, y1
  P.mudBounds = b
end

function P.marchMud(ox, oy, oz, dx, dy, dz, maxD)
  local step = cfg.camera.step
  local n = min(cfg.camera.maxIter, ceil(maxD / step))
  local prevT, prevAbove = 0, nil
  for k = 0, n do
    local t = k * step
    if t > maxD then t = maxD end
    local z = oz + dz * t
    local s = surfaceAt(ox + dx * t, oy + dy * t)
    if s then
      local above = z >= s
      if k == 0 and not above then return nil end -- starts inside mud: leave it to the engine
      if prevAbove == true and not above then
        local a, b = prevT, t
        for _ = 1, 8 do
          local m = (a + b) * 0.5
          local sm = surfaceAt(ox + dx * m, oy + dy * m)
          if sm and oz + dz * m < sm then b = m else a = m end
        end
        return b
      end
      prevAbove = above
    else
      prevAbove = nil
    end
    prevT = t
    if t >= maxD then break end
  end
  return nil
end

function P.rayMud(o, d, maxD)
  if not P.castActive or not running or not cfg.camera.enabled then return nil end
  if type(maxD) ~= 'number' or maxD ~= maxD or maxD <= 0 or maxD > cfg.camera.maxDist then return nil end
  local to, td = type(o), type(d)
  if (to ~= 'table' and to ~= 'cdata' and to ~= 'userdata') or (td ~= 'table' and td ~= 'cdata' and td ~= 'userdata') then return nil end
  local ok1, ox, oy, oz = pcall(P.readXYZ, o)
  local ok2, dx, dy, dz = pcall(P.readXYZ, d)
  if not (ok1 and ok2) then return nil end
  if not (isFinite(ox) and isFinite(oy) and isFinite(oz) and isFinite(dx) and isFinite(dy) and isFinite(dz)) then return nil end
  local l = sqrt(dx * dx + dy * dy + dz * dz)
  if l < 1e-9 then return nil end
  -- cheap reject: the ray's xy box misses every drawn mud area
  local b = P.mudBounds
  if not b then return nil end
  local ex, ey = ox + dx / l * maxD, oy + dy / l * maxD
  if max(ox, ex) < b[1] or min(ox, ex) > b[3] or max(oy, ey) < b[2] or min(oy, ey) > b[4] then return nil end
  P.stats.rays = P.stats.rays + 1
  local hit = P.marchMud(ox, oy, oz, dx / l, dy / l, dz / l, maxD)
  if hit then P.stats.rayHits = P.stats.rayHits + 1 end
  return hit
end
M.rayMudForTests = P.rayMud

function P.castFinish(o, d, maxD, r1, ...)
  if type(r1) == 'number' and type(maxD) == 'number' and P.castActive then
    local lim = r1 < maxD and r1 or maxD
    local mud = P.rayMud(o, d, lim)
    if mud and mud < r1 then return mud, ... end
  end
  return r1, ...
end

function P.installCastWrapper()
  if P.castWrapper and castRayStatic == P.castWrapper then P.castActive = true; return end
  if type(castRayStatic) ~= 'function' then return end
  P.origCast = castRayStatic
  local orig = P.origCast
  P.castWrapper = function(o, d, maxD, ...)
    if not P.castActive then return orig(o, d, maxD, ...) end
    return P.castFinish(o, d, maxD, orig(o, d, maxD, ...))
  end
  castRayStatic = P.castWrapper
  P.castActive = true
end

function P.removeCastWrapper()
  P.castActive = false
  -- restore only if nobody wrapped after us; otherwise stay in the chain as a pass-through
  if P.castWrapper and castRayStatic == P.castWrapper and P.origCast then
    castRayStatic = P.origCast
    P.castWrapper, P.origCast = nil, nil
  end
end

-------------------------------------------------------------------------------
-- screen-space shadows
-------------------------------------------------------------------------------
function P.setSSSOff(off)
  local sss = scenetree.findObject('ScreenSpaceShadowsPostFx')
  if off then
    if not P.sssSaved then
      P.sssSaved = { enabled = sss and (sss:isEnabled() ~= false) or false, mask = VariableRegistry.get('$AL::UseSSSmask') }
    end
    VariableRegistry.set('$AL::UseSSSmask', false)
    if sss then sss:disable() end
  elseif P.sssSaved then
    if P.sssSaved.mask ~= nil then VariableRegistry.set('$AL::UseSSSmask', P.sssSaved.mask) end
    if sss and P.sssSaved.enabled then sss:enable() end
    P.sssSaved = nil
  end
end
function M.setScreenSpaceShadowsOff(off)
  cfg.render.disableSSS = off and true or false
  if running then P.setSSSOff(cfg.render.disableSSS) end
end
function M.screenSpaceShadowsOff() return P.sssSaved ~= nil end
-- a graphics preset change (e.g. Low / SteamDeck) re-enables ScreenSpaceShadowsPostFx while
-- the mod runs: its contact shadows draw dark slivers along the mud mesh edges (the mesh
-- floats terrainFirstLift over the terrain). Disable again and keep the stored option
-- (not the PostFx state we forced) as the user's choice that Stop restores.
function P.onSettingsChanged()
  if not (running and cfg.render.disableSSS) then return end
  local on = settings.getValue('PostFXScreenSpaceShadowsEnabled') ~= false
  P.sssSaved = { enabled = on, mask = on }
  P.setSSSOff(true)
end

-------------------------------------------------------------------------------
-- chunk debug overlay (debug.chunks): tile and sector borders drawn on the mud
--   blue        active tile with its own mesh (full detail, being dug or about to be)
--   pale blue   active tile drawn by its sector (untouched, no own mesh yet)
--   red         inactive (frozen) rut tile, keeping its own mesh near the camera
--   dark pink   inactive (frozen) rut tile, drawn by its sector
--   cyan        near sector (rebuilds first: within sectors.nearRadius of a vehicle)
--   orange      far sector (yellow while it is building or waiting to be built)
--   white       footprint box of each vehicle (grey: look-ahead boxes), dashed: + boxMargin
-------------------------------------------------------------------------------
P.dbgCache = {}
P.dbgSectors = {}
P.dbgCol = nil
P.dbgCount = { tiles = 0, sectors = 0, lines = 0 }

function P.dbgColors()
  if P.dbgCol or not ColorF then return P.dbgCol end
  P.dbgCol = {
    active = ColorF(0.1, 0.4, 1, 0.95), activeNoMesh = ColorF(0.45, 0.65, 1, 0.45),
    frozen = ColorF(1, 0.12, 0.08, 0.95), frozenSector = ColorF(0.6, 0.1, 0.35, 0.6), near = ColorF(0, 0.9, 0.9, 0.8),
    far = ColorF(1, 0.55, 0.1, 0.6), pending = ColorF(1, 0.95, 0.1, 0.9), ring = ColorF(1, 1, 1, 0.9),
    look = ColorF(0.75, 0.75, 0.75, 0.5),
  }
  return P.dbgCol
end

-- polyline around a rectangle of terrain squares (gx0,gy0)-(gx0+n,gy0+n), one point per
-- terrain vertex, at the undisturbed mud height + lift. Points off the mud take the
-- height of the nearest mud point on the line: the terrain under roads and static
-- meshes can be anywhere (on gridmap it pokes far above the concrete).
function P.dbgOutline(gx0, gy0, n, step)
  local xs, ys, zs = {}, {}, {}
  local lift = cfg.debug.lift or 0.12
  local function add(gx, gy)
    local rest, _, _, member = vertexInfo(gx, gy)
    xs[#xs + 1], ys[#ys + 1] = ter.ox + gx * ter.sq, ter.oy + gy * ter.sq
    zs[#xs] = member and rest or false
  end
  for i = 0, n - 1, step do add(gx0 + i, gy0) end
  for j = 0, n - 1, step do add(gx0 + n, gy0 + j) end
  for i = n, 1, -step do add(gx0 + i, gy0 + n) end
  for j = n, 1, -step do add(gx0, gy0 + j) end
  local m = #xs
  local any = nil
  for k = 1, m do if zs[k] then any = zs[k]; break end end
  if not any then any = ter.tb:getHeight(vec3(xs[1], ys[1], 0)) end
  -- fill gaps round the closed loop: forward twice, so a gap at the start sees the end
  local last = any
  for k = 1, 2 * m do
    local q = (k - 1) % m + 1
    if zs[q] then last = zs[q] elseif k > m then zs[q] = last end
  end
  for k = 1, m do if not zs[k] then zs[k] = last end end
  local pts = {}
  for k = 1, m do pts[k] = vec3(xs[k], ys[k], zs[k] + lift) end
  pts[m + 1] = pts[1]
  return pts
end

function P.dbgPoly(pts, col)
  for k = 1, #pts - 1 do debugDrawer:drawLine(pts[k], pts[k + 1], col) end
  P.dbgCount.lines = P.dbgCount.lines + #pts - 1
end

function P.drawDebug(camx, camy)
  if not (cfg.debug and cfg.debug.chunks) or not debugDrawer or not isFinite(camx) then return end
  local col = P.dbgColors()
  if not col then return end
  local R = cfg.debug.drawRadius or 120
  local R2 = R * R
  P.dbgCount.tiles, P.dbgCount.sectors, P.dbgCount.lines = 0, 0, 0
  local dc = cfg.debug
  if dc.tiles ~= false then for key, t in pairs(tiles) do
    local cx, cy = t.x0 + TILE * 0.5, t.y0 + TILE * 0.5
    local dc2 = (cx - camx) ^ 2 + (cy - camy) ^ 2
    if dc2 < R2 then
      -- full outline (one point per terrain vertex) near the camera, corners only further
      local nearT = dc2 < 900
      local ck = nearT and key or -key - 1
      local pts = P.dbgCache[ck]
      if not pts then pts = P.dbgOutline(t.gx0, t.gy0, TS, nearT and 1 or TS); P.dbgCache[ck] = pts end
      local c
      if t.state == 'frozen' then c = t.obj and col.frozen or col.frozenSector
      elseif t.obj then c = col.active else c = col.activeNoMesh end
      P.dbgPoly(pts, c)
      P.dbgCount.tiles = P.dbgCount.tiles + 1
    end
  end end
  local fm = P.mod('farMesh')
  if dc.sectors ~= false and fm and fm.debugSectors then
    local n = fm.debugSectors(P.dbgSectors)
    local span = SEC * TILE
    local R2s = (R + span) ^ 2
    for k = 1, n do
      local s = P.dbgSectors[k]
      local cx, cy = ter.ox + (s.sx + 0.5) * span, ter.oy + (s.sy + 0.5) * span
      if (cx - camx) ^ 2 + (cy - camy) ^ 2 < R2s then
        local ck = 'S' .. s.key
        local pts = P.dbgCache[ck]
        if not pts then pts = P.dbgOutline(s.sx * SEC * TS, s.sy * SEC * TS, SEC * TS, TS); P.dbgCache[ck] = pts end
        local c = s.near and col.near or col.far
        if not s.built or s.building or s.urgent then c = col.pending end
        P.dbgPoly(pts, c)
        P.dbgCount.sectors = P.dbgCount.sectors + 1
      end
    end
  end
  if dc.boxes == false then return end
  local own = {}
  for _, c in ipairs(P.vehCenters) do if c.box then own[c.box] = true end end
  local Rm = cfg.ring.boxMargin or 3
  for k = 1, P.nbox do
    local b = P.boxes[k]
    local c = own[b] and col.ring or col.look
    P.dbgBox(b, 0, c, false)
    if own[b] then P.dbgBox(b, Rm, col.look, true) end
  end
end

-- outline of box b grown by m metres, on the mud / ground (dashed: every other segment)
function P.dbgBox(b, m, col, dashed)
  local lx, ly = b.fx * (b.hl + m), b.fy * (b.hl + m)
  local wx, wy = -b.fy * (b.hw + m), b.fx * (b.hw + m)
  local cs = { { 1, 1 }, { 1, -1 }, { -1, -1 }, { -1, 1 }, { 1, 1 } }
  local prev = nil
  local seg = 0
  for k = 1, 4 do
    local ax, ay = b.cx + cs[k][1] * lx + cs[k][2] * wx, b.cy + cs[k][1] * ly + cs[k][2] * wy
    local bx, by = b.cx + cs[k + 1][1] * lx + cs[k + 1][2] * wx, b.cy + cs[k + 1][1] * ly + cs[k + 1][2] * wy
    local len = sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
    local n = max(1, ceil(len / 0.75))
    for i = (k == 1) and 0 or 1, n do
      local x, y = ax + (bx - ax) * i / n, ay + (by - ay) * i / n
      local z = M.groundAt(x, y)
      if isFinite(z) then
        local p = vec3(x, y, z + 0.2)
        seg = seg + 1
        if prev and (not dashed or seg % 2 == 0) then debugDrawer:drawLine(prev, p, col) end
        prev = p
      else
        prev = nil
      end
    end
  end
  P.dbgCount.lines = P.dbgCount.lines + seg
end

function M.setDebugChunks(on)
  cfg.debug = cfg.debug or {}
  cfg.debug.chunks = on and true or false
  P.debugChunksOverride = cfg.debug.chunks -- kept over restarts (zones, reload)
  if not on then P.dbgCache = {} end
  return cfg.debug.chunks
end
function M.debugChunks() return cfg.debug and cfg.debug.chunks or false end

-------------------------------------------------------------------------------
-- performance and memory sampling (debug tab), once a second
-------------------------------------------------------------------------------
P.perf = { meshBuildsPerSec = 0, lastBuilds = 0, acc = 0, luaKB = 0, procMB = 0, vramMB = 0, frameAvg = 0,
  frameSum = 0, frameN = 0, fps = 0, realAcc = 0, frames = 0 }

-- Once a second: below perf.targetFps the frame's upload budget shrinks by a third,
-- at the frame cap (within 1 fps of the best second seen) it grows by 0.25 ms.
P.bestFps = 0
function P.governor(fps)
  local tm = P.mod('tileMesh')
  local pc = cfg.perf or {}
  if not tm or not tm.setUploadBudget or not isFinite(fps) then return end
  P.bestFps = max(P.bestFps * 0.99, fps)
  local b = tm.uploadBudget()
  -- target: perf.targetFps, but never above 88 % of the best second seen (a slower PC
  -- whose plain frame rate sits near the target would otherwise starve the uploads)
  local target = min(pc.targetFps or 57, 0.88 * P.bestFps)
  if fps < target then
    b = b * 0.67
  elseif fps >= P.bestFps - 1 then
    b = b + 0.25
  end
  b = clamp(b, pc.uploadMsMin or 1, pc.uploadMsMax or 4)
  tm.setUploadBudget(b)
  P.perf.uploadBudget = b
  -- the sector builder's Lua time per frame follows the same budget
  P.sectorBudget = clamp(b, 0.5, cfg.sectors.buildBudgetMs or 2)
end

function P.samplePerf(dtReal)
  local pf = P.perf
  pf.frameSum = pf.frameSum + P.stats.lastFrameMs
  pf.frameN = pf.frameN + 1
  pf.realAcc = pf.realAcc + (dtReal or 0)
  if pf.realAcc < 1 then return end
  local tm = P.mod('tileMesh')
  local builds = 0
  if tm then local _, _, _, b = tm.stats(); builds = b or 0 end
  pf.meshBuildsPerSec = (builds - pf.lastBuilds) / pf.realAcc
  pf.lastBuilds = builds
  pf.fps = pf.frameN / pf.realAcc
  -- vsync or the game's fps limiter on (rebuildTiles' digMsMax), read once a second
  local okV, vs = pcall(settings.getValue, 'vsync')
  local okL, lim = pcall(settings.getValue, 'fpsLimitEnabled')
  P.frameCap = (okV and vs == true) or (okL and lim == true)
  pf.frameAvg = pf.frameN > 0 and pf.frameSum / pf.frameN or 0
  P.governor(pf.fps)
  pf.frameSum, pf.frameN, pf.realAcc = 0, 0, 0
  pf.luaKB = collectgarbage('count')
  local okM, mem = pcall(function() return Engine.Platform.getMemoryInfo() end)
  if okM and type(mem) == 'table' then
    pf.procMB = (tonumber(mem.processPhysUsed) or 0) / 1048576
    pf.commitMB = (tonumber(mem.processVirtUsed) or 0) / 1048576
    -- growth of the process since the mod started, and per mesh upload since then
    if not P.startCommitMB then P.startCommitMB, P.startBuilds = pf.commitMB, builds end
    pf.growthMB = pf.commitMB - P.startCommitMB
    local up = builds - (P.startBuilds or builds)
    pf.growthPerUploadKB = up > 50 and pf.growthMB * 1024 / up or 0
    pf.sysUsedMB = (tonumber(mem.osPhysUsed) or 0) / 1048576
    pf.sysTotalMB = (tonumber(mem.osPhysAvailable) or 0) / 1048576
  end
  local okG, g = pcall(function() return Engine.Render.getMemoryInfo() end)
  if okG and type(g) == 'table' and g.valid ~= false and tonumber(g.usageBytes) then
    pf.vramMB = tonumber(g.usageBytes) / 1048576
    pf.vramBudgetMB = (tonumber(g.budgetBytes) or 0) / 1048576
  else
    local okV, v = pcall(function() return Engine.Render.getVRAMUsage() end)
    if okV and tonumber(v) then pf.vramMB = tonumber(v) / 1048576 end
  end
end

-- Lua cleanup (GUI button, console deepnode_main.flushMemory()):
--  * full Lua garbage collection in the game engine VM and in every vehicle VM (the GE
--    heap swings by 30-50 MB between collections while the mod builds meshes);
--  * hidden tyre meshes, landed lumps, cached ground sources and the mod's per-level
--    caches (debug outlines, surface samples) are dropped.
-- Ruts, mud coats and everything visible stay. One hitch of ~0.1 s.
-- What this does NOT do: shrink the game process. LuaJIT keeps freed heap pages, and the
-- engine keeps mesh collision until be:reloadCollision() (P.compactCollision does that).
function M.flushMemory(why)
  local t0 = newTimer()
  local luaBefore = collectgarbage('count')
  local commitBefore = P.perf.commitMB
  local tm, wm = P.mod('tileMesh'), P.mod('wheelMud')
  local cleared, deleted, tyres = 0, 0, 0
  if running then
    if wm and wm.flush then tyres = wm.flush() end
    P.dbgCache = {}
    tclear(P.frameVertexCache)
    for vid in pairs(P.vehs) do
      local veh = getObjectByID(vid)
      if veh then veh:queueLuaCommand('collectgarbage("collect")') end
    end
  end
  collectgarbage('collect')
  collectgarbage('collect')
  local luaAfter = collectgarbage('count')
  P.lastFlushT = os.clock()
  local commitAfter = nil
  local okM, mem = pcall(function() return Engine.Platform.getMemoryInfo() end)
  if okM and type(mem) == 'table' then commitAfter = (tonumber(mem.processVirtUsed) or 0) / 1048576 end
  local r = { why = why or 'manual', luaFreedMB = (luaBefore - luaAfter) / 1024, luaMB = luaAfter / 1024,
    poolCleared = cleared, poolDeleted = deleted, tyresCleared = tyres, ms = t0:stop(),
    commitBeforeMB = commitBefore, commitAfterMB = commitAfter }
  P.lastFlush = r
  log('I', logTag, sfmt('memory flush (%s): GE Lua %.1f MB freed (now %.1f MB), pool %d cleared %d deleted, %d tyre meshes, %.0f ms',
    r.why, r.luaFreedMB, r.luaMB, cleared, deleted, tyres, r.ms))
  return r
end
function M.lastFlush() return P.lastFlush end

-- Collision compaction. Every createMesh also builds a physics triangle mesh (engine
-- ProceduralMesh::updatePhysicsCollision, decompiled 0.40.5), and the physics static
-- collision store keeps every one it was handed (old sizes of an object, deleted objects)
-- until the next be:reloadCollision(). Measured 2026-11-07, gridmap_v2: hidden objects
-- keep it too (not GPU memory); one reload with the mud hidden freed 97-100 % of it (52 MB
-- after two 8-truck bench runs, 3 GB after a long session) in 380-510 ms. The mud is
-- hidden for the reload so it stays out of the physics world (same as P.finishDrape).
function P.compactCollision(why)
  local t0 = newTimer()
  local mud = P.mudObjects()
  for _, o in ipairs(mud) do o:setHidden(true) end
  pcall(function() be:reloadCollision() end)
  for _, o in ipairs(mud) do o:setHidden(false) end
  local C = P.compact
  C.n = (C.n or 0) + 1
  C.before, C.check, C.why, C.ms = P.perf.commitMB, 3, why, t0:stop()
end

function P.updateCompaction(dtReal)
  local mc, C, c = cfg.memory, P.compact, P.perf.commitMB
  if not C or not c or (mc.compactMB or 0) <= 0 or P.drape then return end
  if C.check then
    -- the store is freed over the next frames: log and re-arm once it settled
    C.check = C.check - dtReal
    if C.check > 0 then return end
    C.check, C.base, C.last = nil, c, { why = C.why, ms = C.ms, freedMB = C.before - c }
    log('I', logTag, sfmt('collision compaction (%s): %.0f ms, process %.0f MB freed', C.why, C.ms, C.before - c))
    return
  end
  C.base = C.base or c
  local grown = c - C.base
  local paused = simTimeAuthority and simTimeAuthority.getPause and simTimeAuthority.getPause()
  local why = nil
  if C.reset then
    C.reset = nil
    if grown >= (mc.compactMinMB or 50) then why = 'reset' end
  elseif paused then
    if grown >= (mc.compactMinMB or 50) then why = 'pause' end
  elseif grown >= mc.compactMB then
    local v = getPlayerVehicle(0)
    if v and v:getVelocity():length() < (mc.compactStopSpeed or 1) then why = 'stopped' end
  end
  if why then P.compactCollision(why) end
end
function M.compactCollision() P.compactCollision('manual') end
function M.lastCompaction() return P.compact and P.compact.last end

-- Optional steady GC help (memory.gcStepKB > 0): one small incremental GC step per frame
-- keeps the GE Lua heap from swelling between full collections.
function P.gcStep()
  local k = tonumber(cfg.memory and cfg.memory.gcStepKB) or 0
  if k > 0 then collectgarbage('step', k) end
end

-- Memory the mod itself holds (estimates): tile grids, layer map / distance field,
-- terrain restore data, and mesh geometry (32 bytes per vertex: position, normal,
-- uv; 2-4 bytes per index) in engine/GPU memory.
function M.memoryEstimate()
  local NW = (N + 1) * (N + 1)
  local perTile = NW * (4 + 4 + 1 + 1 + 1 + 1) + N * N + (TS + 1) * (TS + 1) * 9 + TS * TS * 2 + 600
  local nt = P.activeCount + P.frozenCount
  local area = ter and regW * (regY1 - regY0 + 1) or 0
  local terrain = (rows and area or 0) + (dist and area or 0) + P.sinkCapacity * 20
  local verts, corners = 0, 0
  local tm = P.mod('tileMesh')
  if tm and tm.geometry then verts, corners = tm.geometry() end
  local wm = P.mod('wheelMud')
  if wm and wm.geometry then local v2, c2 = wm.geometry(); verts, corners = verts + v2, corners + c2 end
  return {
    tilesMB = nt * perTile / 1048576, terrainMB = terrain / 1048576,
    meshVerts = verts, meshCorners = corners,
    meshMB = (verts * 32 + corners * (verts > 65535 and 4 or 2)) / 1048576,
  }
end

function M.perf() return P.perf end

-- per-vehicle state for the debug tab
function M.vehicleStats()
  local out = {}
  for vid, vs in pairs(P.vehs) do
    local s = vs.stats
    local b = vs.box
    out[#out + 1] = { id = vid, lod = vs.lod or 1, sent = (function() local n = 0 for _ in pairs(vs.sent) do n = n + 1 end return n end)(),
      wheels = s and s.wheels or 0, cands = s and s.cands or 0, luaKB = s and s.luaKB or 0, tiles = s and s.tiles or 0,
      hull = s and s.hull or 0, boxL = b and 2 * b.hl or 0, boxW = b and 2 * b.hw or 0 }
  end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

function M.setMeshBuildsPerSec(n)
  if isFinite(n) then cfg.ring.maxMeshBuildsPerSec = clamp(floor(n + 0.5), 5, 600) end
  return cfg.ring.maxMeshBuildsPerSec
end

function M.setMaxVehicles(n)
  if isFinite(n) then cfg.ring.maxVehicles = clamp(floor(n + 0.5), 1, 32) end
  return cfg.ring.maxVehicles
end

function M.setClodsEnabled(on)
  local was = cfg.clods.enabled
  cfg.clods.enabled = on and true or false
  local wm = P.mod('wheelMud')
  if wm and wm.setEnabled then wm.setEnabled(cfg.clods.enabled) end
  -- wheel definitions are only kept while tyre mud is on: ask every vehicle again
  if running and cfg.clods.enabled and not was then
    for vid in pairs(P.vehs) do P.configureVehicle(vid) end
  end
  return cfg.clods.enabled
end

-- Key binding "DeepNode: tyre mud on / off": flips tyre mud, says so on screen and
-- saves the choice with the other GUI settings (gui.json).
function M.toggleClods()
  local on = M.setClodsEnabled(not cfg.clods.enabled)
  local g = P.mod('gui')
  if g and g.markChanged then g.markChanged() end
  if ui_message then ui_message('DeepNode: tyre mud ' .. (on and 'ON' or 'OFF'), 2, 'deepnode_clods') end
  return on
end

-------------------------------------------------------------------------------
-- lifecycle
-------------------------------------------------------------------------------
function P.loadSubModules()
  for _, n in ipairs({ 'materials', 'tileMesh', 'farMesh', 'wheelMud', 'physics', 'decals', 'roadCopy', 'overlay', 'preRut', 'gpuTiles', 'gui' }) do
    local name = 'deepnode_' .. n
    if extensions and not extensions[name] then
      extensions.load(name)
    end
    if setExtensionUnloadMode and extensions and extensions[name] then setExtensionUnloadMode(name, 'manual') end
  end
end

function P.start()
  if running then return true end
  local total = newTimer()
  P.loadConfig()
  if P.debugChunksOverride ~= nil then cfg.debug.chunks = P.debugChunksOverride end
  P.loadSubModules()
  P.roadEdgeList, P.roadMaskOn, P.roadQuads = nil, nil, nil
  P.session = P.session + 1
  simTime = 0
  P.liqWin, P.liqTyres = {}, {}
  P.levelName = getCurrentLevelIdentifier and getCurrentLevelIdentifier() or 'unknown'
  P.levelName = tostring(P.levelName or 'unknown'):gsub('[^%w_%-]', '_')
  featherVerts = clamp(floor(cfg.layers.featherVerts), 1, 80)
  distCap = min(250, 3 * featherVerts + TOUCH + 1)
  edgeDip = cfg.layers.edgeDip
  bermMax = cfg.stamp.bermMax

  local ok, err = P.initTerrain()
  if not ok then
    log('W', logTag, 'not started: ' .. tostring(err))
    P.stats.lastError = tostring(err)
    return false
  end
  P.started = true -- from here on stop() must clean up, even if start fails later
  local anySoft = false
  for _, L in pairs(layers) do if L.soft then anySoft = true end end

  P.memberPad = 1.5 * ter.sq
  TS = max(1, floor(cfg.tiles.targetSize / ter.sq + 0.5))
  CPS = max(1, floor(ter.sq / cfg.tiles.cellSize + 0.5))
  N = TS * CPS
  CELL = ter.sq / CPS
  TILE = TS * ter.sq
  SEC = max(1, floor(cfg.sectors.tiles))
  M.ts, M.cps, M.N, M.cell, M.tileSize, M.sec = TS, CPS, N, CELL, TILE, SEC
  -- tile / sector key = y * KEY + x: KEY above the tiles per axis (a coarse terrain's
  -- virtual grid has 100k+ tiles per axis)
  KEY = 65536
  while KEY < ceil(ter.size / TS) + 2 do KEY = KEY * 2 end
  M.KEY = KEY

  tiles = {}
  M.tiles = tiles
  P.act, P.own = {}, {}
  P.emptyTiles, P.frozenPerSector, P.changedTiles = {}, {}, {}
  P.floorTiles = {}
  P.frozenCount, P.activeCount, P.frozenOwnCount = 0, 0, 0
  P.dbgCache = {}
  P.startCommitMB = nil -- process growth is measured from here (debug tab)
  P.compact = {}
  P.loadZones()
  if not anySoft and #zones == 0 then
    log('I', logTag, 'level has no soft layers matching ' .. table.concat(cfg.softMatch, ', ') .. ' and no zones')
  end

  local tm = P.mod('tileMesh')
  tm.setContext(M)
  P.hash01 = tm.hash01
  if tm.setUploadBudget then tm.setUploadBudget((cfg.perf and cfg.perf.uploadMsStart) or 3) end
  if tm.setUploadEvery then tm.setUploadEvery((cfg.perf and cfg.perf.uploadEvery) or 3) end
  P.bestFps = 0
  -- the object group must exist before clods create their objects
  tm.initPool(0, P.session)

  local t0 = newTimer()
  P.createFallbackMaterial()
  P.createLayerMaterials()
  P.initGroundColors()
  P.startGpu()
  local wm, fm = P.mod('wheelMud'), P.mod('farMesh')
  if wm then wm.start(M) end
  P.stats.materialsMs = t0:stopAndReset()

  local ph = P.mod('physics')
  if ph then ph.start(M, layers) end
  -- sector size from the map's meshed soft ground (zones included), before the sink pass
  -- and after the physics start (its low-draw clusters are meshed too)
  if cfg.sectors.autoSize then SEC = P.autoSectorTiles(SEC); M.sec = SEC end
  -- decal roads on soft ground as ruts from the start, before the sink pass (it lowers
  -- the terrain under their dips)
  P.pre, preV, preDip, preOff = nil, nil, nil, nil
  P.prePinned = 0
  local pr = P.mod('preRut')
  if pr and not (P.reg and P.reg.on) then
    local okPr, res = pcall(pr.build, M, P)
    if not okPr then
      log('E', logTag, 'pre-rutted roads failed: ' .. tostring(res))
    elseif res then
      P.pre, preV, preDip, preOff = res, res.vOff, res.dip, res.off
      P.stats.preMs = res.ms
    end
  end
  P.sinkPass()
  if preOff and cfg.roads.prePin ~= false then
    local n = P.pinPreTiles()
    log('I', logTag, sfmt('pre-rutted road tiles pinned: %d', n))
  end
  -- after the sink pass: the lifted copies build their cells on the lowered terrain
  if cfg.grass and cfg.grass.lift ~= false then P.liftGroundCover() end
  P.shrinkCoverCells()
  -- decal roads drawn into the mud meshes, or kept off the mud (the road shader draws the
  -- hidden ones, deepnode_overlay)
  P.coverRoads(P.roadMode() == 'off' or P.roadMode() == 'shader')
  local dec = P.mod('decals')
  if dec and P.roadMode() == 'overlay' then
    local okDec, errDec = pcall(dec.start, M)
    if not okDec then log('E', logTag, 'decal overlay failed: ' .. tostring(errDec)) end
  end
  local rcp = P.mod('roadCopy')
  if rcp and P.roadMode() == 'copy' then
    local okRc, errRc = pcall(rcp.start, M)
    if not okRc then log('E', logTag, 'road copies failed: ' .. tostring(errRc)) end
  end
  local ov = P.mod('overlay')
  if ov then
    local okOv, errOv = pcall(ov.start, M)
    if not okOv then log('E', logTag, 'rut overlay failed: ' .. tostring(errOv)) end
  end

  -- Pre-create the shared pool so normal driving never creates scene objects:
  -- sectors that can be inside the load radius, plus active tiles.
  local span = SEC * TILE
  local inRadius = floor(math.pi * (cfg.sectors.loadRadius / span + 1) ^ 2)
  local lowered = 0
  for _ in pairs(P.loweredSectors) do lowered = lowered + 1 end
  -- active tiles per vehicle: a footprint of about 12 x 3 m plus margins, and look-ahead
  local ringTiles = (2 * floor(((cfg.ring.boxMargin or 3) + 10) / TILE) + 3) ^ 2
  local want = min(lowered, inRadius) + 2 * ringTiles + (cfg.ring.frozenOwnMeshMax or 0) + 64
  tm.initPool(min(2000, max(cfg.pool.initial, want)), P.session)

  running = true
  if fm then
    fm.start(M)
    P.gatherCenters()
    local camx, camy = core_camera.getPositionXYZ()
    local t1 = newTimer()
    fm.buildSync(cfg.sectors.syncRadius, camx, camy, P.vehCenters)
    P.stats.syncSectorsMs = t1:stopAndReset()
  end
  P.createPreload()
  if P.roadMode() == 'drape' then
    P.collectMudRoads()
    if cfg.roads.drape ~= false then
      local okD, errD = pcall(P.drapeRoads, false)
      if not okD then
        log('E', logTag, 'road drape failed: ' .. tostring(errD))
        pcall(function() be:setPhysicsRunning(true) end)
      end
    end
  else
    P.roadsPending = {}
  end
  P.installCastWrapper()
  if cfg.render.disableSSS then P.setSSSOff(true) end

  for _, veh in ipairs(getAllVehicles and getAllVehicles() or {}) do
    P.configureVehicle(veh:getID())
  end
  P.stats.startMs = total:stopAndReset()
  log('I', logTag, sfmt('started on %s (%.0f ms, tile %d squares, %d cells/square)', P.levelName, P.stats.startMs, TS, CPS))
  local g = P.mod('gui')
  if g and cfg.gui.openOnStart and g.open then g.open() end
  return true
end

-- objectsAlive = false when the level is already gone (onClientEndMission)
function P.stop(objectsAlive)
  if objectsAlive == nil then objectsAlive = true end
  P.finishDrape(objectsAlive)
  P.removeCastWrapper()
  if not running and not sinkApplied and not P.started then
    P.setSSSOff(false)
    return
  end
  running = false
  local fm, wm, tm = P.mod('farMesh'), P.mod('wheelMud'), P.mod('tileMesh')
  if fm then fm.stop(objectsAlive) end
  if wm then wm.stop(objectsAlive) end
  local ph = P.mod('physics')
  if ph then ph.stop(objectsAlive) end
  local dec = P.mod('decals')
  if dec then dec.stop(objectsAlive) end
  local rcp = P.mod('roadCopy')
  if rcp then rcp.stop() end
  local ov = P.mod('overlay')
  if ov then ov.stop(objectsAlive); ov.setNormals(nil) end
  -- decal roads hidden while off are shown again
  if objectsAlive ~= false then P.coverRoads(false) else P.roadsHidden = {} end
  P.liftOn, P.supOn = false, false
  P.floorTiles = {}
  P.gpu = nil
  local gt = P.mod('gpuTiles')
  if gt then gt.stop(objectsAlive) end
  for _, t in pairs(tiles) do t.obj = nil end
  -- the preload mesh lives in the object group: delete it before the group goes
  if objectsAlive and P.preloadObj then P.preloadObj:delete() end
  P.preloadObj = nil
  if tm then tm.destroyAll(objectsAlive) end
  P.deleteOwnedMaterials(objectsAlive)
  P.restoreGroundCover(objectsAlive)
  if objectsAlive then
    P.restoreRoads()
    P.restoreTerrain()
    for vid in pairs(P.vehs) do
      local veh = getObjectByID(vid)
      if veh then veh:queueLuaCommand('extensions.unload("deepnode_vehicle")') end
    end
  else
    sinkApplied, P.sinkCount, P.shortfall, P.sinkBox, P.cv = false, 0, {}, nil, nil
    P.roadsChanged, P.roadsPending, P.roadsById = {}, {}, {}
  end
  P.setSSSOff(false)
  tiles = {}
  M.tiles = tiles
  P.act, P.own = {}, {}
  P.emptyTiles, P.frozenPerSector, P.changedTiles, P.loweredSectors = {}, {}, {}, {}
  P.frozenCount, P.activeCount, P.frozenOwnCount = 0, 0, 0
  P.vehs = {}
  P.mudBounds = nil
  P.started = false
  rows, dist, engineCache = nil, nil, nil
  regX0, regY0, regX1, regY1, regW = 0, 0, -1, -1, 0
  P.reg, M.region, P.regionData = nil, nil, nil
  P.roadEdgeList, P.roadMaskOn, P.roadMask, P.roadQuads, P.roadMaskN = nil, nil, {}, nil, 0
  ter = nil
  M.ter = nil
  log('I', logTag, 'stopped')
end

function M.start() P.startRequested = false; return P.start() end
function M.stop() P.startRequested = false; P.stop(true) end
function M.toggle() if running then M.stop() else M.start() end end

function M.setFlipV(b)
  if b == nil then b = not cfg.materials.flipV end
  cfg.materials.flipV = b and true or false
  for _, t in pairs(tiles) do if t.state == 'active' then t.dirty = true end end
  local fm = P.mod('farMesh')
  if fm then fm.markAllDirty() end
  return cfg.materials.flipV
end

function M.cleanWheels()
  local wm = P.mod('wheelMud')
  if wm then wm.cleanWheels() end
end

-- distance (m) round a vehicle's footprint box within which tiles are active
function M.setBoxMargin(r)
  if isFinite(r) then cfg.ring.boxMargin = clamp(r, 0, 30) end
  return cfg.ring.boxMargin
end

-- Idle reset (cfg.reset.idleSeconds), checked once a second: release every frozen
-- tile whose last dig and last time inside a vehicle ring are both older than the limit.
P.idleCheck = 0
function P.updateIdleReset(dt)
  local limit = tonumber(cfg.reset and cfg.reset.idleSeconds) or 0
  if limit <= 0 or P.frozenCount == 0 then return end
  P.idleCheck = P.idleCheck + dt
  if P.idleCheck < 1 then return end
  P.idleCheck = 0
  local old = nil
  for _, t in pairs(tiles) do
    if t.state == 'frozen' and simTime - max(t.lastUse or 0, t.lastStamp or 0) > limit
      and not (t.pre and not t.lastStamp) then
      old = old or {}
      old[#old + 1] = t
    end
  end
  if not old then return end
  for _, t in ipairs(old) do
    P.releaseFrozen(t)
    -- a pre-rutted road tile goes back to the road's ruts
    if t.pre then P.pinPreTile(t.key) end
  end
  log('D', logTag, sfmt('idle reset: released %d rut tile(s) unused for %g s', #old, limit))
end

function M.setIdleReset(seconds)
  if isFinite(seconds) then
    cfg.reset = cfg.reset or {}
    cfg.reset.idleSeconds = max(0, seconds)
  end
  return cfg.reset and cfg.reset.idleSeconds or 0
end

function M.clearRuts()
  if not running then return end
  local fm = P.mod('farMesh')
  local list = {}
  for _, t in pairs(tiles) do list[#list + 1] = t end
  for _, t in ipairs(list) do
    if t.state == 'frozen' then
      P.releaseFrozen(t)
    else
      local NW = N + 1
      arrFill(t.rut, NW * NW, 128)
      arrFill(t.track, NW * NW, 0)
      arrFill(t.peakLo, NW * NW, 128)
      arrFill(t.peakHi, NW * NW, 128)
      if t.passN then arrFill(t.passN, NW * NW, 0); arrFill(t.z1, NW * NW, 0) end
      t.sup, t.bodyT, t.bodyZ = nil, nil, nil
      t.relaxing, t.bermMaxC = false, 0
      t.rutted = false
      t.dirty = true
      P.changedTiles[t.key] = true
      if P.overlayClear then P.overlayClear(t.x0, t.y0, t.x0 + TILE, t.y0 + TILE) end
      if P.liftOn then P.markFloor(t, 'reset') end
    end
  end
  if fm then fm.markAllDirty() end
end

function M.addZoneHere(radius, depth)
  if not running then return end
  local veh = getPlayerVehicle and getPlayerVehicle(0)
  local x, y
  if veh then
    local p = veh:getPosition()
    x, y = p.x, p.y
  else
    x, y = core_camera.getPositionXYZ()
  end
  if not (isFinite(x) and isFinite(y)) then return end
  zones[#zones + 1] = { kind = 'circle', x = x, y = y, r = radius or 6, feather = 2, depth = depth or 0.35 }
  P.saveZones()
  -- zones change the sunk terrain: rebuild the whole mud state (user action, not while driving)
  P.stop(true); P.start()
end

function M.removeZones()
  zones = {}
  if P.levelName then P.saveZones() end
  if running then P.stop(true); P.start() end
end

function M.zoneCount() return #zones end

function M.reloadLevelData()
  if running then P.stop(true) end
  P.start()
end

function M.allMaterialNames() return P.allMaterialNames() end

function M.stats()
  local tm, fm, wm = P.mod('tileMesh'), P.mod('farMesh'), P.mod('wheelMud')
  local s = {
    running = running, level = P.levelName, roadsOver = P.stats.roadsOver or 0, roadsPending = P.stats.roadsPending or 0,
    roadsBad = P.stats.roadsBad or 0, drape = P.stats.drape, draping = P.drape ~= nil,
    grassLifted = P.stats.grassLifted or 0,
    activeTiles = P.activeCount, frozenTiles = P.frozenCount, orientation = P.stats.orientation,
    sunkVertices = P.stats.sunkVertices, startMs = P.stats.startMs, sinkMs = P.stats.sinkMs, distMs = P.stats.distMs,
    layerMapMs = P.stats.layerMapMs, materialsMs = P.stats.materialsMs, syncSectorsMs = P.stats.syncSectorsMs,
    lastFrameMs = P.stats.lastFrameMs, maxFrameMs = P.stats.maxFrameMs, slowCalls = P.stats.slowCalls,
    stamps = P.stats.stamps, rays = P.stats.rays, rayHits = P.stats.rayHits, zones = #zones,
    tileSquares = TS, cellsPerSquare = CPS, lastError = P.stats.lastError,
  }
  if tm then s.poolCreated, s.poolInUse, s.poolFree, s.meshBuilds, s.meshRejected, s.poolPeak = tm.stats() end
  if fm then s.sectors = fm.stats() end
  if wm then s.clods = wm.stats() end
  if s.timings == nil then s.timings = M.timings end
  s.perf = P.perf
  s.vehicles = 0
  for _ in pairs(P.vehs) do s.vehicles = s.vehicles + 1 end
  s.ringVehicles = #P.vehCenters
  if running then s.memory = M.memoryEstimate() end
  s.debugLines = P.dbgCount
  return s
end

-------------------------------------------------------------------------------
-- frame update with per-module timers (calls over 20 ms are logged)
-------------------------------------------------------------------------------
M.timings = {}
function P.timed(name, f, ...)
  local t = newTimer()
  f(...)
  local ms = t:stop()
  local e = M.timings[name]
  if not e then e = { last = 0, max = 0, maxAge = 0, peak = 0 }; M.timings[name] = e end
  e.last = ms
  if ms > e.max or e.maxAge > 5 then e.max = ms; e.maxAge = 0 end
  if ms > e.peak then e.peak = ms end
  if ms > 20 then
    P.stats.slowCalls = P.stats.slowCalls + 1
    log('W', logTag, sfmt('slow call %s: %.1f ms', name, ms))
  end
end

function P.onUpdate(dtReal, dtSim, dtRaw)
  if P.startRequested and not running then
    P.startRequested = false
    local ok, err = pcall(P.start)
    if not ok then
      P.stats.lastError = tostring(err)
      log('E', logTag, 'start failed: ' .. tostring(err))
      pcall(P.stop, true)
    end
  end
  if not running then return end
  local frame = newTimer()
  local dt = dtSim or 0
  if not isFinite(dt) or dt < 0 then dt = 0 end
  simTime = simTime + dt
  P.simDt = dt
  for _, e in pairs(M.timings) do e.maxAge = e.maxAge + (dtReal or 0) end
  tclear(P.frameVertexCache)
  -- stamp lead (s): fixed stamp.leadTime >= 0, else the measured near rut latency
  local sc = cfg.stamp
  local lt = tonumber(sc.leadTime) or -1
  if lt >= 0 then P.stampLead = lt
  else P.stampLead = clamp((P.lagEma or 0.03) + (sc.leadExtra or 0), sc.leadMin or 0.015, sc.leadMax or 0.06) end

  local tm, fm, wm = P.mod('tileMesh'), P.mod('farMesh'), P.mod('wheelMud')
  P.timed('deferred', tm.processDeferred)
  if P.drape then P.updateDrape(dtReal) end
  P.refillBuildTokens(dtReal or dt)
  local camx, camy = P.gatherCenters()
  -- before the sector update: sectors reported built were built in an earlier frame
  if #P.roadsPending > 0 then P.timed('roads', P.updateRoads) end
  P.watchRoadErrors(dtReal or dt)
  -- 20 Hz: tiles are prepared for the look-ahead boxes (ring.lookaheadTime ahead)
  P.ringT = (P.ringT or 0) - (dtReal or 0)
  if P.ringT <= 0 then
    P.ringT = 0.05
    P.timed('ring', P.updateRing)
  end
  if P.reg and P.reg.on then P.timed('region', P.updateRegion, dtReal or dt) end
  P.timed('relax', P.relaxTiles, dt)
  P.timed('liquid', P.liquidStep, dt) -- before the tiles go out: never a berm without its flow
  P.updateMudBounds(dtReal)
  P.timed('tiles', P.rebuildTiles)
  if P.gpu then
    P.gpu.update()
    if P.gpu.lost then
      P.gpuWhy = tostring(P.gpu.lost)
      log('W', logTag, 'GPU ruts off, using mesh uploads: ' .. P.gpuWhy)
      P.stopGpu(true)
      for _, t in pairs(P.act) do if t.rutted then t.dirty = true end end
    end
  end
  P.timed('stream', P.streamTiles)
  if fm then P.timed('sectors', fm.update, dtReal or dt, camx, camy, P.vehCenters) end
  tclear(P.changedTiles)
  if wm then P.timed('clods', wm.update, dt) end
  local ph = P.mod('physics')
  if ph and P.liftOn then P.timed('floor', ph.update, dtReal or dt) end
  P.updateIdleReset(dt)
  P.updateFrozenOwn(dtReal or dt)
  P.updatePreload(dtReal or 0)
  if cfg.debug and cfg.debug.chunks then P.timed('debug', P.drawDebug, camx, camy) end
  if cfg.memory and (cfg.memory.gcStepKB or 0) > 0 then P.timed('gc', P.gcStep) end

  P.stats.lastFrameMs = frame:stop()
  P.stats.maxFrameAge = P.stats.maxFrameAge + (dtReal or 0)
  if P.stats.lastFrameMs > P.stats.maxFrameMs or P.stats.maxFrameAge > 5 then
    P.stats.maxFrameMs = P.stats.lastFrameMs
    P.stats.maxFrameAge = 0
  end
  P.samplePerf(dtReal)
  P.updateCompaction(dtReal or 0)
end

function P.onPreRender(dtReal, dtSim)
  if not running then return end
  local wm = P.mod('wheelMud')
  if wm then wm.preRender(dtSim or 0) end
  -- screen-space overlay after the wheel frames are read
  local ov = P.mod('overlay')
  if ov and ov.frame then ov.frame() end
end

function P.onClientPostStartMission()
  P.loadConfig()
  if cfg.autoStart then P.startRequested = true end
end

function P.onClientEndMission()
  -- the level objects are already gone: drop state without touching the terrain
  P.startRequested = false
  P.stop(false)
end

function P.onVehicleSpawned(vid)
  if not running then return end
  P.configureVehicle(vid)
end

function P.onVehicleResetted(vid)
  if not running then return end
  P.configureVehicle(vid)
  local wm = P.mod('wheelMud')
  if wm then wm.onVehicleReset(vid) end
  if P.compact then P.compact.reset = true end
end

function P.onVehicleDestroyed(vid)
  P.vehs[vid] = nil
  local wm = P.mod('wheelMud')
  if wm then wm.onVehicleRemoved(vid) end
end

function P.onExtensionLoaded()
  setExtensionUnloadMode(M, 'manual')
  P.loadConfig()
  if getMissionFilename and getMissionFilename() ~= '' and cfg.autoStart then P.startRequested = true end
end

function P.onExtensionUnloaded()
  P.stop(true)
end

-- GE Lua reload: the restore data cannot survive the VM, so restore now and start
-- again after the reload.
function P.onSerialize()
  local was = running
  if running or sinkApplied then P.stop(true) end
  return { restart = was }
end

function P.onDeserialized(data)
  if type(data) == 'table' and data.restart then P.startRequested = true end
end

-- never let the world editor see (and save) the lowered terrain
P.editorPaused = false
function P.onEditorActivated()
  if running then
    P.editorPaused = true
    P.stop(true)
  end
end

function P.onEditorDeactivated()
  if P.editorPaused then
    P.editorPaused = false
    P.startRequested = true
  end
end

M.onSerialize = P.onSerialize
M.onDeserialized = P.onDeserialized
M.onEditorActivated = P.onEditorActivated
M.onEditorDeactivated = P.onEditorDeactivated

M.onUpdate = P.onUpdate
M.onSettingsChanged = P.onSettingsChanged
M.onPreRender = P.onPreRender
M.onClientPostStartMission = P.onClientPostStartMission
M.onClientEndMission = P.onClientEndMission
M.onVehicleSpawned = P.onVehicleSpawned
M.onVehicleResetted = P.onVehicleResetted
M.onVehicleDestroyed = P.onVehicleDestroyed
M.onExtensionLoaded = P.onExtensionLoaded
M.onExtensionUnloaded = P.onExtensionUnloaded

-- private state for console debugging (deepnode_main.private.stats ...)
M.private = P

-- console helper: deepnode_main.gui.toggle()
M.gui = setmetatable({}, { __index = function(_, k)
  local g = extensions and extensions.deepnode_gui
  return g and g[k]
end })

return M
