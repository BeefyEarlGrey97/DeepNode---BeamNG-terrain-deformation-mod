-- DeepNode screen-space ground and tyre look (experimental, cfg.overlay.enabled).
--
-- Tyre prints go to a world-space map on the GPU, #deepnode_rut (RGBA16F, cfg.overlay.mapSize
-- texels over cfg.overlay.span m around the camera). PostEffects, shaders in
-- shaders/common/postFx/deepnode/:
--  * rutStampC.cs.hlsl (compute) paints up to 16 queued print segments per frame into the
--    map in place: a compute pass keeps its target (measured 2026-11-13), so only texels in
--    the box round this frame's prints are read and written. Clear, window-move and dry
--    frames visit all texels. Lua only sends the segments as shader constants; the pass runs
--    every frame (a skipped compute pass loses its target), with an empty box when idle.
--    A print stores its surface kind (mud, sand, or mud / sand dust carried onto hard ground
--    by a coated tyre) and paints a berm band beside the tyre.
--  * rutOverlayP.hlsl runs after the opaque scene is lit (PFXBeforeBin ObjTranslucentBin)
--    and rewrites the scene colour ($backBuffer) where the map holds prints: print relief,
--    granular crumbs, wet churned colour and a sun highlight, relit with the sun direction,
--    and the engine's screen shadow mask (#sunShadowMask); colours change on the lit scene
--    colour (the light pre-pass G-buffer has no base colour).
--  * tyreWetP.hlsl (same slot, after the overlay) makes wet tyres darker and glossy, and can
--    draw the tyre mud coat itself (overlay.tyreCoat) for the wheels nearest the camera.
-- No mesh uploads: the rut shape still comes from the mud meshes.
-- The map follows the camera: when the camera nears its edge the window moves (8 m steps).
-- The map wraps (a texel holds world position modulo the span), so prints stay where they
-- are while inside the window; the stamp pass clears the texels that enter it.
--
-- Engine facts behind this (docs/ENGINE_FINDINGS.md "Custom shaders"): post effects cannot
-- write the G-buffer (#prepass), so the overlay relights by itself; a CustomMaterial on a
-- ProceduralMesh gets no constants or textures, so prints cannot displace the meshes.

local M = {}

local floor, min, max, sqrt, cos, sin, rad, exp = math.floor, math.min, math.max, math.sqrt, math.cos, math.sin,
  math.rad, math.exp
local atan2, abs = math.atan2, math.abs
local sfmt = string.format
local tsort = table.sort

local FX_STAMP, FX_COPY, FX_OVER, FX_TYRE = 'deepnode_rutStampCFX', 'deepnode_rutCopyFX', 'deepnode_rutOverlayFX',
  'deepnode_tyreWetFX'
local SH_STAMP, SH_COPY, SH_OVER, SH_TYRE = 'deepnode_rutStampCShader', 'deepnode_rutCopyShader',
  'deepnode_rutOverlayShader', 'deepnode_tyreWetShader'
local SB_STAMP, SB_OVER = 'deepnode_rutStampSB', 'deepnode_rutOverlaySB'
local TARGET = '#deepnode_rut'
local SHADER_DIR = 'shaders/common/postFx/deepnode/'
local STAMP_PATH = SHADER_DIR .. 'rutStampC.cs.hlsl'
local COPY_PATH = SHADER_DIR .. 'rutCopyP.hlsl' -- road map copy (pixel); the rut map's is rutCopyC.cs.hlsl
local OVER_PATH = SHADER_DIR .. 'rutOverlayP.hlsl'
local TYRE_PATH = SHADER_DIR .. 'tyreWetP.hlsl'
local RSTAMP_PATH = SHADER_DIR .. 'roadStampP.hlsl'
local RDRAW_PATH = SHADER_DIR .. 'roadDrawP.hlsl'
local RLIT_PATH = SHADER_DIR .. 'roadLitP.hlsl'
local FX_RSTAMP, FX_RCOPY, FX_RDRAW = 'deepnode_roadStampFX', 'deepnode_roadCopyFX', 'deepnode_roadDrawFX'
local FX_RLIT = 'deepnode_roadLitFX'
local SH_RSTAMP, SH_RDRAW, SH_RLIT = 'deepnode_roadStampShader', 'deepnode_roadDrawShader', 'deepnode_roadLitShader'
local SB_RDRAW, SB_RMAP, SB_RLIT, SB_RMUL = 'deepnode_roadDrawSB', 'deepnode_roadMapSB', 'deepnode_roadLitSB',
  'deepnode_roadRelightSB'
local RTARGET, RTMP, RLIT = '#deepnode_road', '#deepnode_roadTmp', '#deepnode_roadLit'
local MAX_QUADS = 32     -- roadStampP.hlsl
-- road keys (renderPriority + material): johnson_valley has 137 over its soft ground; at 60 the
-- roads of the other 77 stayed hidden and were never drawn (2026-11-08). The map is 32-bit
-- float so the id and the fade stay exact.
local MAX_KEYS = 240
local COMMON_PATH = SHADER_DIR .. 'dnCommon.h.hlsl'
local MAX_SEG = 16
local MAX_WHEELS = 32
-- surface kinds stored in the map (rutStampC.cs.hlsl)
local KIND_MUD, KIND_SAND, KIND_CARRY, KIND_DUST, KIND_SPLAT, KIND_GRASS, KIND_DIRT, KIND_WET = 0, 1, 2, 3, 4, 5, 6, 7
local KIND_PLAIN = 11 -- pre-rutted road wheel line: wet trench floor + pools, no tyre print
-- wet tracks: time of the last one, of the last drying pass (wheel time)
local lastWet, lastDryPass = -1e9, -1e9
local random = math.random

local ctx, P, oc = nil, nil, nil
local active = false
local win = { x0 = 0, y0 = 0, span = 128, z = 0, set = false }
-- pre-rutted road groove prints (preWindow below): segment index -> true painted / 'q' queued
local prePainted, preTodo, preTodoN, preScan = {}, {}, 0, false
local queue, qHead, qTail = {}, 1, 0
local clearFrames = 0
local shift = nil             -- pending window move { texels x, texels y, z base change }
local clr, clrN = {}, 0       -- pending erase rects (rut tiles DeepNode reset), x0 y0 x1 y1 each
local anyPrint = false
local overOn, tyreOn = nil, nil
local vals = { [FX_STAMP] = {}, [FX_OVER] = {}, [FX_TYRE] = {}, [FX_RSTAMP] = {} } -- [effect name][uniform] = formatted value
local sun = { x = 0, y = 0, z = 1, t = -1 }
local stats = { queued = 0, painted = 0, dropped = 0, recentres = 0, frames = 0, carried = 0, tyres = 0 }
-- arc length along each tyre path, keyed by the hub point where the next report starts
-- (main stores the stamped end point as the next start), so the print pattern continues
-- from one report to the next
local arcAt, arcCount = {}, 0
-- queue index of the waiting segment that ends at a hub point (same keys as arcAt): the next
-- report of that wheel extends it instead of queuing a new one while it waits (6 trucks x 8
-- wheels x 20 Hz filled the 16 segments a frame the paint pass takes)
local tailAt = {}
local ARC_MAX = 4096
-- per frame: camera, wheel time, wheels for the tyre pass (nearest first)
local camX, camY, camZ = 0, 0, 0
local wheelNow = 0
local cand, candD, candN = {}, {}, 0
local order = {}

local function find(name) return scenetree.findObject(name) end

local function kill(name)
  local o = find(name)
  if o then
    pcall(function() if o.disable then o:disable() end end)
    o:delete()
  end
end

-- Shader constants are stored here and pushed from the effect's setShaderConsts callback,
-- which the engine calls right before the effect renders, as '$name' (measured 2026-10-31:
-- '$name' set in the callback reaches the shader, the plain name did not). setShaderConst
-- parses the value string.
-- One entry per uniform: { '$name', value string, numbers a b c d, live }. A value is only
-- formatted again when its numbers change; entries not set this frame (segment slots past
-- the frame's count) are not pushed.
local function setConst(fxName, name, a, b, c, d)
  local t = vals[fxName]
  if not t then t = {}; vals[fxName] = t end
  local e = t[name]
  if not e then e = { '$' .. name }; t[name] = e end
  e[7] = true
  c, d = c or 0, d or 0
  if e[3] == a and e[4] == b and e[5] == c and e[6] == d then return end
  e[3], e[4], e[5], e[6] = a, b, c, d
  if b == nil then e[2] = sfmt('%.6f', a)
  else e[2] = sfmt('%.6f %.6f %.6f %.6f', a, b, c, d) end
end

local function pushConsts(fxName)
  local fx = find(fxName)
  if not fx then return end
  for _, e in pairs(vals[fxName] or {}) do
    if e[7] then fx:setShaderConst(e[1], e[2]) end
  end
end

-- start of a frame's constants for an effect: entries must be set again to be pushed
local function beginConsts(fxName)
  for _, e in pairs(vals[fxName] or {}) do e[7] = false end
end

-- PostEffect on/off without disable(): a disabled effect may drop its named target
local function setSkip(fx, skip)
  fx:setField('skip', 0, skip and '1' or '0')
end

-- source revision as a define: the engine caches compiled shaders (failed ones too) per
-- path + defines, so an edited file (or the shared include) needs a new define to be
-- compiled again
local function sourceRev(path)
  local sum = 0
  for _, p in ipairs({ path, COMMON_PATH }) do
    local st = FS and FS.stat and FS:stat('/' .. p)
    if st then sum = sum + (tonumber(st.modtime) or 0) + (tonumber(st.filesize) or 0) end
  end
  return floor(sum % 1000000)
end

-- Existing objects are updated in place: a deleted GFXStateBlockData / ShaderData can
-- survive (still referenced), and a stale one was silently reused (2026-10-31).
-- ShaderData named after the source revision: an existing PostEffect keeps the shader it
-- compiled through ShaderData:reload() and its own reload() (measured 2026-10-31), so an edited
-- file must come as a new object; an unchanged one reuses its object
local shaderNames = {}
local function makeShader(name, path)
  local sh = find(name)
  local new = not sh
  if new then sh = createObject('ShaderData') end
  if path:sub(-8) == '.cs.hlsl' then
    sh.DXComputShaderName = path
  else
    sh.DXVertexShaderFile = path
    sh.DXPixelShaderFile = path
  end
  sh.pixVersion = 5.0
  sh:setField('defines', 0, 'DN_REV=' .. sourceRev(path))
  if new then sh:registerObject(name) end
  if sh.reload then sh:reload() end
end

-- sampler per slot: 'p' clamp point, 'l' clamp linear, 'w' wrap linear; blend: 'alpha' (source
-- alpha over the target), 'mul' (target x source) or none
local function makeStateBlock(name, samplers, blend)
  local sb = find(name)
  local new = not sb
  if new then
    sb = createObject('GFXStateBlockData')
    local parent = find('PFX_DefaultStateBlock')
    if parent and sb.inheritParentFields then sb:inheritParentFields(parent) end
  end
  sb.zDefined = true
  sb.zEnable = false
  sb.zWriteEnable = false
  sb.samplersDefined = true
  for i = 1, #samplers do
    local c = samplers:sub(i, i)
    sb:setField('samplerStates', i - 1, c == 'l' and 'SamplerClampLinear' or (c == 'w' and 'SamplerWrapLinear' or 'SamplerClampPoint'))
  end
  -- no blending: the passes read the scene and write the changed colour
  sb.blendDefined = true
  sb.blendEnable = blend and true or false
  sb:setField('blendSrc', 0, blend == 'alpha' and 'GFXBlendSrcAlpha' or (blend == 'mul' and 'GFXBlendDestColor' or 'GFXBlendOne'))
  sb:setField('blendDest', 0, blend == 'alpha' and 'GFXBlendInvSrcAlpha' or 'GFXBlendZero')
  if new then sb:registerObject(name) end
end

-- PostEffect with fields { {name, value} } and up to 6 texture slots (created or updated in place)
-- G-buffer normals as the passes read them; GPU ruts (gpuTiles.lua) put in their own, with the
-- ground's normal maps on the tiles the G-buffer holds a plain surface for
-- (fields, not locals: this file is at Lua's limit of 200)
M.normals, M.normalSlots = '#prepass[RT0]', {}
function M.setNormals(target)
  M.normals = target or '#prepass[RT0]'
  for name, slot in pairs(M.normalSlots) do
    local fx = find(name)
    if fx then fx:setTexture(slot, M.normals) end
  end
end

local function effect(name, fields, textures)
  local fx = find(name)
  local new = not fx
  if new then fx = createObject('PostEffect') end
  fx.allowReflectPass = false
  for i = 1, #fields do fx:setField(fields[i][1], 0, fields[i][2]) end
  for i = 0, 5 do
    local t = textures[i + 1] or ''
    if t == '#prepass[RT0]' then t = M.normals; M.normalSlots[name] = i end
    fx:setField('texture', i, t)
  end
  if new then
    fx.isEnabled = false
    fx:registerObject(name)
  elseif fx.reload then
    fx:reload()
  end
  return fx
end

local function makeEffects()
  -- the pixel-pass layout of earlier versions (copy pass owning #deepnode_rut): a named target
  -- stays with its first owner, so those effects must go before the compute pass takes the name
  kill('deepnode_rutStampFX'); kill(FX_COPY)
  local shStamp = SH_STAMP .. '_' .. sourceRev(STAMP_PATH)
  local shOver = SH_OVER .. '_' .. sourceRev(OVER_PATH)
  local shTyre = SH_TYRE .. '_' .. sourceRev(TYRE_PATH)
  makeShader(shStamp, STAMP_PATH)
  makeShader(shOver, OVER_PATH)
  makeShader(shTyre, TYRE_PATH)
  shaderNames = { shStamp, shOver, shTyre }
  -- overlay slots: scene, normals, depth, rut map (linear, wrapping like the map), shadow mask,
  -- engine light pack (#deepnode_roadLit, makeLit); tyres: the first, second, third and fifth
  makeStateBlock(SB_STAMP, 'pppp')
  makeStateBlock(SB_OVER, 'ppplpp')
  makeStateBlock(SB_OVER .. 'W', 'pppwpp')
  -- constants are lost when the device resets: push them again
  for _, fx in ipairs({ FX_STAMP, FX_OVER, FX_TYRE }) do
    rawset(_G, fx .. 'Callbacks', { setShaderConsts = function() pushConsts(fx) end,
      onEnabled = function() return true end })
  end
  local size = floor(oc.mapSize)
  -- higher renderPriority runs first: stamp (in place), overlay, tyres
  local st = effect(FX_STAMP, {
    { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'ObjTranslucentBin' }, { 'renderPriority', '60' },
    { 'shader', shStamp }, { 'stateBlock', SB_STAMP }, { 'target', TARGET },
    { 'targetSize', size .. ' ' .. size }, { 'targetFormat', 'GFXFormatR16G16B16A16F' },
    { 'targetClear', 'PFXTargetClear_None' } }, {})
  -- scene colour in slot 0, as the engine's own post effects read $backBuffer
  local ov = effect(FX_OVER, {
    { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'ObjTranslucentBin' }, { 'renderPriority', '50' },
    { 'shader', shOver }, { 'stateBlock', SB_OVER .. 'W' }, { 'target', '$backBuffer' } },
    { '$backBuffer', '#prepass[RT0]', '#prepass[Depth]', TARGET, '#sunShadowMask', RLIT })
  local ty = effect(FX_TYRE, {
    { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'ObjTranslucentBin' }, { 'renderPriority', '49' },
    { 'shader', shTyre }, { 'stateBlock', SB_OVER }, { 'target', '$backBuffer' } },
    { '$backBuffer', '#prepass[RT0]', '#prepass[Depth]', '#sunShadowMask', RLIT })
  st:enable(); ov:enable(); ty:enable()
  setSkip(st, false); setSkip(ov, true); setSkip(ty, true)
  overOn, tyreOn = false, false
end

local function readCam()
  if core_camera and core_camera.getPosition then
    local p = core_camera.getPosition()
    if p then camX, camY, camZ = p.x, p.y, p.z; return true end
  end
  return false
end

-- map window centred on (x, y), snapped to 8 m (whole texels). A moved window keeps its
-- prints: the next stamp pass reads the old map shifted; a new one is cleared.
local function recentre(x, y, z)
  local half = oc.span * 0.5
  local x0 = floor((x - half) / 8 + 0.5) * 8
  local y0 = floor((y - half) / 8 + 0.5) * 8
  local z0 = floor(z)
  if win.set and win.span == oc.span and clearFrames == 0 then
    local tex = oc.span / oc.mapSize
    local sx, sy = (x0 - win.x0) / tex, (y0 - win.y0) / tex
    local p = shift
    shift = { (p and p[1] or 0) + sx, (p and p[2] or 0) + sy, (p and p[3] or 0) + win.z - z0 }
  else
    clearFrames = max(clearFrames, 2)
    anyPrint = false
    qHead, qTail = 1, 0
    prePainted, preTodo, preTodoN = {}, {}, 0
  end
  preScan = true
  win.x0, win.y0, win.z, win.span = x0, y0, z0, oc.span
  win.set = true
  stats.recentres = stats.recentres + 1
end

-- sun direction from the level's ScatterSky (azimuth from +y towards +x, elevation)
local function updateSun(now)
  if now - sun.t < 1 then return end
  sun.t = now
  local names = scenetree.findClassObjects and scenetree.findClassObjects('ScatterSky') or {}
  local o = names[1] and find(names[1])
  if not o then return end
  local az = tonumber(o:getField('azimuth', 0)) or 0
  local el = tonumber(o:getField('elevation', 0)) or 45
  local ce = cos(rad(el))
  sun.x, sun.y, sun.z = sin(rad(az)) * ce, cos(rad(az)) * ce, sin(rad(el))
end

local function arcKey(x, y, k)
  return (floor(x * 64 + 0.5) * 1048576 + floor(y * 64 + 0.5)) * 8 + k
end

-- one swept wheel print: hub path p0 -> p1, axle unit vector (xy), tyre radius, tyre list
-- { {o = offset along the axle, w = width} }, surface kind, strength 0..1, berm reach
-- (x half width, 1 = none), undisturbed ground z (nil: the tyre bottom)
local function stamp(p0x, p0y, p0z, p1x, p1y, p1z, axx, axy, R, tyres, kind, strength, berm, groundZ)
  if not win.set then return end
  local dx, dy = p1x - p0x, p1y - p0y
  local L = sqrt(dx * dx + dy * dy)
  local heading
  if L > 1e-3 then heading = atan2(dy, dx) else heading = atan2(axx, -axy) end
  local z = (groundZ or ((p0z + p1z) * 0.5 - R)) - win.z
  if arcCount > ARC_MAX then arcAt, arcCount, tailAt = {}, 0, {} end
  for k = 1, #tyres do
    local ty = tyres[k]
    local ox, oy = axx * ty.o, axy * ty.o
    local s0 = 0
    local merged = false
    -- splats have no along-track pattern: no arc bookkeeping, no merging
    if kind ~= KIND_SPLAT then
      local k0, k1 = arcKey(p0x, p0y, k), arcKey(p1x, p1y, k)
      s0 = arcAt[k0] or 0
      arcAt[k0] = nil
      local qi = tailAt[k0]
      tailAt[k0] = nil
      if L > 1e-3 then
        arcAt[k1] = s0 + L
        arcCount = arcCount + 1
        -- extend the same wheel's waiting segment when it goes on straight
        local e = qi and qi >= qHead and qi <= qTail and queue[qi]
        if e and e[9] == kind and e[5] == ty.w * 0.5 and abs(e[6] - z) < 0.05
            and abs(e[3] - p0x - ox) < 1e-3 and abs(e[4] - p0y - oy) < 1e-3 then
          local ex, ey = e[3] - e[1], e[4] - e[2]
          local el = sqrt(ex * ex + ey * ey)
          if el > 1e-3 and (ex * dx + ey * dy) / (el * L) > 0.995 and el + L < oc.mergeMax then
            e[3], e[4] = p1x + ox, p1y + oy
            e[7] = atan2(e[4] - e[2], e[3] - e[1])
            tailAt[k1] = qi
            merged = true
            stats.merged = (stats.merged or 0) + 1
          end
        end
      else
        arcAt[k0] = s0
      end
      if not merged and L > 1e-3 then tailAt[k1] = qTail + 1 end
    end
    if not merged then
      qTail = qTail + 1
      local e = queue[qTail]
      if not e then e = {}; queue[qTail] = e end
      e[1], e[2], e[3], e[4] = p0x + ox, p0y + oy, p1x + ox, p1y + oy
      -- the shader wraps the phase at 64: send the arc length modulo that period
      e[5], e[6], e[7], e[8] = ty.w * 0.5, z, heading, s0 % (64 / oc.phasePerMetre)
      e[9], e[10], e[11] = kind, strength, berm
    end
    stats.queued = stats.queued + 1
  end
  if qTail - qHead + 1 > oc.queueMax then
    local drop = qTail - qHead + 1 - oc.queueMax
    qHead = qHead + drop
    stats.dropped = stats.dropped + drop
  end
end

-- print of a wheel in soft ground (P.stampWheel): kind from the soft layer under the hub
-- soft layer names that read as dry soil (desert dirt): drawn with the sand look (no wet
-- darkening, no puddles) although the mud pipeline treats them as mud
local dryOf = {}
-- kinds drawn with the dry (sand) look: no wet darkening, no puddles
local DRY_KIND = { sand = true, snow = true, firm = true }
local function drySoil(x, y)
  local name = P.layerNameAt and P.layerNameAt(x, y)
  if not name then return false end
  local d = dryOf[name]
  if d == nil then
    d = false
    local low = name:lower()
    for _, part in ipairs(oc.drySoil or {}) do if low:find(part, 1, true) then d = true end end
    dryOf[name] = d
  end
  return d
end

local function stampSoft(p0x, p0y, p0z, p1x, p1y, p1z, axx, axy, R, tyres)
  local kind = KIND_MUD
  local mx, my = (p0x + p1x) * 0.5, (p0y + p1y) * 0.5
  local k = P.kindAtWorld and P.kindAtWorld(mx, my)
  if DRY_KIND[k] or drySoil(mx, my) then kind = KIND_SAND end
  local br = oc.bermReach
  -- the undisturbed surface (rut depth for puddles); the tyre bottom where it is unknown
  local rest = P.restAt and P.restAt((p0x + p1x) * 0.5, (p0y + p1y) * 0.5)
  local bottom = (p0z + p1z) * 0.5 - R
  if not rest or rest < bottom then rest = bottom end
  stamp(p0x, p0y, p0z, p1x, p1y, p1z, axx, axy, R, tyres, kind, 1,
    (k and br[k]) or (kind == KIND_SAND and (br.sand or 1.8)) or (br.mud or 1.6), rest)
end

-- Pre-rutted decal roads (deepnode_preRut, main P.pre.prints): their groove lines become plain
-- mud prints (KIND_PLAIN: no tyre pattern) whose ground z is the surface before the road carved
-- it, so the trench rule draws the deep grooves wet and slick; the pinned road tiles get their
-- pools. Painted as the map
-- window takes them in (a new or moved window, a cleared rect), a few segments per frame.
local function preWindow()
  preScan = false
  local pr = oc.prePrints ~= false and P.pre and P.pre.prints
  if not (pr and win.set) then return end
  local x0, y0, x1, y1 = win.x0, win.y0, win.x0 + win.span, win.y0 + win.span
  for i = 1, #pr - 4, 5 do
    local ax, ay, bx, by = pr[i], pr[i + 1], pr[i + 2], pr[i + 3]
    local lx, hx, ly, hy = min(ax, bx), max(ax, bx), min(ay, by), max(ay, by)
    if not (lx >= x0 and hx <= x1 and ly >= y0 and hy <= y1) and prePainted[i] == true then prePainted[i] = nil end
    if hx >= x0 and lx <= x1 and hy >= y0 and ly <= y1 and not prePainted[i] then
      prePainted[i] = 'q'
      preTodoN = preTodoN + 1
      preTodo[preTodoN] = i
    end
  end
  local pd = P.poolDirty
  if pd then
    local T = ctx.tileSize or (ctx.N * ctx.cell)
    for _, t in pairs(ctx.tiles) do
      if t.pre and not t.lastStamp and t.x0 + T > x0 and t.x0 < x1 and t.y0 + T > y0 and t.y0 < y1 then pd[t] = true end
    end
  end
end

local function preFeed()
  if preScan then preWindow() end
  local pr = P.pre and P.pre.prints
  if preTodoN == 0 or not pr then return end
  local per = oc.prePerFrame or 8
  local sent = 0
  while preTodoN > 0 and sent < per and qTail - qHead + 1 < MAX_SEG do
    local i = preTodo[preTodoN]
    preTodo[preTodoN] = nil
    preTodoN = preTodoN - 1
    local ax, ay, bx, by, w = pr[i], pr[i + 1], pr[i + 2], pr[i + 3], pr[i + 4]
    local mx, my = (ax + bx) * 0.5, (ay + by) * 0.5
    local z = P.preGroundAt and P.preGroundAt(mx, my)
    if z then
      local dx, dy = bx - ax, by - ay
      local L = sqrt(dx * dx + dy * dy)
      local axx, axy = 1, 0
      if L > 1e-4 then axx, axy = dy / L, -dx / L end
      -- dry kinds have no wet floor or pools: only a print pattern there, so nothing to paint
      local k = P.kindAtWorld and P.kindAtWorld(mx, my)
      if not (DRY_KIND[k] or drySoil(mx, my)) then
        stamp(ax, ay, z + 0.4, bx, by, z + 0.4, axx, axy, 0.4, { { o = 0, w = w } }, KIND_PLAIN, 1, 1, z)
        sent = sent + 1
      end
    end
    prePainted[i] = true
  end
end

-- erase prints over a rut tile that DeepNode reset (idle reset, clear ruts)
local function clearRect(x0, y0, x1, y1)
  if not (win.set and anyPrint) then return end
  if x1 < win.x0 or y1 < win.y0 or x0 > win.x0 + win.span or y0 > win.y0 + win.span then return end
  if clrN >= 256 then return end
  local pr = P.pre and P.pre.prints
  if pr then
    for i = 1, #pr - 4, 5 do
      if prePainted[i] == true and max(pr[i], pr[i + 2]) >= x0 and min(pr[i], pr[i + 2]) <= x1
          and max(pr[i + 1], pr[i + 3]) >= y0 and min(pr[i + 1], pr[i + 3]) <= y1 then
        prePainted[i] = nil
        preScan = true
      end
    end
  end
  clrN = clrN + 1
  local b = (clrN - 1) * 4
  clr[b + 1], clr[b + 2], clr[b + 3], clr[b + 4] = x0, y0, x1, y1
end

-- Pooled water (overlay.puddleMode 'fill'). A rut tile that has been quiet for poolQuiet s
-- gets its pools worked out from its cell heights (priority flood over the tile and a margin
-- of one tile, missing tiles as undug ground at the tile's mean rest height; the window border
-- drains): every closed hollow fills to puddles x its spill depth. The pools are sent to the
-- map as water rects (one per pool and 1 m row band, plus a dry rect over the tile first) in
-- the paint slots the prints leave free; the stamp pass marks the mud print texels in a rect
-- with the level, the overlay draws water where the surface lies below it. Ruts too shallow
-- or too short to close hold none.
local ffi = require('ffi')
local tnew = (function() local ok, f = pcall(require, 'table.new') return ok and f or function() return {} end end)()
local huge = math.huge
local KIND_WATER, KIND_DRY = 8, 9
local poolQ, pqHead, pqTail = {}, 1, 0
local poolDirty = {}
local poolBudget = 0
local pz, pF, pDone, pLab, heapI, heapV = nil, nil, nil, nil, nil, nil
local pCap = 0
local poolStats = { tiles = 0, pools = 0, rects = 0, ms = 0, maxMs = 0 }

local function poolArrays(n)
  if n <= pCap then return end
  pCap = n
  -- 0-based Lua tables, zero-filled like ffi.new: ffi indexing no longer JIT-compiles (game 0.40.6)
  local function arr(m) local t = tnew(m + 1, 0) for k = 0, m - 1 do t[k] = 0 end return t end
  pz, pF, pDone, pLab = arr(n), arr(n), arr(n), arr(n)
  heapI, heapV = arr(n + 1), arr(n + 1)
end

local function poolRect(x0, y0, x1, y1, z, kind)
  pqTail = pqTail + 1
  local e = poolQ[pqTail]
  if not e then e = {}; poolQ[pqTail] = e end
  e[1], e[2], e[3], e[4], e[5], e[6] = x0, y0, x1, y1, z, kind
end

-- binary min-heap over cell indices (heapI) keyed by fill level (heapV), hn entries
local hn = 0
local function hpush(q, v)
  hn = hn + 1
  local c = hn
  while c > 1 do
    local par = floor(c / 2)
    if heapV[par] <= v then break end
    heapI[c], heapV[c] = heapI[par], heapV[par]
    c = par
  end
  heapI[c], heapV[c] = q, v
end
local function hpop()
  local q, v = heapI[1], heapV[1]
  local lq, lv = heapI[hn], heapV[hn]
  hn = hn - 1
  if hn == 0 then return q, v end
  local c = 1
  while true do
    local l = c * 2
    if l > hn then break end
    if l < hn and heapV[l + 1] < heapV[l] then l = l + 1 end
    if heapV[l] >= lv then break end
    heapI[c], heapV[c] = heapI[l], heapV[l]
    c = l
  end
  heapI[c], heapV[c] = lq, lv
  return q, v
end

local DI, DJ = { -1, 1, 0, 0 }, { 0, 0, -1, 1 }

-- pools of rut tile t (see above); returns the number of pools found
local function computePools(t)
  local N, KEY, tiles, decodeZ, CELL = ctx.N, ctx.KEY, ctx.tiles, ctx.decodeZ, ctx.cell
  local ter = ctx.ter
  if not (N and tiles and decodeZ and CELL and ter and t.rut and t.rest) then return 0 end
  local Mg = N
  local W = N + 2 * Mg + 1
  poolArrays(W * W)
  local N1 = N + 1
  -- undug level of the tile: mean rest height
  local rs = 0
  for k = 0, N1 * N1 - 1 do rs = rs + t.rest[k] end
  local restMean = rs / (N1 * N1)
  local cx0, cy0 = t.tx * N - Mg, t.ty * N - Mg
  for j = 0, W - 1 do
    local cy = cy0 + j
    local ty = floor(cy / N)
    local ly = cy - ty * N
    for i = 0, W - 1 do
      local cx = cx0 + i
      local tx = floor(cx / N)
      local tt = tiles[ty * KEY + tx]
      local q = j * W + i
      if tt and tt.rut then pz[q] = decodeZ(tt, ly * N1 + cx - tx * N) else pz[q] = restMean end
      pDone[q] = 0
      pLab[q] = 0
    end
  end
  -- priority flood from the window border: pF = lowest level water at a cell can drain at
  hn = 0
  for i = 0, W - 1 do
    local a, b, c, d = i, (W - 1) * W + i, i * W, i * W + W - 1
    if pDone[a] == 0 then pDone[a] = 1; pF[a] = pz[a]; hpush(a, pz[a]) end
    if pDone[b] == 0 then pDone[b] = 1; pF[b] = pz[b]; hpush(b, pz[b]) end
    if pDone[c] == 0 then pDone[c] = 1; pF[c] = pz[c]; hpush(c, pz[c]) end
    if pDone[d] == 0 then pDone[d] = 1; pF[d] = pz[d]; hpush(d, pz[d]) end
  end
  while hn > 0 do
    local q, v = hpop()
    local i, j = q % W, floor(q / W)
    for d = 1, 4 do
      local ni, nj = i + DI[d], j + DJ[d]
      if ni >= 0 and nj >= 0 and ni < W and nj < W then
        local nq = nj * W + ni
        if pDone[nq] == 0 then
          pDone[nq] = 1
          local f = pz[nq]
          if f < v then f = v end
          pF[nq] = f
          hpush(nq, f)
        end
      end
    end
  end
  -- pools inside the tile: wet cells joined 4-way at the same spill level
  local minD = oc.poolMin or 0.03
  local fill = min(1, max(0, oc.puddles or 0))
  local band = max(1, floor(1 / CELL + 0.5))
  local x0w, y0w = ter.ox + cx0 * CELL, ter.oy + cy0 * CELL
  local half = CELL * 0.5
  -- dry the tile first (its pools may have shrunk or moved)
  poolRect(x0w + Mg * CELL - half, y0w + Mg * CELL - half, x0w + (Mg + N) * CELL + half,
    y0w + (Mg + N) * CELL + half, 0, KIND_DRY)
  local npool = 0
  local stack, cells = {}, {}
  for j = Mg, Mg + N do
    for i = Mg, Mg + N do
      local q = j * W + i
      if pLab[q] == 0 and pF[q] - pz[q] > 0.002 then
        npool = npool + 1
        local F = pF[q]
        local zmin = huge
        local nc = 0
        stack[1] = q
        local sn = 1
        pLab[q] = npool
        while sn > 0 do
          local c = stack[sn]
          sn = sn - 1
          nc = nc + 1
          cells[nc] = c
          if pz[c] < zmin then zmin = pz[c] end
          local ci, cj = c % W, floor(c / W)
          for d = 1, 4 do
            local ni, nj = ci + DI[d], cj + DJ[d]
            if ni >= Mg and nj >= Mg and ni <= Mg + N and nj <= Mg + N then
              local nq = nj * W + ni
              if pLab[nq] == 0 and pF[nq] - pz[nq] > 0.002 and abs(pF[nq] - F) < 1e-4 then
                pLab[nq] = npool
                sn = sn + 1
                stack[sn] = nq
              end
            end
          end
        end
        local D = F - zmin
        if D >= minD then
          local level = zmin + D * fill
          -- bounding rect per row band of the cells under the level
          local boxes = {}
          for k = 1, nc do
            local c = cells[k]
            if pz[c] < level then
              local ci, cj = c % W, floor(c / W)
              local b = floor((cj - Mg) / band)
              local bx = boxes[b]
              if not bx then
                boxes[b] = { ci, cj, ci, cj }
              else
                if ci < bx[1] then bx[1] = ci end
                if cj < bx[2] then bx[2] = cj end
                if ci > bx[3] then bx[3] = ci end
                if cj > bx[4] then bx[4] = cj end
              end
            end
          end
          for _, bx in pairs(boxes) do
            poolRect(x0w + bx[1] * CELL - half, y0w + bx[2] * CELL - half, x0w + bx[3] * CELL + half,
              y0w + bx[4] * CELL + half, level, KIND_WATER)
            poolStats.rects = poolStats.rects + 1
          end
          poolStats.pools = poolStats.pools + 1
        end
      end
    end
  end
  return npool
end

-- main marks every stamped tile (P.poolDirty); quiet ones within the map get their pools
local function poolFrame(dt)
  if (oc.puddleMode or 'fill') ~= 'fill' or (oc.puddles or 0) <= 0 then return end
  poolBudget = min(2, poolBudget + dt * (oc.poolMaxPerSec or 6))
  if poolBudget < 1 or not win.set then return end
  local now = ctx.simTime and ctx.simTime() or 0
  local quiet = oc.poolQuiet or 0.8
  for t in pairs(poolDirty) do
    if not t.rut then
      poolDirty[t] = nil
    elseif now - (t.lastStamp or 0) > quiet then
      poolDirty[t] = nil
      local x = ctx.ter.ox + (t.tx + 0.5) * ctx.N * ctx.cell
      local y = ctx.ter.oy + (t.ty + 0.5) * ctx.N * ctx.cell
      local inWin = x > win.x0 and y > win.y0 and x < win.x0 + win.span and y < win.y0 + win.span
      local dry = (P.kindAtWorld and DRY_KIND[P.kindAtWorld(x, y)]) or drySoil(x, y)
      if inWin and not dry then
        local timer = hptimer and hptimer()
        computePools(t)
        local ms = timer and timer:stop() or 0
        poolStats.tiles = poolStats.tiles + 1
        poolStats.ms = poolStats.ms + ms
        if ms > poolStats.maxMs then poolStats.maxMs = ms end
        poolBudget = poolBudget - 1
        return
      end
    end
  end
end

-- tyre wetness the tyre pass draws: water (puddles) or a fresh mud coat, drying after the
-- tyre left the mud (overlay.tyreMudDry s)
local function tyreWet(W)
  local w = max(W.wet or 0, W.water or 0)
  -- shader coat: fresh mud is wet per arc (binT), not the whole tyre
  if (W.kind or 'mud') == 'mud' and (W.coat or 0) > 0 and not (oc.tyreCoat and W.bins) then
    local age = max(0, wheelNow - (W.mudT or -1e9))
    w = max(w, min(1, W.coat * 1.5) * exp(-age / max(1, oc.tyreMudDry)) * oc.tyreMudWet)
  end
  return w
end

-- mud splats thrown by a wheel spinning in mud (MudRunner's terrain mud decals): blobs land
-- behind the wheel (against its travel; either side when it spins on the spot), more and
-- further with more spin; each is a short capsule stamped as kind 4
local splatTyre = { { o = 0, w = 0.2 } }
local function throwSplats(W)
  local sp = oc.splats
  local f = W.frame
  local dt = wheelNow - (W.ovSplT or wheelNow)
  W.ovSplT = wheelNow
  if dt <= 0 or dt > 0.5 then return end
  local spin = W.lastSpin or 0
  -- mud only (the soft-ground time also counts sand)
  if wheelNow - (W.mudT or -1e9) > 0.3 or spin < sp.minSpin or (W.groundKind or 'mud') ~= 'mud' then
    W.ovSplAcc = 0
    return
  end
  -- prints first: no splats while the paint queue is busy; none from dry soil
  if qTail - qHead + 1 > oc.queueMax * 0.25 or drySoil(f[1], f[2]) then return end
  local acc = (W.ovSplAcc or 0) + dt * min(sp.maxPerSec, sp.perSpin * spin)
  local axx, axy = f[4], f[5]
  local al = sqrt(axx * axx + axy * axy)
  if al < 0.3 then W.ovSplAcc = 0; return end
  axx, axy = axx / al, axy / al
  local vx, vy = W.vel and W.vel[1] or 0, W.vel and W.vel[2] or 0
  local vl = sqrt(vx * vx + vy * vy)
  local reach = sp.reach * min(1, spin / sp.fullSpin)
  while acc >= 1 do
    acc = acc - 1
    local bx, by
    if vl > 0.5 then bx, by = -vx / vl, -vy / vl
    else
      local sg = random() < 0.5 and -1 or 1
      bx, by = -axy * sg, axx * sg
    end
    local d = W.R * 0.8 + random() * reach
    local side = (random() - 0.5) * (1.0 + d * 0.9)
    local px, py = f[1] + bx * d + axx * side, f[2] + by * d + axy * side
    local r = sp.sizeMin + (sp.sizeMax - sp.sizeMin) * random() ^ 2
    local g = P.restAt and P.restAt(px, py) or (f[3] - W.R)
    splatTyre[1].w = 2 * r
    stamp(px - bx * r * 0.4, py - by * r * 0.4, g, px + bx * r * (0.6 + d * 0.3), py + by * r * (0.6 + d * 0.3), g,
      -by, bx, 0, splatTyre, KIND_SPLAT, 0.6 + 0.4 * random(), 1, g)
    stats.splats = (stats.splats or 0) + 1
  end
  W.ovSplAcc = acc
end

-- track kind on hard terrain by its material name (overlay.tracks.grass / .dirt name parts),
-- cached per name; false = no track (asphalt, concrete, rock...)
local surfaceKindOf = {}
local function surfaceKind(x, y)
  local name = P.layerNameAt and P.layerNameAt(x, y)
  if not name then return false end
  local k = surfaceKindOf[name]
  if k ~= nil then return k end
  local low = name:lower()
  k = false
  for _, part in ipairs(oc.tracks.grass) do if low:find(part, 1, true) then k = KIND_GRASS end end
  if not k then
    for _, part in ipairs(oc.tracks.dirt) do if low:find(part, 1, true) then k = KIND_DIRT end end
  end
  surfaceKindOf[name] = k
  return k
end

-- per wheel and frame (wheelMud.eachWheel): mud carried onto hard ground, tracks on grass and
-- dirt, splats, tyre pass candidates
local function onWheel(vid, W)
  local f = W.frame
  local cx, cy, cz = f[1], f[2], f[3]
  if oc.splats.enabled and win.set then throwSplats(W) end
  -- hard ground prints: a coated wheel off the soft ground leaves its coat (carried mud / sand
  -- dust); a clean one on grass or dirt terrain leaves a flattened / compacted track
  local cc, tr = oc.carry, oc.tracks
  local hard = wheelNow - (W.mudT or -1e9) > cc.afterSoft
  local coat = W.coat or 0
  -- snow leaves no stain on hard ground (it melts off), firm ground builds no coat
  local carry = cc.enabled and coat >= cc.minCoat and W.kind ~= 'snow' and W.kind ~= 'firm'
  local wt = oc.wetTracks
  -- wet prints only once the tyre is out of the water (none on the bed under it)
  local wetness = wt.enabled and (W.water or 0) <= 0.02 and (W.wet or 0) or 0
  local wetTrack = not carry and wetness >= wt.minWet
  if hard and (carry or wetTrack or tr.enabled) and win.set then
    local q = W.ovCarry
    if not q then
      W.ovCarry = { cx, cy, cz }
    else
      local dx, dy = cx - q[1], cy - q[2]
      local d2 = dx * dx + dy * dy
      local step = (carry or wetTrack) and cc.step or tr.step
      if d2 > 25 then
        q[1], q[2], q[3] = cx, cy, cz
      elseif d2 >= step * step then
        local axx, axy = f[4], f[5]
        local al = sqrt(axx * axx + axy * axy)
        if al > 0.3 then
          if carry then
            local kind = (W.kind == 'sand') and KIND_DUST or KIND_CARRY
            stamp(q[1], q[2], q[3], cx, cy, cz, axx / al, axy / al, W.R, W.tyres, kind, min(1, coat * cc.perCoat), 1)
            stats.carried = stats.carried + 1
          elseif wetTrack then
            stamp(q[1], q[2], q[3], cx, cy, cz, axx / al, axy / al, W.R, W.tyres, KIND_WET, min(1, wetness * wt.perWet), 1)
            lastWet = wheelNow
            stats.wetTracks = (stats.wetTracks or 0) + 1
          else
            -- only on the terrain itself (not on a road mesh or bridge over it)
            local kind = not (P.onRoadAt and P.onRoadAt(cx, cy)) and surfaceKind(cx, cy)
            local tz = kind and core_terrain and core_terrain.getTerrainHeight(vec3(cx, cy, 0))
            if tz and math.abs(cz - W.R - tz) < tr.maxGap then
              stamp(q[1], q[2], q[3], cx, cy, cz, axx / al, axy / al, W.R, W.tyres, kind, 1, 1, tz)
              stats.tracks = (stats.tracks or 0) + 1
            end
          end
        end
        q[1], q[2], q[3] = cx, cy, cz
      end
    end
  else
    W.ovCarry = nil
  end
  -- tyre pass candidates: wet or (screen-space coat) coated wheels near the camera
  local ssCoat = oc.tyreCoat and coat > 0.02
  local wet = oc.tyres and tyreWet(W) or 0
  if wet < 0.02 and not ssCoat then W.ssFrame, W.ssDraw = nil, nil; return end
  local dx, dy, dz = cx - camX, cy - camY, cz - camZ
  local d2 = dx * dx + dy * dy + dz * dz
  if d2 > oc.tyreRange * oc.tyreRange then W.ssFrame, W.ssDraw = nil, nil; return end
  W.ssFrame = true
  -- W.ssDraw: the shader draws this wheel's coat (wheelMud hides its skin); out of view it
  -- keeps the last answer, so a wheel turning into view shows no skin for a frame
  if oc.tyreCoat and W.bins then
    if W.ssDraw == nil then W.ssDraw = true end
  else
    W.ssDraw = nil
  end
  if ctx.pointInView and not ctx.pointInView(cx, cy, cz, W.R) then return end
  candN = candN + 1
  cand[candN] = W
  candD[W] = d2
  W.ovWet = wet
end

local function byDist(a, b) return candD[a] < candD[b] end

local function hw(W)
  local h = 0
  for i = 1, #W.tyres do
    local t = W.tyres[i]
    h = max(h, math.abs(t.o) + t.w * 0.5)
  end
  return h
end

-- coat colour packed for the shader (6 bits a channel)
local function q6(v) return floor(min(1, max(0, v)) * 63 + 0.5) end
local function packColor(r, g, b)
  return q6(r) + q6(g) * 64 + q6(b) * 4096
end

-- the 32 perimeter arcs of a wheel (wheelMud W.bins / W.binT) as 4 float4 for tyreWetP.hlsl:
-- an arc = coat (7 bits, x coatMax / 127) + 128 x freshness (4 bits: wet fresh mud, fading
-- over tyreMudDry s since the arc last picked mud up; mud kinds only), two arcs a float
-- (arc 2k + 2048 x arc 2k+1: 22 bits, exact in a float)
local sendBins
do
local pk = {}
local PNAME = {}
for i = 0, MAX_WHEELS - 1 do PNAME[i] = { 'dnWp' .. i .. 'a', 'dnWp' .. i .. 'b', 'dnWp' .. i .. 'c', 'dnWp' .. i .. 'd' } end
function sendBins(W, i, on)
  local b, bt = on and W.bins, W.binT
  local sc = 127 / max(0.01, ctx.cfg.clods.coatMax or 3)
  local dry = max(1, oc.tyreMudDry)
  local mud = (W.kind or 'mud') == 'mud'
  for k = 0, 15 do
    local v = 0
    for h = 0, 1 do
      local s = 2 * k + h + 1
      local cq = b and floor(min(127, max(0, b[s]) * sc) + 0.5) or 0
      local fq = 0
      if b and mud and cq > 0 then fq = floor(15 * exp(-max(0, wheelNow - bt[s]) / dry) + 0.5) end
      v = v + (cq + 128 * fq) * (h == 0 and 1 or 2048)
    end
    pk[k + 1] = v
  end
  local nm = PNAME[i]
  for j = 0, 3 do setConst(FX_TYRE, nm[j + 1], pk[4 * j + 1], pk[4 * j + 2], pk[4 * j + 3], pk[4 * j + 4]) end
end
end

local function sendTyres(wm)
  beginConsts(FX_TYRE)
  for k = candN + 1, #order do order[k] = nil end
  for k = 1, candN do order[k] = cand[k] end
  tsort(order, byDist)
  local n = min(candN, MAX_WHEELS, oc.tyreMaxWheels)
  for i = 0, n - 1 do
    local W = order[i + 1]
    local f = W.frame
    setConst(FX_TYRE, 'dnWa' .. i, f[1], f[2], f[3], W.R)
    setConst(FX_TYRE, 'dnWb' .. i, f[4], f[5], f[6], hw(W))
    setConst(FX_TYRE, 'dnWc' .. i, f[7], f[8], f[9], W.rimR or W.R * 0.6)
    local cr, cg, cb = wm.coatAlbedo(W)
    -- y: sink share of the sidewall (last mud depth / sidewall height, 6 bits: that band
    -- takes mud like the tread) x 1024 + tread speed x 16 (wet fresh mud smears round a fast tyre)
    local side = max(0.05, (W.R or 0.5) - (W.rimR or (W.R or 0.5) * 0.6))
    local imm = floor(min(1, max(0, (W.lastDepth or 0) / side)) * 63 + 0.5)
    local spd = min(1023, floor(abs(W.omega or 0) * (W.R or 0.5) * 16 + 0.5))
    setConst(FX_TYRE, 'dnWd' .. i, W.ovWet or 0, imm * 1024 + spd, packColor(cr, cg, cb), (W.seed or 0) % 97)
    sendBins(W, i, oc.tyreCoat)
    if W.ssDraw ~= nil then W.ssDraw = true end
  end
  -- beyond the shader's wheel count: wheelMud draws their skin
  for k = n + 1, candN do
    local W = order[k]
    if W.ssDraw ~= nil then W.ssDraw = false end
  end
  for k = 1, candN do candD[cand[k]] = nil; cand[k] = nil end
  candN = 0
  stats.tyres = n
  return n
end

-------------------------------------------------------------------------------
-- decal roads over soft ground drawn by shader (roads.mode 'shader', cfg overlay.roads)
-------------------------------------------------------------------------------
-- The decal roads main hid over soft ground (P.roadsHidden) are cut into quads at start: the
-- left / right edge points of two neighbouring spline samples, as the engine builds its strip.
-- A road map (#deepnode_road, roadStampP.hlsl) over rc.span m around the camera keeps up to
-- rc.layers road entries per texel (the engine stacks translucent decal roads: up to 7 on one
-- point of the gridmap_v2 pit); the quads are painted into it as the map window moves (only
-- those over the newly covered strip, nearest first: the old content is shifted).
-- roadLitP.hlsl packs the engine's diffuse light buffer and AO, then roadDrawP.hlsl draws one
-- pass per key (renderPriority + material, in the engine's draw order) from the map onto the
-- depth buffer's surface, lit like the engine's decal colour pass: the road lies on the mud as
-- dug, ruts included. The light pass runs at PFXBeforeBin ReflectDepthBin (#lightinfo reads 0
-- by ObjTranslucentBin, measured 2026-11-08); the map and draw passes at PFXBeforeBin
-- ObjTranslucentBin before the rut overlay (50), so tyre prints draw over the roads and glass /
-- particles over both (RenderBinWater and CloudComposeBin run after the rut overlay).
local rc = nil           -- cfg overlay.roads
local roadOn = false
local rkeys = {}         -- key -> { name, col, opa, nrm, ao, tint = {r, g, b, a}, met, rough, nstr, prio }
-- quads: { lx0, ly0, rx0, ry0, lx1, ly1, rx1, ry1, v0, v1, z0, z1, fade0, fade1, key, x0, y0, x1, y1 }
local rquads = {}
local rgrid = {}         -- 16 m bucket key -> { quad index, ... }
local RB = 16
local rwin = { x0 = 0, y0 = 0, z = 0, span = 192, size = 768, layers = 4, snap = 16, set = false }
local rq, rqh, rqt = {}, 1, 0
local rshift = nil
local rclear = 0
local rmark, rmarkN = {}, 0
local rpresent = {}      -- key -> true while quads of it lie in the window
local rstampOn, rlitOn, rdrawOn = nil, nil, {}

-- The engine's light packed into #deepnode_roadLit at ReflectDepthBin (roadLitP.hlsl): read by
-- the road passes and the rut overlay (#lightinfo reads 0 where they run). Made by whichever
-- starts first; skipped while nothing reads it (litFrame).
local function makeLit()
  if find(FX_RLIT) then return end
  local shL = SH_RLIT .. '_' .. sourceRev(RLIT_PATH)
  makeShader(shL, RLIT_PATH)
  shaderNames[#shaderNames + 1] = shL
  makeStateBlock(SB_RLIT, 'plp')
  rawset(_G, FX_RLIT .. 'Callbacks', { setShaderConsts = function() pushConsts(FX_RLIT) end,
    onEnabled = function() return true end })
  local lt = effect(FX_RLIT, {
    { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'ReflectDepthBin' }, { 'renderPriority', '50' },
    { 'shader', shL }, { 'stateBlock', SB_RLIT }, { 'target', RLIT },
    { 'targetScale', '1 1' }, { 'targetFormat', 'GFXFormatR16G16B16A16F' },
    { 'targetClear', 'PFXTargetClear_None' } },
    { '#lightinfo', (not rc or rc.ao ~= false) and '#gtaoOutput' or '', '#prepass[Depth]' })
  lt:enable()
  setSkip(lt, true)
  rlitOn = false
end
local rstats = { roads = 0, quads = 0, painted = 0, recentres = 0, keys = 0, skippedKeys = 0 }

local function bucketKey(bx, by) return (by + 32768) * 65536 + (bx + 32768) end

local function matTexture(m, names)
  for _, n in ipairs(names) do
    local ok, v = pcall(function() return m:getField(n, 0) end)
    if ok and v and v ~= '' then return tostring(v) end
  end
  return ''
end

local function colorFactor(m)
  local ok, v = pcall(function() return m:getField('baseColorFactor', 0) end)
  v = ok and tostring(v or '') or ''
  local r, g, b, a = v:match('([%d%.%-]+)%s+([%d%.%-]+)%s+([%d%.%-]+)%s*([%d%.%-]*)')
  if r then return { tonumber(r) or 1, tonumber(g) or 1, tonumber(b) or 1, tonumber(a) or 1 } end
  return { 1, 1, 1, 1 }
end

local function numField(o, f, d)
  local ok, v = pcall(function() return o:getField(f, 0) end)
  return ok and tonumber(v) or d
end

-- quads of the roads main hid; returns the number of roads taken
local function buildRoads()
  rkeys, rquads, rgrid = {}, {}, {}
  local mats, kinds, roads = {}, {}, {}
  for _, road in ipairs(P.roadsHidden or {}) do
    local okM, mat = pcall(function() return tostring(road:getField('material', 0) or '') end)
    mat = okM and mat or ''
    local lmat = mat:lower()
    local skip = mat == ''
    for _, t in ipairs(rc.skipMatch or {}) do
      if t ~= '' and lmat:find(tostring(t):lower(), 1, true) then skip = true end
    end
    local mo = not skip and find(mat)
    if mo then
      local m = mats[mat]
      if m == nil then
        local col = matTexture(mo, { 'baseColorMap', 'colorMap', 'diffuseMap' })
        m = false
        if col ~= '' then
          local tint = colorFactor(mo)
          -- the engine's layer opacity is opacityFactor x opacity map; baseColorFactor alpha is not
          -- used (defaultMat.hlsl; furrows 0.7 and water 0.5 made the layers translucent here)
          tint[4] = numField(mo, 'opacityFactor', 1)
          m = { name = mat, col = col, opa = matTexture(mo, { 'opacityMap' }), nrm = matTexture(mo, { 'normalMap' }),
            ao = matTexture(mo, { 'ambientOcclusionMap' }), tint = tint, met = numField(mo, 'metallicFactor', 0), rough = numField(mo, 'roughnessFactor', 1),
            nstr = numField(mo, 'normalMapStrength', 1) }
        end
        mats[mat] = m
      end
      if m then
        local prio = numField(road, 'renderPriority', 10)
        local kk = prio .. '|' .. mat
        local k = kinds[kk]
        if not k then
          k = { prio = prio, m = m }
          kinds[kk] = k
        end
        roads[#roads + 1] = { road = road, k = k }
      end
    end
  end
  -- keys in the engine's draw order, first drawn first: higher renderPriority numbers first,
  -- lower ones on top (rig check against the engine's own decals 2026-11-07, ENGINE_FINDINGS
  -- "Baked road layer"); at most MAX_KEYS
  local list = {}
  for _, k in pairs(kinds) do list[#list + 1] = k end
  local lowTop = rc.lowPriorityOnTop ~= false
  tsort(list, function(a, b)
    if a.prio ~= b.prio then
      if lowTop then return a.prio > b.prio end
      return a.prio < b.prio
    end
    return a.m.name < b.m.name
  end)
  for i, k in ipairs(list) do
    if i <= MAX_KEYS then
      k.key = i
      local m = k.m
      rkeys[i] = { name = m.name, col = m.col, opa = m.opa, nrm = m.nrm, ao = m.ao, tint = m.tint, met = m.met, rough = m.rough,
        nstr = m.nstr, prio = k.prio }
    else
      rstats.skippedKeys = rstats.skippedKeys + 1
    end
  end
  local taken = 0
  for _, e in ipairs(roads) do
    local key = e.k.key
    local road = e.road
    local okC, ec = pcall(function() return road:getEdgeCount() end)
    ec = okC and tonumber(ec) or 0
    local Lx, Ly, Rx, Ry, Mz, D, Sz = {}, {}, {}, {}, {}, {}, {}
    local n, dist, px, py, pz = 0, 0, 0, 0, 0
    for i = 0, (key and ec or 0) - 1 do
      local okE, l, r = pcall(function() return road:getLeftEdgePosition(i), road:getRightEdgePosition(i) end)
      if okE and l and r and l.x == l.x and r.x == r.x and l.z == l.z and r.z == r.z then
        local mx, my, mz = (l.x + r.x) * 0.5, (l.y + r.y) * 0.5, (l.z + r.z) * 0.5
        -- v runs along the 3D middle line (engine UV mapping, measured 2026-10-31)
        local dd = n > 0 and sqrt((mx - px) ^ 2 + (my - py) ^ 2 + (mz - pz) ^ 2) or 0
        if n == 0 or dd > 1e-3 then
          dist = dist + dd
          n = n + 1
          Lx[n], Ly[n], Rx[n], Ry[n], Mz[n], D[n] = l.x, l.y, r.x, r.y, mz, dist
          Sz[n] = r.z - l.z -- across the road: a road along a hillside is ~1 m higher on one edge
          px, py, pz = mx, my, mz
        end
      end
    end
    if n >= 2 then
      taken = taken + 1
      local texLen = numField(road, 'textureLength', 5)
      if texLen <= 0.01 then texLen = 5 end
      local fs, fe = 0, 0
      local okF, sef = pcall(function() return tostring(road:getField('startEndFade', 0) or '') end)
      local a, b = (okF and sef or ''):match('([%d%.%-]+)%s+([%d%.%-]+)')
      if a then fs, fe = max(0, tonumber(a) or 0), max(0, tonumber(b) or 0) end
      local function fadeAt(s)
        local f = 1
        if fs > 0 then f = min(f, s / fs) end
        if fe > 0 then f = min(f, (dist - s) / fe) end
        return max(0, min(1, f))
      end
      for i = 1, n - 1 do
        local x0, x1 = min(Lx[i], Rx[i], Lx[i + 1], Rx[i + 1]), max(Lx[i], Rx[i], Lx[i + 1], Rx[i + 1])
        local y0, y1 = min(Ly[i], Ry[i], Ly[i + 1], Ry[i + 1]), max(Ly[i], Ry[i], Ly[i + 1], Ry[i + 1])
        rquads[#rquads + 1] = { Lx[i], Ly[i], Rx[i], Ry[i], Lx[i + 1], Ly[i + 1], Rx[i + 1], Ry[i + 1],
          -D[i] / texLen, -D[i + 1] / texLen, Mz[i], Mz[i + 1], fadeAt(D[i]), fadeAt(D[i + 1]), key, x0, y0, x1, y1,
          (Sz[i] + Sz[i + 1]) * 0.5 }
        local qi = #rquads
        for gy = floor((y0 - 1) / RB), floor((y1 + 1) / RB) do
          for gx = floor((x0 - 1) / RB), floor((x1 + 1) / RB) do
            local k = bucketKey(gx, gy)
            local bl = rgrid[k]
            if not bl then bl = {}; rgrid[k] = bl end
            bl[#bl + 1] = qi
          end
        end
      end
    end
  end
  rstats.roads, rstats.quads, rstats.keys = taken, #rquads, #rkeys
  return taken
end

-- queue the quads over the window rect, minus those inside the old rect (nil: all), nearest
-- to the camera first; also finds the keys present in the window
local function queueRoads(x0, y0, x1, y1, ox0, oy0, ox1, oy1)
  rmarkN = rmarkN + 1
  local mark = rmarkN
  local add, dist = {}, {}
  for k in pairs(rpresent) do rpresent[k] = nil end
  for gy = floor(y0 / RB), floor(y1 / RB) do
    for gx = floor(x0 / RB), floor(x1 / RB) do
      local bl = rgrid[bucketKey(gx, gy)]
      if bl then
        for _, qi in ipairs(bl) do
          if rmark[qi] ~= mark then
            rmark[qi] = mark
            local q = rquads[qi]
            if q[18] >= x0 and q[16] <= x1 and q[19] >= y0 and q[17] <= y1 then
              rpresent[q[15]] = true
              local inside = ox0 and q[16] >= ox0 + 1 and q[18] <= ox1 - 1 and q[17] >= oy0 + 1 and q[19] <= oy1 - 1
              if not inside then
                add[#add + 1] = qi
                dist[qi] = ((q[16] + q[18]) * 0.5 - camX) ^ 2 + ((q[17] + q[19]) * 0.5 - camY) ^ 2
              end
            end
          end
        end
      end
    end
  end
  tsort(add, function(a, b) return dist[a] < dist[b] end)
  for _, qi in ipairs(add) do
    rqt = rqt + 1
    rq[rqt] = qi
  end
end

-- road map window centred on (x, y), snapped to whole texels (~16 m)
local function roadRecentre(x, y, z)
  local half = rwin.span * 0.5
  local s = rwin.snap
  local z0 = floor(z)
  local x0 = floor((x - half) / s + 0.5) * s
  local y0 = floor((y - half) / s + 0.5) * s
  local tex = rwin.span / rwin.size
  if rwin.set and rclear == 0 then
    local ox0, oy0 = rwin.x0, rwin.y0
    local p = rshift
    rshift = { (p and p[1] or 0) + (x0 - ox0) / tex, (p and p[2] or 0) + (y0 - oy0) / tex,
      (p and p[3] or 0) + rwin.z - z0 }
    rwin.x0, rwin.y0, rwin.z = x0, y0, z0
    -- quads still queued for the old window stay queued (painted where they fall)
    queueRoads(x0, y0, x0 + rwin.span, y0 + rwin.span, ox0, oy0, ox0 + rwin.span, oy0 + rwin.span)
  else
    rclear = max(rclear, 2)
    rqh, rqt = 1, 0
    rwin.x0, rwin.y0, rwin.z = x0, y0, z0
    queueRoads(x0, y0, x0 + rwin.span, y0 + rwin.span)
  end
  rwin.set = true
  rstats.recentres = rstats.recentres + 1
end

-- per key a colour pass and a relight pass (roadDrawP.hlsl)
local function drawName(key, relight) return FX_RDRAW .. key .. (relight and 'r' or '') end
local rfx = {}           -- draw pass name -> PostEffect (cached: scenetree lookups every frame)

local function makeRoadEffects()
  local shS = SH_RSTAMP .. '_' .. sourceRev(RSTAMP_PATH)
  local shD = SH_RDRAW .. '_' .. sourceRev(RDRAW_PATH)
  local shC = SH_COPY .. '_' .. sourceRev(COPY_PATH)
  makeShader(shS, RSTAMP_PATH)
  makeShader(shD, RDRAW_PATH)
  if not find(shC) then makeShader(shC, COPY_PATH) end
  for _, n in ipairs({ shS, shD }) do shaderNames[#shaderNames + 1] = n end
  makeStateBlock(SB_RMAP, 'p')
  -- depth, road map, light (point); material maps (wrapping, mipmapped); colour blended over
  -- the scene by the road's alpha, relight multiplied into it
  makeStateBlock(SB_RDRAW, 'pppwww', 'alpha')
  makeStateBlock(SB_RMUL, 'pppwww', 'mul')
  local W, L = rwin.size, rwin.layers
  local function mapPass(name, shader, prio, src, dst)
    return effect(name, {
      { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'ObjTranslucentBin' }, { 'renderPriority', prio },
      { 'shader', shader }, { 'stateBlock', SB_RMAP }, { 'target', dst },
      { 'targetSize', (2 * L * W) .. ' ' .. W }, { 'targetFormat', 'GFXFormatR32G32B32A32F' },
      { 'targetClear', 'PFXTargetClear_None' } }, { src })
  end
  local function callbacks(name)
    rawset(_G, name .. 'Callbacks', { setShaderConsts = function() pushConsts(name) end,
      onEnabled = function() return true end })
  end
  callbacks(FX_RSTAMP)
  -- higher renderPriority runs first: after the rut map passes (60, 59) paint (map -> tmp), copy
  -- back, then the keys, all before the rut overlay (50)
  local st = mapPass(FX_RSTAMP, shS, '58', RTARGET, RTMP)
  local cp = mapPass(FX_RCOPY, shC, '57', RTMP, RTARGET)
  makeLit()
  st:enable(); cp:enable()
  setSkip(st, false); setSkip(cp, false)
  rstampOn = true
  rdrawOn = {}
  for key, m in ipairs(rkeys) do
    -- relight for every key: a decal without a normal map still writes its flat normal into
    -- the G-buffer (the ground's detail normals fade under it)
    for _, rl in ipairs({ false, true }) do
      local name = drawName(key, rl)
      callbacks(name)
      local fx = effect(name, {
        { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'ObjTranslucentBin' },
        { 'renderPriority', sfmt('%.3f', 56.9 - key * 0.02 - (rl and 0.01 or 0)) },
        { 'shader', shD }, { 'stateBlock', rl and SB_RMUL or SB_RDRAW }, { 'target', '$backBuffer' } },
        { '#prepass[Depth]', RTARGET, RLIT, rl and m.nrm or m.col, m.opa, rl and '#prepass[RT0]' or m.ao })
      fx:enable()
      setSkip(fx, true)
      rdrawOn[name] = false
      rfx[name] = fx
    end
  end
end

local function killRoadEffects()
  for _, n in ipairs({ FX_RSTAMP, FX_RCOPY, FX_RLIT, SB_RDRAW, SB_RMAP, SB_RLIT, SB_RMUL }) do kill(n) end
  rawset(_G, FX_RSTAMP .. 'Callbacks', nil)
  rawset(_G, FX_RLIT .. 'Callbacks', nil)
  for key = 1, MAX_KEYS do
    for _, rl in ipairs({ false, true }) do
      local name = drawName(key, rl)
      if find(name) then kill(name) end
      rawset(_G, name .. 'Callbacks', nil)
      vals[name] = nil
    end
  end
  vals[FX_RSTAMP], vals[FX_RLIT] = {}, {}
  rfx = {}
  roadOn = false
end

local function startRoads()
  roadOn = false
  rc = oc.roads or {}
  if not (P.roadMode and P.roadMode() == 'shader') or not P.roadsHidden or #P.roadsHidden == 0 then return false end
  rwin.span, rwin.size, rwin.set = rc.span or 192, floor(rc.mapSize or 512), false
  rwin.layers = max(1, min(8, floor(rc.layers or 8)))
  local tex = rwin.span / rwin.size
  rwin.snap = tex * max(1, floor(16 / tex + 0.5))
  rq, rqh, rqt, rshift, rclear, rmark, rmarkN = {}, 1, 0, nil, 0, {}, 0
  rpresent = {}
  for k in pairs(rstats) do rstats[k] = 0 end
  local t0 = os.clock()
  if buildRoads() == 0 then return false end
  makeRoadEffects()
  -- warm-up as for the rut map: paint in the first frames after creating the effects was lost
  if readCam() then roadRecentre(camX, camY, camZ - 3) end
  rclear = 10
  roadOn = true
  log('I', 'deepnode', sfmt('road shader on: %d roads, %d quads, %d keys (%d skipped), %d layers over %d m, %.0f ms',
    rstats.roads, rstats.quads, rstats.keys, rstats.skippedKeys, rwin.layers, floor(rwin.span),
    (os.clock() - t0) * 1000))
  return true
end

-- tyres near the camera for the road light pass (no road painted on them): a cylinder per
-- wheel from its hub nodes (read every frame; main onWheelDefs: nodes, radius, tyres), on any
-- ground: a vehicle on hard ground beside a road sends no wheel reports. A footprint box per
-- vehicle (2026-11-08, first with a height cap over the road, then a plane under the hubs) cut
-- the road out in a rectangle wherever the ground in the box stood higher (berms, dunes).
local rwh = { n = 0 } -- hub xyz, radius, unit axle xyz, half width
local pbox = {}       -- vehicle id -> footprint box for the puddle mask (overlay frame)
local function roadVehicles()
  rwh.n = 0
  for vid, vs in pairs(P.vehs or {}) do
    local veh = vs.wheelDefs and getObjectByID(vid)
    local p = veh and veh:getPosition()
    if p and (p.x - camX) ^ 2 + (p.y - camY) ^ 2 < 10000 then
      for _, d in ipairs(vs.wheelDefs) do
        if rwh.n >= 24 then return end
        local a, b = veh:getNodePosition(d.n1), veh:getNodePosition(d.n2)
        local nx, ny, nz = b.x - a.x, b.y - a.y, b.z - a.z
        local nl = sqrt(nx * nx + ny * ny + nz * nz)
        if nl > 1e-3 then
          local hw = d.W * 0.5
          for _, ty in ipairs(d.tyres or {}) do hw = max(hw, abs(ty.o) + ty.w * 0.5) end
          rwh.n = rwh.n + 1
          local q = rwh[rwh.n] or {}
          rwh[rwh.n] = q
          q[1], q[2], q[3], q[4] = p.x + (a.x + b.x) * 0.5, p.y + (a.y + b.y) * 0.5, p.z + (a.z + b.z) * 0.5, d.R
          q[5], q[6], q[7], q[8] = nx / nl, ny / nl, nz / nl, hw
        end
      end
    end
  end
end

local function roadFrame()
  if not roadOn then return end
  local st, cp, lt = find(FX_RSTAMP), find(FX_RCOPY), find(FX_RLIT)
  if not (st and cp and lt) then roadOn = false; return end
  readCam()
  local m = rc.recentreMargin or 48
  if not rwin.set or camX < rwin.x0 + m or camY < rwin.y0 + m or camX > rwin.x0 + rwin.span - m
      or camY > rwin.y0 + rwin.span - m then
    roadRecentre(camX, camY, camZ - 3)
  end
  local W, L = rwin.size, rwin.layers
  local tex = rwin.span / W
  -- paint pass: clear, queued quads and / or a window move, or nothing
  beginConsts(FX_RSTAMP)
  setConst(FX_RSTAMP, 'dnTex', tex, 0, 0, 0)
  local sh = rshift
  rshift = nil
  setConst(FX_RSTAMP, 'dnShift', sh and sh[1] or 0, sh and sh[2] or 0, sh and sh[3] or 0, L)
  -- a texel takes a quad within this distance of its centre: the texel's far corner
  local margin = max(rc.margin or 0, tex * 0.75)
  local n
  if rclear > 0 then
    rclear = rclear - 1
    setConst(FX_RSTAMP, 'dnCtl', 0, 1, margin, W)
    n = -1
  else
    n = min(min(rc.quadsPerFrame or MAX_QUADS, MAX_QUADS), rqt - rqh + 1)
    local x0, y0, bz = rwin.x0, rwin.y0, rwin.z
    for i = 0, n - 1 do
      local q = rquads[rq[rqh + i]]
      local fv = floor(q[9])
      setConst(FX_RSTAMP, 'dnQa' .. i, q[1] - x0, q[2] - y0, q[3] - x0, q[4] - y0)
      setConst(FX_RSTAMP, 'dnQb' .. i, q[5] - x0, q[6] - y0, q[7] - x0, q[8] - y0)
      setConst(FX_RSTAMP, 'dnQc' .. i, q[9] - fv, q[10] - fv, q[11] - bz, q[12] - bz)
      setConst(FX_RSTAMP, 'dnQd' .. i, q[13], q[14], q[15], q[20])
    end
    rqh = rqh + n
    if rqh > rqt then rqh, rqt = 1, 0 end
    setConst(FX_RSTAMP, 'dnCtl', n, 0, margin, W)
    rstats.painted = rstats.painted + n
  end
  local want = n ~= 0 or sh ~= nil
  if want ~= rstampOn then setSkip(st, not want); setSkip(cp, not want); rstampOn = want end

  local dbg = rc.debug or 0
  for key, mt in ipairs(rkeys) do
    for _, rl in ipairs({ false, true }) do
      local name = drawName(key, rl)
      local fx = rfx[name]
      local on = fx ~= nil and rpresent[key] == true and (not rc.debugMat or rc.debugMat == mt.name)
      if fx and on ~= rdrawOn[name] then setSkip(fx, not on); rdrawOn[name] = on end
      if on then
        beginConsts(name)
        setConst(name, 'dnWin', rwin.x0, rwin.y0, rwin.span, W)
        setConst(name, 'dnZ', rwin.z, rc.zAbove or 0.12, rc.zBelow or 1.5, L)
        setConst(name, 'dnPass', key, mt.opa ~= '' and 1 or 0, mt.nrm ~= '' and (rc.normalStrength or 1) * mt.nstr or 0, dbg)
        local tn = dbg == 3 and rc.debugAlbedo or mt.tint
        setConst(name, 'dnTint', tn[1], tn[2], tn[3], mt.tint[4])
        setConst(name, 'dnMat', mt.met, mt.rough, rc.relief or 1, rc.alphaGain or 1)
        setConst(name, 'dnLook', rc.minNormalZ or 0.5, rc.edgeFade or 12, rl and 1 or 0, (mt.ao ~= '' and rc.materialAO ~= false) and 1 or 0)
      end
    end
  end
end

-- the light pass: on while road keys are in the window or the overlay draws
local function litFrame(any)
  local lt = find(FX_RLIT)
  if not lt then return end
  if any ~= rlitOn then setSkip(lt, not any); rlitOn = any end
  if any then
    roadVehicles()
    beginConsts(FX_RLIT)
    setConst(FX_RLIT, 'dnVehN', 0, rc.ao ~= false and 1 or 0, rwh.n, 0)
    for k = 1, rwh.n do
      local q = rwh[k]
      setConst(FX_RLIT, 'dnWh' .. (k - 1), q[1], q[2], q[3], q[4])
      setConst(FX_RLIT, 'dnWa' .. (k - 1), q[5], q[6], q[7], q[8])
    end
  end
end

function M.roadStats()
  local s = {}
  for k, v in pairs(rstats) do s[k] = v end
  s.on, s.pending = roadOn, rqt - rqh + 1
  s.window = { rwin.x0, rwin.y0, rwin.span, rwin.size, rwin.layers }
  local ks = {}
  for key, m in ipairs(rkeys) do ks[key] = sfmt('%s@%s%s', m.name, tostring(m.prio), rpresent[key] and '*' or '') end
  s.keys = ks
  return s
end

-- live switch of the road shader (roads.mode 'shader' on / off, P.roadsHidden changed)
function M.restartRoads()
  killRoadEffects()
  if not P then return false end
  local ok, err = pcall(startRoads)
  if not ok then log('E', 'deepnode', 'road shader failed: ' .. tostring(err)) end
  if active then pcall(makeLit) end
  return roadOn
end

function M.start(main)
  ctx = main
  P = main.private
  oc = main.cfg.overlay or {}
  active = false
  if not (createObject and scenetree) then return false end
  if not oc.enabled then
    -- the road shader runs without the tread prints
    local okR, errR = pcall(startRoads)
    if not okR then log('E', 'deepnode', 'road shader failed: ' .. tostring(errR)) end
    return false
  end
  makeEffects()
  -- prints painted in the first frames after the effects are created were lost: warm up
  -- with clear passes (queued prints wait)
  clearFrames = 10
  if readCam() then recentre(camX, camY, camZ - 3) end
  queue, qHead, qTail = {}, 1, 0
  arcAt, arcCount, tailAt = {}, 0, {}
  shift = nil
  clr, clrN = {}, 0
  for k in pairs(stats) do stats[k] = 0 end
  sun.t = -1
  surfaceKindOf, dryOf = {}, {}
  lastWet, lastDryPass = -1e9, -1e9
  -- no grass / dirt tracks on decal roads laid over such terrain
  if oc.tracks and oc.tracks.enabled and P.buildRoadMask then
    local okR, nr, ms = pcall(P.buildRoadMask)
    if okR then log('I', 'deepnode', sfmt('overlay road mask: %d roads, %.0f ms', nr or 0, ms or 0)) end
  end
  P.overlayStamp = stampSoft
  P.overlayClear = clearRect
  poolQ, pqHead, pqTail, poolDirty, poolBudget = {}, 1, 0, {}, 0
  prePainted, preTodo, preTodoN, preScan = {}, {}, 0, true
  for k in pairs(poolStats) do poolStats[k] = 0 end
  P.poolDirty = ((oc.puddleMode or 'fill') == 'fill' and (oc.puddles or 0) > 0) and poolDirty or nil
  active = true
  local okR, errR = pcall(startRoads)
  if not okR then log('E', 'deepnode', 'road shader failed: ' .. tostring(errR)) end
  -- the prints read the engine's light pack too, with or without roads
  local okL, errL = pcall(makeLit)
  if not okL then log('E', 'deepnode', 'light pack failed: ' .. tostring(errL)) end
  log('I', 'deepnode', sfmt('rut overlay on: %d^2 map over %d m', floor(oc.mapSize), floor(oc.span)))
  return true
end

function M.stop()
  if P then P.overlayStamp, P.overlayClear, P.poolDirty = nil, nil, nil end
  active = false
  killRoadEffects()
  for _, n in ipairs({ FX_STAMP, FX_COPY, FX_OVER, FX_TYRE, SB_STAMP, SB_OVER, SB_OVER .. 'W' }) do kill(n) end
  for _, n in ipairs(shaderNames) do
    kill(n)
  end
  for _, fx in ipairs({ FX_STAMP, FX_OVER, FX_TYRE }) do rawset(_G, fx .. 'Callbacks', nil) end
  vals = { [FX_STAMP] = {}, [FX_OVER] = {}, [FX_TYRE] = {} }
  win.set = false
  local wm = extensions and extensions.deepnode_wheelMud
  if wm and wm.eachWheel then wm.eachWheel(function(_, W) W.ssFrame, W.ovCarry, W.ssDraw = nil, nil, nil end) end
end

-- recompile the overlay and tyre shaders after an edit (prints in the map stay; new ShaderData
-- objects named by revision, see makeShader). The map passes are left alone.
function M.reloadShaders()
  if not active then return false end
  for _, e in ipairs({ { FX_OVER, SH_OVER, OVER_PATH, 3 }, { FX_TYRE, SH_TYRE, TYRE_PATH, 4 } }) do
    local name = e[2] .. '_' .. sourceRev(e[3])
    makeShader(name, e[3])
    shaderNames[e[4]] = name
    local fx = find(e[1])
    if fx then
      fx:setField('shader', 0, name)
      if fx.reload then fx:reload() end
    end
  end
  if roadOn then M.restartRoads() end
  return true
end

function M.isActive() return active end
function M.stats()
  return { queued = stats.queued, painted = stats.painted, dropped = stats.dropped, recentres = stats.recentres,
    carried = stats.carried, tyres = stats.tyres, splats = stats.splats or 0, merged = stats.merged or 0,
    tracks = stats.tracks or 0, wetTracks = stats.wetTracks or 0,
    pending = qTail - qHead + 1,
    pools = { tiles = poolStats.tiles, pools = poolStats.pools, rects = poolStats.rects, waiting = pqTail - pqHead + 1,
      ms = poolStats.ms, maxMs = poolStats.maxMs },
    window = { win.x0, win.y0, win.span, win.z } }
end

local function kindConsts(name, K)
  setConst(FX_OVER, name, K.darken, K.saturate, K.wet, K.bermCrumbs)
end

-- per frame, from deepnode_main after wheelMud read the wheel frames
function M.frame()
  if not active then roadFrame(); litFrame(roadOn and next(rpresent) ~= nil); return end
  local st, ov, ty = find(FX_STAMP), find(FX_OVER), find(FX_TYRE)
  if not (st and ov and ty) then active = false; return end
  stats.frames = stats.frames + 1
  if readCam() then
    local m = oc.recentreMargin
    local x, y = camX, camY
    if not win.set or x < win.x0 + m or y < win.y0 + m or x > win.x0 + win.span - m or y > win.y0 + win.span - m then
      recentre(x, y, camZ - 3)
    end
  end

  poolFrame(1 / 60)
  preFeed()

  -- wheels: carried prints (queued before this frame's paint) and tyre pass candidates
  local wm = extensions and extensions.deepnode_wheelMud
  if wm and wm.eachWheel then
    wheelNow = wm.time()
    wm.eachWheel(onWheel)
  end

  -- paint pass: clear, queued prints and/or a window move, or nothing
  beginConsts(FX_STAMP)
  setConst(FX_STAMP, 'dnWin', win.x0, win.y0, win.span, win.z)
  if shift then
    -- the old window's corner: texels outside it are cleared
    local tex = win.span / oc.mapSize
    setConst(FX_STAMP, 'dnShift', win.x0 - shift[1] * tex, win.y0 - shift[2] * tex, shift[3], min(4, clrN))
  else
    setConst(FX_STAMP, 'dnShift', 0, 0, 0, min(4, clrN))
  end
  local moved = shift ~= nil
  shift = nil
  -- erase rects, 4 per frame
  local nc = min(4, clrN)
  for i = 0, nc - 1 do
    local b = i * 4
    setConst(FX_STAMP, 'dnClr' .. i, clr[b + 1], clr[b + 2], clr[b + 3], clr[b + 4])
  end
  if nc > 0 then
    for k = 1, (clrN - nc) * 4 do clr[k] = clr[k + nc * 4] end
    clrN = clrN - nc
  end
  local n = 0
  local bx0, by0, bx1, by1 = 1e9, 1e9, -1e9, -1e9
  if clearFrames > 0 then
    clearFrames = clearFrames - 1
    setConst(FX_STAMP, 'dnCtl', 0, 1, oc.edge, oc.phasePerMetre)
    n = -1
  else
    local slots = min(oc.segmentsPerFrame, MAX_SEG)
    n = min(slots, qTail - qHead + 1)
    for i = 0, n - 1 do
      local e = queue[qHead + i]
      setConst(FX_STAMP, 'dnA' .. i, e[1], e[2], e[3], e[4])
      setConst(FX_STAMP, 'dnB' .. i, e[5], e[6], e[7], e[8])
      setConst(FX_STAMP, 'dnC' .. i, e[9], e[10], e[11], 0)
      local r = e[5] * max(e[11], 1)
      bx0, by0 = min(bx0, e[1] - r, e[3] - r), min(by0, e[2] - r, e[4] - r)
      bx1, by1 = max(bx1, e[1] + r, e[3] + r), max(by1, e[2] + r, e[4] + r)
    end
    qHead = qHead + n
    if qHead > qTail then qHead, qTail = 1, 0 end
    -- water rects in the slots the prints left free (after them: a print over a pool wins)
    local nw = min(slots - n, pqTail - pqHead + 1)
    for i = 0, nw - 1 do
      local e = poolQ[pqHead + i]
      setConst(FX_STAMP, 'dnA' .. (n + i), e[1], e[2], e[3], e[4])
      setConst(FX_STAMP, 'dnB' .. (n + i), 0, e[5] - win.z, 0, 0)
      setConst(FX_STAMP, 'dnC' .. (n + i), e[6], 1, 1, 0)
      bx0, by0, bx1, by1 = min(bx0, e[1]), min(by0, e[2]), max(bx1, e[3]), max(by1, e[4])
    end
    pqHead = pqHead + nw
    if pqHead > pqTail then pqHead, pqTail = 1, 0 end
    n = n + nw
    setConst(FX_STAMP, 'dnCtl', n, 0, oc.edge, oc.phasePerMetre)
    stats.painted = stats.painted + n
    if n > 0 then anyPrint = true end
  end
  -- drying: a paint pass now and then while wet tracks may be left (erases dried texels)
  local dryPass = false
  if wheelNow - lastWet < oc.wetTracks.dryTime + 10 and wheelNow - lastDryPass > 3 then
    dryPass, lastDryPass = true, wheelNow
  end
  setConst(FX_STAMP, 'dnTime', wheelNow % 64, oc.wetTracks.dryTime, 0, 0)
  -- The stamp pass runs every frame, with an empty box when there is nothing to paint (every
  -- thread returns at once): a compute pass coming back from skip got a fresh, empty target
  -- (measured 2026-11-13). Texels outside the box keep their value untouched unless the whole
  -- map needs a visit.
  local m = 2 * win.span / oc.mapSize
  setConst(FX_STAMP, 'dnBox', bx0 - m, by0 - m, bx1 + m, by1 + m)
  setConst(FX_STAMP, 'dnMode', (moved or nc > 0 or dryPass) and 1 or 0, moved and 1 or 0, 0, 0)

  local dbg = oc.debug or 0
  updateSun(os.clock())
  roadFrame()
  local useSh = oc.useShadowMask and 1 or 0

  -- tyre pass: only while wet / coated wheels are in view
  local nt = (wm and wm.coatAlbedo) and sendTyres(wm) or 0
  local wantTyre = oc.tyres and nt > 0
  if wantTyre ~= tyreOn then setSkip(ty, not wantTyre); tyreOn = wantTyre end
  if wantTyre then
    setConst(FX_TYRE, 'dnSun', sun.x, sun.y, sun.z, oc.ambient)
    setConst(FX_TYRE, 'dnTy', nt, oc.tyreWetDarken, oc.tyreHighlight, dbg == 5 and 1 or dbg == 10 and 2 or dbg == 11 and 3 or 0)
    setConst(FX_TYRE, 'dnTyOpt', useSh, oc.tyreAlbedo, oc.tyreCoat and 1 or 0, oc.tyreCoatLump)
    setConst(FX_TYRE, 'dnLit', (oc.engineLight ~= false and find(FX_RLIT)) and 1 or 0, 0, 0, 0)
    setConst(FX_TYRE, 'dnTyCoat', (ctx.cfg.clods.coatMax or 3) / 127, oc.tyreMudWet, oc.tyreCoatDryLift,
      oc.tyreCoatCracks)
  end

  -- overlay pass: only while the map holds prints (or a debug view is on)
  local wantOver = anyPrint or (dbg > 0 and dbg ~= 5 and dbg ~= 10 and dbg ~= 11)
  if wantOver ~= overOn then setSkip(ov, not wantOver); overOn = wantOver end
  litFrame(wantOver or wantTyre or (roadOn and next(rpresent) ~= nil))
  if not wantOver then return end
  -- engine light pack for the relight (oc.engineLight false: the old estimates)
  setConst(FX_OVER, 'dnLit', (oc.engineLight ~= false and rlitOn) and 1 or 0, 0, 0, 0)
  setConst(FX_OVER, 'dnWin', win.x0, win.y0, win.span, win.z)
  setConst(FX_OVER, 'dnSun', sun.x, sun.y, sun.z, oc.ambient)
  setConst(FX_OVER, 'dnTread', oc.phasePerMetre, oc.streaks, oc.pressDepth, oc.lip)
  setConst(FX_OVER, 'dnLook', oc.strength, oc.fadeStart, oc.fadeLength, oc.highlight)
  setConst(FX_OVER, 'dnMask', oc.zTolerance, oc.minNormalZ, dbg, oc.mapSize)
  setConst(FX_OVER, 'dnOpt', useSh, oc.groundAlbedo, oc.grooveDark, oc.bermZTolerance)
  kindConsts('dnMud', oc.mud)
  kindConsts('dnSand', oc.sand)
  local c, d = oc.carry, oc.dust
  setConst(FX_OVER, 'dnCarry', c.color[1], c.color[2], c.color[3], c.opacity)
  setConst(FX_OVER, 'dnDust', d.color[1], d.color[2], d.color[3], d.opacity)
  local sp = oc.splats
  setConst(FX_OVER, 'dnCarryG', c.gain, d.gain, sp.gain, 0)
  setConst(FX_OVER, 'dnSplat', sp.color[1], sp.color[2], sp.color[3], sp.opacity)
  local tr = oc.tracks
  setConst(FX_OVER, 'dnPress', tr.grassDarken, tr.grassDesat, tr.dirtDarken, tr.relief)
  setConst(FX_OVER, 'dnTime', wheelNow % 64, oc.wetTracks.dryTime, oc.wetTracks.darken, oc.wetSheen or 0)
  local g = oc.grain
  setConst(FX_OVER, 'dnGrain', g.size, g.height, g.printDensity, g.churnSize)
  -- vehicle footprints near the camera (no puddles under them): bounding box from the vehicle
  local nv = 0
  if (oc.puddles or 0) > 0 then
    -- footprint boxes (getSpawnWorldOOBB) measured every 0.5 s and moved with the vehicle in
    -- between (per-frame boxes of 8 trucks cost ~0.5 ms of Lua a frame)
    local now = os.clock()
    local dirs = {}
    for i = 0, be:getObjectCount() - 1 do
      local veh = be:getObject(i)
      local p = veh and veh:getPosition()
      if nv < 8 and p and (p.x - camX) ^ 2 + (p.y - camY) ^ 2 < 3600 then
        local id = veh:getId()
        local b = pbox[id]
        if not b or now - b[1] > 0.5 or now < b[1] then
          b = nil
          local bb = veh.getSpawnWorldOOBB and veh:getSpawnWorldOOBB()
          local d = veh:getDirectionVector()
          local dl = sqrt(d.x * d.x + d.y * d.y)
          if bb and bb.getCenter and bb.getPoint and dl > 0.1 then
            local c = bb:getCenter()
            local fx, fy = d.x / dl, d.y / dl
            local hl, hw = 0, 0
            for k = 0, 7 do
              local q = bb:getPoint(k)
              local rx, ry = q.x - c.x, q.y - c.y
              hl = max(hl, abs(rx * fx + ry * fy))
              hw = max(hw, abs(-rx * fy + ry * fx))
            end
            b = { now, p.x, p.y, c.x, c.y, hl, hw, fx, fy }
          end
          pbox[id] = b
        end
        if b then
          setConst(FX_OVER, 'dnVeh' .. nv, b[4] + p.x - b[2], b[5] + p.y - b[3], b[6], b[7])
          dirs[#dirs + 1] = b[8]
          dirs[#dirs + 1] = b[9]
          nv = nv + 1
        end
      end
    end
    for k = 0, 3 do
      setConst(FX_OVER, 'dnVehD' .. k, dirs[k * 4 + 1] or 1, dirs[k * 4 + 2] or 0, dirs[k * 4 + 3] or 1, dirs[k * 4 + 4] or 0)
    end
  end
  setConst(FX_OVER, 'dnVehN', nv, 0, 0, 0)
  setConst(FX_OVER, 'dnKindX', oc.sand.relief or 1, oc.sand.crumbHeight or 1, oc.mud.crumbLift or 0.12,
    oc.sand.crumbLift or 0.12)
  setConst(FX_OVER, 'dnWater', oc.puddles or 0, oc.puddleDepth or 0.1, oc.puddleMurk or 0.7, oc.maxDepth or 1.2)
  local tr2 = oc.trench or {}
  setConst(FX_OVER, 'dnTrench', tr2.start or 0.08, tr2.range or 0.12, tr2.wet or 0, tr2.darken or 0)
  local ed = oc.shade or {}
  setConst(FX_OVER, 'dnEdge', ed.rim or 0, ed.floor or 0, ed.floorDepth or 0.4, ed.bermLift or 0)
  setConst(FX_OVER, 'dnPool', (oc.puddleMode or 'fill') == 'fill' and 1 or 0, oc.parallax or 0,
    oc.parallaxDepth or 1, 0)
end

-- test hook: paint a print without a vehicle (world xy path, ground z, width, kind 0..3)
function M.testPrint(x0, y0, x1, y1, z, width, kind)
  stamp(x0, y0, z + 0.4, x1, y1, z + 0.4, 0, 1, 0.4, { { o = 0, w = width or 0.3 } }, kind or 0, 1,
    (kind or 0) >= 2 and 1 or 1.6)
end

M.onExtensionLoaded = function() end
return M
