-- DeepNode GPU ruts (tiles.gpu, on by default): the tiles being dug are drawn by one flat grid
-- mesh per tile whose vertices the graphics card moves, instead of a mesh upload (createMesh)
-- per visible change. Lua sends only the changed heights, as shader constants:
--   #deepnode_gpuMap   height atlas (gpuMapC.cs.hlsl, compute pass before the lights)
--   sun light pass     our copy of the stock one (gpuSunP.hlsl): puts the atlas into the unused
--                      alpha of the first light buffer, the only way into a material's vertex
--                      shader on BeamNG 0.41 (docs/ENGINE_FINDINGS.md)
--   own shader slot    gpuSlot.hlsl draws the displaced grid into the G-buffer
--   post effects       gpuPreP / gpuMatP / gpuLitP texture it with the terrain's own maps
-- A tile that falls quiet goes back to a normal mesh (main.demote). Not possible (slot taken by
-- another mod, no D3D12, a shader that fails to compile, no sun light): start() returns false or
-- M.lost is set and every tile takes the createMesh path.
local M = {}

local floor, min, max, abs = math.floor, math.min, math.max, math.abs
local sfmt = string.format
local logTag = 'deepnode_gpuTiles'

local MAX_SLOTS, MAX_BLOCKS, MAGIC = 96, 128, 1365
local DIR = 'shaders/common/postFx/deepnode/'
local SLOT = 'ParallaxInteriorShaderData' -- the engine's name for a free material shader slot
local STOCK_SUN = 'AL_VectorLightMaterial'
local MAT, FX = 'deepnode_gpuMat', 'deepnode_gpu'
local BASE_DROP = 3   -- m the tile base lies under its lowest rest height
local MAX_MM = 8191   -- tallest height above the base (13 bits, gpuCommon.h.hlsl)

local main = nil
local st = nil        -- running state, nil = off
M.slotPath = DIR .. 'gpuSlot.hlsl' -- tests put another file here

local function find(n) return scenetree and scenetree.findObject(n) or nil end
local function kill(n) local o = find(n); if o then o:delete() end end
local made = {}       -- shaders, state blocks and the sampler of ours, for M.stop

function M.isOn() return st ~= nil end
function M.stats() return st and st.stats or nil end
-- a tile still hidden until its first heights are sent
function M.waiting()
  for _, s in ipairs(st and st.slots or {}) do if s.t and not s.shown then return true end end
  return false
