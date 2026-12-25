-- Offline test: GPU ruts (deepnode_gpuTiles) and their mesh hand-over to the pool (deepnode_tileMesh).
-- run: luajit tests/gpu_test.lua   (from the mod root; TILEMESH = another file to test)

local fails = 0
local function expect(cond, msg) if not cond then fails = fails + 1; print('FAIL ' .. msg) else print('ok   ' .. msg) end end

log = function() end
vec3 = function(x, y, z) return { x = x, y = y, z = z } end
MatrixF = function() return {} end
scenetree = {}
createObject = function() return { setPosition = function() end, registerObject = function() end, addObject = function() end } end
extensions = {}
local tm = dofile(os.getenv('TILEMESH') or 'lua/ge/extensions/deepnode/tileMesh.lua')

local freed = {}
local function mesh(name) return { name = name, setHidden = function(_, h) if h then freed[name] = (freed[name] or 0) + 1 end end, setTransform = function() end } end
-- a GPU tile given up before its heights arrived: releasing its object queues the mesh it replaced
local gpuObj, old = mesh('gpu'), mesh('old')
local waiting = false
extensions.deepnode_gpuTiles = {
  waiting = function() return waiting end,
  slotOf = function(o) return o == gpuObj or nil end,
  release = function(o)
    if o ~= gpuObj then return false end
    o:setHidden(true)
    tm.deferRelease(old)
    return true
  end }
for _, n in ipairs({ 'a', 'b' }) do tm.deferRelease(mesh(n)) end
tm.deferRelease(gpuObj)
for _, n in ipairs({ 'c', 'd' }) do tm.deferRelease(mesh(n)) end
local ok, err
for _ = 1, 12 do ok, err = pcall(tm.processDeferred); if not ok then break end end
expect(ok, 'a mesh queued while the queue is worked off leaves no hole ' .. tostring(err or ''))
local each = true
for _, n in ipairs({ 'a', 'b', 'c', 'd', 'gpu', 'old' }) do each = each and freed[n] == 1 end
expect(each, 'every queued mesh is hidden once')

-- the mesh under a new GPU tile stays on the screen until that tile is drawn
freed, waiting = {}, true
tm.deferRelease(mesh('g'))
for _ = 1, 8 do tm.processDeferred() end
expect(not freed.g, 'a replaced mesh stays while a GPU tile waits for its first heights')
waiting = false
tm.processDeferred()
expect(freed.g == 1, 'and goes once the tile is drawn')

-- GPU ruts switched off while a tile's object still waits in the queue: it is deleted, not touched again
freed = {}
tm.deferRelease(mesh('e')); tm.deferRelease(gpuObj); tm.deferRelease(mesh('f'))
tm.dropDeferred(function(o) return o == gpuObj or nil end)
gpuObj.setHidden = function() error('deleted object used') end
ok, err = true, nil
for _ = 1, 6 do if ok then ok, err = pcall(tm.processDeferred) end end
expect(ok and freed.e == 1 and freed.f == 1, 'objects deleted by a switch-off leave the queue ' .. tostring(err or ''))

-- heights: two 15 bit values per float, through the text a shader constant travels as, read back
-- as gpuMapC.cs.hlsl dnUnpack does
local gt = dofile('lua/ge/extensions/deepnode/gpuTiles.lua')
local bit, u = require('bit'), require('ffi').new('union { float f; uint32_t u; }')
local function unpack2(text)
  u.f = tonumber(text)
  local f = tonumber(u.u)
  local v = (f >= 2 ^ 31 and 1 or 0) * 2 ^ 29 + (math.floor(f / 2 ^ 23) % 256 - 64) * 2 ^ 23 + f % 2 ^ 23
  return math.floor(v / 32768), v % 32768
end
local bad = 0
local vals = { 0, 1, 255, 256, 1365, 2047, 2048, 8191, 16382, 16383, 16384, 32766, 32767 }
for _, a in ipairs(vals) do for _, b in ipairs(vals) do
  local x, y = unpack2(string.format('%.9g', gt.pack(a, b)))
  if x ~= a or y ~= b then bad = bad + 1 end
end end
expect(bad == 0, 'packed heights come back exactly (' .. bad .. ' of ' .. (#vals) ^ 2 .. ' wrong)')

-- a failed compile of our own shader ends the GPU path, one of another mod does not
scenetree = { findObject = function() return nil end }
local line = "12.3|E|engine::compileHlsld3d12| compile() failed for '/%s':"
expect(gt.failure(line:format('shaders/common/postFx/deepnode/gpuLitP.hlsl')):find('gpuLitP.hlsl does not compile', 1, true), 'own shader that fails is reported')
expect(gt.failure(line:format('shaders/other/gpuX.hlsl')) == 'the sun light material was replaced', 'foreign shader is ignored, missing sun material is not')

-- a tile appears once its first full set of heights is sent, also while a wheel keeps changing it
local hidden = true
local slot = { t = {}, need = 132, o = { setHidden = function(_, h) hidden = h end } }
local state = { nextCheck = math.huge, slots = { slot }, queue = { { slot, 5 } }, head = 1, stats = { blocks = 131 } }
for i = 1, 60 do
  local n = debug.getupvalue(gt.update, i)
  if n == 'st' then debug.setupvalue(gt.update, i, state); break end
end
gt.update()
expect(hidden, 'a tile stays hidden until its first heights are sent')
state.stats.blocks = 132
gt.update()
expect(not hidden and slot.shown, 'a tile that is still being dug appears after its first heights')

os.exit(fails == 0 and 0 or 1)