end
-- heights not sent to the card yet
function M.isBusy() return st ~= nil and (st.head <= #st.queue or M.waiting()) end

-------------------------------------------------------------------------------
-- engine objects
-------------------------------------------------------------------------------
local function stat(path)
  local s = FS and FS.stat and FS:stat('/' .. path)
  return s and floor(((tonumber(s.modtime) or 0) + (tonumber(s.filesize) or 0)) % 1000000) or 0
end
-- Goes into the shader's defines: the engine keeps compiled shaders on disk
-- (temp/shaders/shaders.d3d12.db) by path + defines and does not look at the source again.
local function rev(path) return (stat(path) + stat(DIR .. 'gpuCommon.h.hlsl')) % 1000000 end

-- a new object per source revision, as in overlay.lua (the engine keeps compiled shaders)
local function shader(file, compute)
  local name = sfmt('%s_%s_%d', FX, file:match('^%w+'), rev(DIR .. file))
  local s = find(name)
  made[name] = true
  if s then return name end
  s = createObject('ShaderData')
  if compute then s.DXComputShaderName = DIR .. file
  else
    s.DXVertexShaderFile = file == 'gpuSunP.hlsl' and 'shaders/common/lighting/advanced/farFrustumQuadV.hlsl' or DIR .. file
    s.DXPixelShaderFile = DIR .. file
  end
  s.pixVersion = 5.0
  s:setField('defines', 0, 'DN_REV=' .. name:match('%d+$'))
  s.canSave = false
  s:registerObject(name)
  return name
end

local function samplerAniso()
  local n = FX .. 'Aniso'
  made[n] = true
  if find(n) then return n end
  local s = createObject('GFXSamplerStateData')
  s:setField('textureColorOp', 0, 'GFXTOPModulate')
  for _, a in ipairs({ 'U', 'V', 'W' }) do s:setField('addressMode' .. a, 0, 'GFXTextureAddressWrap') end
  s:setField('magFilter', 0, 'GFXTextureFilterLinear')
  s:setField('minFilter', 0, 'GFXTextureFilterAnisotropic')
  s:setField('mipFilter', 0, 'GFXTextureFilterLinear')
  s:setField('maxAnisotropy', 0, '8')
  s.canSave = false
  s:registerObject(n)
  return n
end

-- plain copy, or adding (gpuAddP.hlsl); samplers: slot 0 point, the rest `smp`
local function block(name, add, smp)
  name = FX .. 'SB' .. name
  made[name] = true
  if find(name) then return name end
  local b = createObject('GFXStateBlockData')
  local parent = find('PFX_DefaultStateBlock')
  if parent and b.inheritParentFields then b:inheritParentFields(parent) end
  b.zDefined, b.zEnable, b.zWriteEnable, b.samplersDefined = true, false, false, true
  for i = 0, 5 do b:setField('samplerStates', i, i > 0 and smp or 'SamplerClampPoint') end
  b.blendDefined = true
  b.blendEnable = add and true or false
  b:setField('blendSrc', 0, add and 'GFXBlendDestAlpha' or 'GFXBlendOne') -- gpuAddP.hlsl
  b:setField('blendDest', 0, add and 'GFXBlendOne' or 'GFXBlendZero')
  if add then
    for f, v in pairs({ Defined = '1', Enable = '1', Src = 'GFXBlendOne', Dest = 'GFXBlendZero' }) do b:setField('separateAlphaBlend' .. f, 0, v) end
  end
  b.canSave = false
  b:registerObject(name)
  return name
end

local function effect(name, fields, textures, consts)
  name = FX .. name
  kill(name)
  local fx = createObject('PostEffect')
  fx.allowReflectPass = false
  for _, f in ipairs(fields) do fx:setField(f[1], 0, f[2]) end
  for i = 1, #textures do fx:setField('texture', i - 1, textures[i] or '') end
  fx.isEnabled = false
  fx.canSave = false
  rawset(_G, name .. 'Callbacks', { setShaderConsts = consts or function() end, onEnabled = function() return true end })
  fx:registerObject(name)
  st.effects[#st.effects + 1] = name
  return fx
end

local function f4(t) return sfmt('%.9g %.9g %.9g %.9g', t[1] or 0, t[2] or 0, t[3] or 0, t[4] or 0) end

-- The map passes (gpuMatP.hlsl): per kind of map one pass for as many layers as share four
-- textures, more go into passes before it, each going on from the one before (prevTex). For all
-- soft layers from the start: textures loaded at the first wheel contact left the tile black.
local KINDS = { { 'N', 1, 'normal', 'Nrm0' }, { 'R', 2, 'rough', 'Nrm' }, { 'C', 0, 'color', 'Alb' }, { 'A', 3, 'ao', 'AO' } }
local function buildPasses()
  local prev
  for kind, q in ipairs(KINDS) do
    if q[1] ~= 'R' then prev = nil end -- roughness goes beside the normals
    local groups = {}
    for k, layer in ipairs(st.layers) do
      local L = layer.map
      local c, g = L[q[3]], nil
      for _, e in ipairs(groups) do
        local new = 0
        for i = 1, 3 do if c.tex[i] ~= '' and not e.slot[c.tex[i]] then new = new + 1 end end
        if #e.tex + new <= 4 and #e.K < 4 then g = e; break end
      end
      if not g then g = { tex = {}, slot = {}, K = {} }; groups[#groups + 1] = g end
      local K = { k }
      for i = 1, 3 do
        local t = c.tex[i]
        if t ~= '' and not g.slot[t] then g.tex[#g.tex + 1] = t; g.slot[t] = #g.tex - 1 end
        K[i + 1] = t ~= '' and g.slot[t] or -1
      end
      local n = #g.K
      g.K[n + 1] = { ['$dnK' .. n] = f4(K), ['$dnSize' .. n] = f4({ max(c.size[1], 1e-3), max(c.size[2], 1e-3), max(c.size[3], 1e-3), c.def }),
        ['$dnStr' .. n] = f4(c.str), ['$dnMd' .. n] = f4(L.macroDist), ['$dnDd' .. n] = f4(L.detailDist), ['$dnAtt' .. n] = f4(L.att),
        ['$dnTint' .. n] = f4({ L.tint[1], L.tint[2], L.tint[3], c.srgb and 1 or 0 }) }
    end
    for i = #groups, 1, -1 do
      local g = groups[i]
      local vals = { ['$dnTer'] = f4({ st.org[1], st.org[2], 1 / st.sq, q[2] }), ['$dnOpt'] = f4({ #g.K, prev and 1 or 0 }) }
      for _, K in ipairs(g.K) do for n, v in pairs(K) do vals[n] = v end end
      local name, target = 'M' .. q[1] .. i, '#' .. FX .. (i == 1 and q[4] or q[4] .. '_' .. i)
      local tex = { '#deepnode_gpuPre', g.tex[1] or '', g.tex[2] or '', g.tex[3] or '', g.tex[4] or '', prev or '' }
      effect(name, {
        { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'AL_LightBinMgr' }, { 'renderPriority', sfmt('%.1f', 80 - kind * 10 + i * 0.1) },
        { 'shader', shader('gpuMatP.hlsl') }, { 'stateBlock', block('Mat', false, samplerAniso()) },
        { 'target', target }, { 'targetScale', '1 1' }, { 'targetFormat', 'GFXFormatR16G16B16A16F' }, { 'targetClear', 'PFXTargetClear_None' } },
        tex, function()
          local f = find(FX .. name)
          for n, v in pairs(vals) do f:setShaderConst(n, v) end
        end)
      prev = target
    end
  end
end

-- the stock sun light material steps aside for ours: the engine looks it up by name when the
-- light manager starts
local function swapSun()
  local stock = find(STOCK_SUN)
  if not stock or find(STOCK_SUN .. '_dnStock') then return false end
  local m = createObject('CustomMaterial')
  m:setField('shader', 0, shader('gpuSunP.hlsl'))
  -- the stock state, but the sky carries heights too: no stencil test, so the engine's two sun
  -- draws (one per stencil group, the same light) cover every pixel; MAX keeps one of them
  local sb = FX .. 'SBSun'
  made[sb] = true
  if not find(sb) then
    local b = createObject('GFXStateBlockData')
    b:inheritParentFields(find('AL_VectorLightState'))
    b.stencilEnable = false
    b:setField('blendOp', 0, 'GFXBlendOpMax')
    b.canSave = false
    b:registerObject(sb)
  end
  m:setField('stateBlock', 0, sb)
  for _, s in ipairs({ { 'prePassBuffer', '#prepass[RT0]' }, { 'prePassDepthBuffer', '#prepass[Depth]' }, { 'ShadowMap', '$dynamiclight' },
    { 'ssaoMask', '#ssaoMask' }, { 'sssMask', '#sssMask' }, { 'prePassBuffer1', '#prepass[RT1]' }, { 'prePassBuffer2', '#prepass[RT2]' },
    { 'prePassBuffer3', '#prepass[RT3]' }, { 'cloudTransmittanceCookie', '#cloudTransmittanceCookie' }, { 'prePassBuffer4', '#prepass[RT4]' },
    { 'prePassBuffer5', '#prepass[RT5]' }, { 'sunShadowMask', '#sunShadowMask' },
    { 'dnMap', '#deepnode_gpuMap' }, { 'dnPre', '#deepnode_gpuPre' }, { 'dnNrm', '#deepnode_gpuNrm' } }) do
    m:setField('sampler', s[1], s[2])
  end
  m:setField('target', 0, 'lightinfo')
  m.pixVersion = 5.0
  m.canSave = false
  stock:setName(STOCK_SUN .. '_dnStock')
  m:registerObject(STOCK_SUN)
  st.sunId = m:getID()
  resetLightManager()
  return true
end

local function restoreSun()
  local stock = find(STOCK_SUN .. '_dnStock')
  if not stock then return end
  local ours = find(STOCK_SUN)
  if ours then ours:delete() end
  stock:setName(STOCK_SUN)
  resetLightManager()
end

-------------------------------------------------------------------------------
-- slots: one grid object each
-------------------------------------------------------------------------------
local function gridMesh(slot)
  local N, W, cps, cell = st.N, st.W, st.cps, st.cell
  local v, uv, f = {}, {}, {}
  for j = 0, N - 1 do
    for i = 0, N - 1 do
      local a, b = i + 32 * j + 1024 * W, 4 * slot + 512 * (floor(j / cps) * st.ts + floor(i / cps))
      local n = #v
      for k = 0, 3 do
        v[n + k + 1] = { x = (i + k % 2) * cell, y = (j + floor(k / 2)) * cell, z = 0 }
        uv[n + k + 1] = { u = a, v = b + k }
      end
      -- triangles a c d / a d b, the same diagonal as tileMesh.emitTileCells
      for _, k in ipairs({ 0, 2, 3, 0, 3, 1 }) do f[#f + 1] = { v = n + k, n = 0, u = n + k } end
    end
  end
  -- never drawn: the box the engine culls by
  local n = #v
  v[n + 1], v[n + 2], v[n + 3] = { x = 0, y = 0, z = 0 }, { x = N * cell, y = N * cell, z = 12 }, { x = 0, y = 0, z = 12 }
  for k = 1, 3 do uv[n + k] = { u = -1, v = 0 }; f[#f + 1] = { v = n + k - 1, n = 0, u = n + k - 1 } end
  return { { { verts = v, uvs = uv, normals = { { x = 0, y = 0, z = 1 } }, faces = f, material = MAT } } }
end

local function newSlot(i)
  local o = createObject('ProceduralMesh')
  o.canSave = false
  o:registerObject('') -- unnamed, like the mesh pool's
  local g = main.tileGroup()
  if g then g:addObject(o.obj or o) end
  o:createMesh(gridMesh(i))
  o:setHidden(true)
  local s = { i = i, o = o, v = {}, q = {}, dirty = {} }
  st.byObj[o:getID()] = s
  return s
end

-- the slot of one of our objects (t.obj, tileMesh.release), nil for a normal mesh
function M.slotOf(o)
  if not st or not o then return nil end
  return st.byObj[o:getID()]
end

function M.release(o)
  local s = M.slotOf(o)
  if not s then return false end
  o:setHidden(true)
  if s.old then main.deferRelease(s.old); s.old = nil end
  if s.t then
    s.t, s.shown = nil, nil
    st.free[#st.free + 1] = s
    st.used = st.used - 1
  end
  return true
end

-------------------------------------------------------------------------------
-- height updates
-------------------------------------------------------------------------------
local function mark(s, id)
  if s.dirty[id] then return end
  s.dirty[id] = true
  st.queue[#st.queue + 1] = { s, id }
end

-- tile t can be drawn by the GPU: being dug, a grid like the shared one, a slot free
function M.wants(t)
  if not st or M.lost or not t.rutted or t.gpuNo then return false end
  if M.keep and M.slotOf(t.obj) then return true end -- look tests: frozen tiles stay
  if t.state ~= 'active' then return false end
  if M.slotOf(t.obj) then return true end
  return t.N == st.N and t.cps == st.cps and #st.free > 0
end

local ids = {}
-- two 15 bit values in one float: sign, exponent 64..127 and mantissa carry the 30 bits
local SCALE = {}
for r = 0, 127 do SCALE[r] = (r >= 64 and -1 or 1) * 2 ^ (r % 64 - 86) end
local function pack(a, b)
  local u = a * 32768 + b
  local m = u % 8388608
  return (8388608 + m) * SCALE[(u - m) / 8388608]
end
M.pack = pack

-- Heights of t (tileMesh.tileHeights, the same as its mesh would have) into its slot; only
-- changed 4 x 4 blocks go to the graphics card. False: use the normal mesh.
function M.present(t, rule)
  local s = M.slotOf(t.obj)
  local W, N = st.W, st.N
  local z, soft, rut, track = main.tileHeights(t, rule), t.soft, t.rut, t.track
  local fresh = not s
  if fresh then
    local lo, hi = 1e9, -1e9
    for k = 0, W * W - 1 do local r = t.rest[k]; if r < lo then lo = r end; if r > hi then hi = r end end
    if (hi - lo + BASE_DROP + 1.5) * 1000 > MAX_MM then t.gpuNo = true; return false end
    s = table.remove(st.free)
    if not s then return false end
    st.used = st.used + 1
    if st.used > st.stats.peak then st.stats.peak = st.used end
    s.t, s.base, s.shown = t, lo - BASE_DROP, nil
    s.o:setPosition(vec3(t.x0, t.y0, s.base))
    s.v, s.j = {}, {}
    for q = 0, st.ts * st.ts - 1 do
      local k = st.layerOf[t.sqMat[q]] or 0
      s.q[q] = k
      if q % 16 == 0 then mark(s, 8192 + s.i * 4 + q / 16) end
    end
    s.old, t.obj = t.obj, s.o
  end
  local v, vj, base = s.v, s.j, s.base
  local flush = t.anyFlush and t.sqFlush or nil
  local cps, ts = st.cps, st.ts
  local jx0, jy0 = t.gx0 * cps, t.gy0 * cps
  local hash = main.hash01
  for j = 0, N do
    for i = 0, N do
      local k = j * W + i
      local h = floor((z[k] - base) * 1000 + 0.5)
      if h < 0 then h = 0 elseif h > MAX_MM then h = MAX_MM end
      local c = h * 2
      -- drawn cells as in tileMesh.emitTileCells: soft ground, and where the square lies flush
      -- with the terrain only cells a tyre touched
      if i < N and j < N and soft[j * N + i] ~= 0 then
        local draw = true
        if flush and flush[floor(j / cps) * ts + floor(i / cps)] ~= 0 then
          draw = not (rut[k] == 128 and rut[k + 1] == 128 and rut[k + W] == 128 and rut[k + W + 1] == 128
            and track[k] == 0 and track[k + 1] == 0 and track[k + W] == 0 and track[k + W + 1] == 0)
        end
        if draw then c = c + 1 end
      end
      local id = s.i * 64 + floor(j / 4) * 8 + floor(i / 4)
      if v[k] ~= c then v[k] = c; mark(s, id) end
      local tr, xy = track[k], 119 -- 119: no offset (7 + 16 x 7)
      if tr > 0 then
        xy = 7 + floor((hash(jx0 + i, jy0 + j, 11) * 2 - 1) * 7 * tr / 255 + 0.5)
          + 16 * (7 + floor((hash(jx0 + i, jy0 + j, 13) * 2 - 1) * 7 * tr / 255 + 0.5))
      end
      if vj[k] ~= xy then vj[k] = xy; mark(s, 16384 + id) end
    end
  end
  if fresh then s.need = st.stats.blocks + #st.queue - st.head + 1 end -- blocks sent once all of these are
  st.stats.builds = st.stats.builds + 1
  return true
end

-- constants of the atlas pass, once per drawn frame
local function pushBlocks()
  local fx = find(FX .. 'Map')
  if not fx or not st then return end
  local Q, W, ts2 = st.queue, st.W, st.ts * st.ts
  local n, head = 0, st.head
  if st.clear then
    fx:setShaderConst('$dnCtl', '0 1 0 0')
    st.clear = false
    return
  end
  while n < MAX_BLOCKS and head <= #Q do
    local s, id = Q[head][1], Q[head][2]
    Q[head] = false
    head = head + 1
    s.dirty[id] = nil
    local e = {}
    if id >= 8192 and id < 16384 then
      local q0 = (id - 8192 - s.i * 4) * 16
      for k = 0, 15 do e[k + 1] = q0 + k < ts2 and s.q[q0 + k] or 0 end
    else
      local v = id >= 16384 and s.j or s.v
      local b = id % 16384 - s.i * 64
      local bi, bj = (b % 8) * 4, floor(b / 8) * 4
      for y = 0, 3 do
        for x = 0, 3 do
          local i, j = bi + x, bj + y
          e[y * 4 + x + 1] = i < W and j < W and v[j * W + i] or 0
        end
      end
    end
    fx:setShaderConst(st.aName[n + 1], sfmt('%.9g %.9g %.9g %.9g', pack(e[1], e[2]), pack(e[3], e[4]), pack(e[5], e[6]), pack(e[7], e[8])))
    fx:setShaderConst(st.bName[n + 1], sfmt('%.9g %.9g %.9g %.9g', pack(e[9], e[10]), pack(e[11], e[12]), pack(e[13], e[14]), pack(e[15], e[16])))
    n = n + 1
    ids[n] = id
  end
  if head > #Q then st.queue = {}; st.head = 1 else st.head = head end
  for g = 0, floor((n - 1) / 4) do
    local a = g * 4
    fx:setShaderConst(st.iName[g + 1], sfmt('%d %d %d %d', ids[a + 1], a + 2 <= n and ids[a + 2] or -1, a + 3 <= n and ids[a + 3] or -1, a + 4 <= n and ids[a + 4] or -1))
  end
  fx:setShaderConst('$dnCtl', n .. ' 0 0 0')
  st.stats.blocks = st.stats.blocks + n
  st.frame = st.frame + 1
end

-- new text of beamng.log since the last call (rotated or not readable: '')
local function newLog()
  local f = io.open('beamng.log', 'r')
  if not f then return '' end
  local size, text = f:seek('end'), ''
  if st.logPos and size > st.logPos then
    f:seek('set', st.logPos)
    text = f:read(min(size - st.logPos, 1048576)) or ''
  end
  f:close()
  st.logPos = size
  return text
end

-- why the GPU path cannot go on (the engine only logs a failed compile), nil: all well
function M.failure(text)
  for path in text:gmatch("compile%(%) failed for '/?([^']+)'") do
    if path == M.slotPath or path:sub(1, #DIR + 3) == DIR .. 'gpu' then return path .. ' does not compile' end
  end
  local sun = find(STOCK_SUN)
  if not sun or sun:getID() ~= st.sunId then return 'the sun light material was replaced' end
end

-- once per update, after the tiles were rebuilt: a new tile shows up when its heights lie in
-- the light buffer (written by the frame before), then its old mesh goes. Its first full set of
-- heights counts: a tile under a spinning wheel has new ones to send every frame.
function M.update()
  if not st then return end
  local now = os.clock()
  if now >= st.nextCheck then
    st.nextCheck = now + 1
    M.lost = M.lost or M.failure(newLog())
    if M.lost then return end
  end
  for _, s in ipairs(st.slots) do
    if s.t and not s.shown and st.stats.blocks >= s.need then
      s.shown = true
      s.o:setHidden(false)
      if s.old then main.deferRelease(s.old); s.old = nil end
    end
  end
end

-------------------------------------------------------------------------------
-- start / stop
-------------------------------------------------------------------------------
-- c: tile grid { N, cps, ts, cell, sq, org, jitter, pixels, layers = { { e, gpuLayer }... } },
-- helpers: tileHeights, hash01, tileGroup, deferRelease. Returns true, or false + reason.
function M.start(c, helpers)
  M.stop(true)
  M.lost = nil
  main = helpers
  if Engine.Render.getAdapterType() ~= 'Direct3D12' then return false, 'needs Direct3D 12' end
  if find(SLOT) and not rawget(_G, 'deepnode_gpuSlotOurs') then return false, 'the material shader slot is used by another mod' end
  if not find(STOCK_SUN) then return false, 'no stock sun light material' end
  if c.N > 31 then return false, 'tile grid too fine' end
  if #c.layers == 0 or #c.layers > 12 then return false, 'no or too many ground layers' end
  local W = c.N + 1
  local S = min(MAX_SLOTS, floor((c.pixels * 0.5 - 32) / (64 + 4 * W * W)))
  if S < 8 then return false, 'render resolution too low' end
  st = { N = c.N, W = W, cps = c.cps, ts = c.ts, cell = c.cell, effects = {}, layers = c.layers, org = c.org, sq = c.sq, layerOf = {}, byObj = {}, slots = {}, free = {},
    used = 0, queue = {}, head = 1, frame = 0, nextCheck = 0, clear = true, S = S, aName = {}, bName = {}, iName = {},
    stats = { builds = 0, blocks = 0, peak = 0, slots = S } }
  newLog() -- from here on
  for i = 0, MAX_BLOCKS - 1 do st.aName[i + 1], st.bName[i + 1] = '$dnA' .. i, '$dnB' .. i end
  for i = 0, MAX_BLOCKS / 4 - 1 do st.iName[i + 1] = '$dnI' .. i end

  rawset(_G, 'deepnode_gpuSlotOurs', true)
  local ps = find(SLOT)
  if not ps then
    ps = createObject('ShaderData')
    ps.DXVertexShaderFile, ps.DXPixelShaderFile = M.slotPath, M.slotPath
    ps.pixVersion = 6
    ps:setField('defines', 0, 'BNG_HLSL_MODEL=6;DN_REV=' .. rev(M.slotPath))
    ps.canSave = false
    ps:registerObject(SLOT)
  end
  if not find(MAT) then
    local m = createObject('CustomMaterial')
    m:setField('shader', 0, SLOT)
    m:setField('castShadows', 0, '0') -- 1 crashes the game
    m:setField('doubleSided', 0, '1')
    m.canSave = false
    m:registerObject(MAT)
  end

  local h = { MAGIC, W, floor(c.cell * 5e3 + 0.5), c.ts, min(2047, floor((c.jitter or 0) / 7 * 1e5 + 0.5)), S }
  for i = 1, 32 do h[i] = h[i] or 0 end
  for k, L in ipairs(c.layers) do
    st.layerOf[L.e] = k - 1
    h[8 + k], h[20 + k] = floor(L.map.meanRough * 2047), floor(L.map.meanAO * 2047)
  end
  effect('Map', { { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'AL_LightBinMgr' }, { 'renderPriority', '90' },
    { 'shader', shader('gpuMapC.cs.hlsl', true) }, { 'stateBlock', 'PFX_DefaultStateBlock' }, { 'target', '#deepnode_gpuMap' },
    { 'targetSize', '256 409' }, { 'targetFormat', 'GFXFormatR32G32B32A32F' }, { 'targetClear', 'PFXTargetClear_None' } }, {},
    function()
      local fx = find(FX .. 'Map')
      for i = 0, 7 do fx:setShaderConst('$dnH' .. i, table.concat(h, ' ', i * 4 + 1, i * 4 + 4)) end
      pushBlocks()
    end)
  effect('Pre', { { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'AL_LightBinMgr' }, { 'renderPriority', '85' },
    { 'shader', shader('gpuPreP.hlsl') }, { 'stateBlock', block('Pt', false, 'SamplerClampPoint') }, { 'target', '#deepnode_gpuPre' },
    { 'targetScale', '1 1' }, { 'targetFormat', 'GFXFormatR32G32B32A32F' } }, { '#prepass[RT0]', '#prepass[Depth]' })
  buildPasses()
  effect('Lit', { { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'ReflectDepthBin' }, { 'renderPriority', '90' },
    { 'shader', shader('gpuLitP.hlsl') }, { 'stateBlock', block('Pt', false, 'SamplerClampPoint') }, { 'target', '#deepnode_gpuCol' },
    { 'targetScale', '1 1' }, { 'targetFormat', 'GFXFormatR16G16B16A16F' } },
    { '#deepnode_gpuPre', '#deepnode_gpuAlb', '#deepnode_gpuNrm', '#lightinfo', '#gtaoOutput', '#deepnode_gpuAO' },
    function() find(FX .. 'Lit'):setShaderConst('$dnDbg', (M.debug or 0) .. ' 0 0 0') end)
  -- before the mod's own road and rut look passes (overlay.lua, priorities <= 60)
  effect('Add', { { 'renderTime', 'PFXBeforeBin' }, { 'renderBin', 'ObjTranslucentBin' }, { 'renderPriority', '70' },
    { 'shader', shader('gpuAddP.hlsl') }, { 'stateBlock', block('Add', true, 'SamplerClampPoint') }, { 'target', '$backBuffer' } },
    { '#deepnode_gpuCol' })
  for _, n in ipairs(st.effects) do find(n):enable() end
  if not swapSun() then M.stop(true); return false, 'the sun light material could not be replaced' end
  for i = 0, S - 1 do st.slots[i + 1] = newSlot(i) end
  for i = S, 1, -1 do st.free[#st.free + 1] = st.slots[i] end
  log('I', logTag, sfmt('GPU ruts on: %d tiles, %d ground layers', S, #c.layers))
  return true
end

-- everything of ours goes, the stock sun material comes back (objectsAlive false: the level is
-- gone and took the meshes with it)
function M.stop(objectsAlive)
  if st then
    for _, n in ipairs(st.effects) do
      local fx = find(n)
      if fx then fx:disable(); fx:delete() end
      rawset(_G, n .. 'Callbacks', nil)
    end
    if objectsAlive then for _, s in ipairs(st.slots) do s.o:delete() end end
  end
  restoreSun()
  if rawget(_G, 'deepnode_gpuSlotOurs') then
    kill(MAT)
    kill(SLOT)
    rawset(_G, 'deepnode_gpuSlotOurs', nil)
  end
  for n in pairs(made) do kill(n) end
  made = {}
  st = nil
end

return M
