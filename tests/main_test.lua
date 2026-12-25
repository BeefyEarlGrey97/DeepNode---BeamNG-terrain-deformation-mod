-- Offline test: bulldozing drag factors, the detail-fade texture and rut latency (deepnode_main).
-- run: luajit tests/main_test.lua   (from the mod root)

local fails = 0
local function expect(cond, msg) if not cond then fails = fails + 1; print('FAIL ' .. msg) else print('ok   ' .. msg) end end

log = function() end
setExtensionUnloadMode = function() end
local main = dofile('lua/ge/extensions/deepnode/main.lua')
local P, kinds = main.private, main.cfg.stamp.kinds

-- Bekker / Wong by hand: sand phi 30 loose -> phi' 21.05 deg, Nq 7.1, Kgamma ~29 (general shear: 59)
P.plowPerWidth(kinds.sand, 0.1)
expect(math.abs(kinds.sand.plowKg - 29) < 1, 'loose sand uses local shear (Kgamma ' .. kinds.sand.plowKg .. ')')
local mud = P.plowPerWidth(kinds.mud, 0.2)
expect(math.abs(mud - 11000) < 200, 'mud drag unchanged: 11.0 kN/m at 0.2 m (docs/REFERENCE.md), got ' .. mud)

-- detail fade: cliff's BeachSand fades 1 -> 0 over 15 m
local fade = function(d) return math.max(0, 1 - d / 15) end
local lv = P.fadeLevels(2, fade, 1080)
expect(#lv == 11, 'one value per mip of a 1024 texture')
expect(lv[1] > lv[2] and lv[2] > lv[3] and lv[#lv] == 0, 'values fall with distance to 0')
local dds = P.fadeDDS(lv)
local blocks, s = 0, 1024
for _ = 1, 11 do blocks = blocks + math.max(1, s / 4) ^ 2; s = s / 2 end
expect(dds:sub(1, 4) == 'DDS ' and #dds == 128 + 8 * blocks, 'DDS size matches its header and mips')

-- rut latency includes the frames the replaced mesh still covers the new one
P.simDt = 1 / 60
local a, b = {}, {}
expect(P.heldTime(a, a) == 0, 'written in place: shown at once')
expect(math.abs(P.heldTime(a, b) - 0.05) < 1e-6 and P.heldTime(nil, b) > 0, 'new object: covered for 3 frames')

-- liquid mud holds still between two axles of one track, not behind the last or beside it
local function tyre(y, x, vid, lead) return { x, y, 0, 1, 0, 0, 1, 0.5, -0.2, 0.2, 0, vid, 1, lead or 0 } end
P.liqTyres = { tyre(0, 0, 1), tyre(1.7, 0.05, 1), tyre(5, 0, 1, 0.8), tyre(3, 2, 1), tyre(1, 0, 2) }
local f0, f1 = P.liquidHold(P.liqTyres[1])
expect(f0 == 0 and math.abs(f1 - 1.7) < 1e-9, 'rear tyre: held up to the next axle in its track')
f0, f1 = P.liquidHold(P.liqTyres[3])
expect(f0 == 0 and math.abs(f1 - 1.3) < 1e-9, 'front tyre: held over the stretch carved ahead')
f0, f1 = P.liquidHold(P.liqTyres[4])
expect(f0 == 0 and f1 == 0, 'single tyre standing still: nothing held')

-- ground model (cfg.ground): the reference wheel keeps today's depth and grip
local G = main.cfg.ground
local near = function(x, y, e) return math.abs(x - y) <= (e or 0.02) end
local W, B, R = G.refLoad, G.refWidth, G.refDiameter / 2
for _, k in ipairs({ 'mud', 'sand', 'snow', 'firm' }) do
  local K = kinds[k]
  expect(near(P.sinkScale(K, W, B, R, nil), 1), k .. ': reference wheel sinks x1')
  expect(near(P.soilGrip(K, W, B, R, K.sinkRef, nil, G.gripRefSlip), 1), k .. ': reference wheel grips x1 at 30 % slip')
  expect(P.sinkScale(K, 5000, 0.27, 0.4, nil) < 0.85, k .. ': a pickup wheel cuts shallower')
  expect(P.sinkScale(K, W * 1.5, B, R, nil) > 1.1, k .. ': more load cuts deeper')
  expect(P.soilGrip(K, W, B, R, K.sinkRef, nil, 0) < P.soilGrip(K, W, B, R, K.sinkRef, nil, 1), k .. ': slip builds grip')
end
-- tyre pressure: 100 psi rigid, aired down flattens; Wong's clay has the limit near 100 kPa
expect(near(P.sinkScale(kinds.mud, W, B, R, 690e3 + G.carcass), 1), 'hard tyre: no change')
expect(P.sinkScale(kinds.mud, W, B, R, 50e3 + G.carcass) < 0.8, 'aired down tyre sinks less in mud')
expect(P.sinkScale(kinds.sand, W, B, R, 70e3 + G.carcass) < 0.8, 'aired down tyre sinks less in sand')
expect(P.soilGrip(kinds.mud, W, B, R, 0.24, 60e3, 0.3) > 1.05, 'aired down tyre grips more in mud')
-- compaction drag: by hand 3 sqrt(1/6) / (1.5 x 2.5) = 0.327 x load at 0.2 m; nothing in a packed rut
expect(near(P.compactDrag(kinds.mud, W, R, 0.2, 0) / W, 0.327, 0.001), 'compaction drag at 0.2 m')
expect(P.compactDrag(kinds.mud, W, R, 0.2, 0.2) == 0, 'no drag in a rut as deep as the tyre')
-- slip sinkage meets the old curve at 20 %, grows slowly before and fast after, bounded
expect(near(P.slipSink(0.2, 0.2), 0.1, 1e-6) and P.slipSink(0.2, 0.1) < 0.05 and P.slipSink(0.2, 0.7) > 0.9, 'slip sinkage curve')
expect(P.slipSink(1, 1) == G.slipMax and P.slipSink(0.2, 0) == 0, 'slip sinkage bounded')
-- Hegedus by hand, sand phi 30: 2 sqrt 3 (h c + gamma h^2 sqrt 3)
expect(near(P.sidePerWidth(kinds.sand, 0.1), 1276, 3), 'side push at 0.1 m: ' .. P.sidePerWidth(kinds.sand, 0.1))
G.slipCurve = false
expect(near(P.slipSink(0.2, 0.2), 0.1, 1e-6) and P.slipSink(0.2, 0.01) == 0, 'switch off: the old curve')
G.slipCurve = true

-- digging in a flat mud field (2 x 2 fake tiles), what one frame draws: no berm inside a body
-- standing there, and the liquid mud steps with the report that piled the berm up
local function up(f, name, v)
  for i = 1, 200 do
    local n, old = debug.getupvalue(f, i)
    if not n then return nil end
    if n == name then if v ~= nil then debug.setupvalue(f, i, v) end return old end
  end
end
local vref = up(P.distributeBerm, 'vertexRef')
local n, key, tiles = up(vref, 'N'), up(vref, 'KEY'), up(vref, 'tiles')
up(P.stampBody, 'ter', { ox = 0, oy = 0, sq = 1 })
P.softAtWorld = function() return false end
P.kindAtWorld = function() return 'mud' end
local cell = up(P.stampBody, 'CELL')
for ty = 0, 1 do for tx = 0, 1 do
  local function a(v) local r = {} for k = 0, (n + 1) ^ 2 - 1 do r[k] = v end return r end
  tiles[ty * key + tx] = { tx = tx, ty = ty, key = ty * key + tx, x0 = tx * n * cell, y0 = ty * n * cell, state = 'active',
    rest = a(0), floor = a(-0.5), rut = a(128), track = a(0), peakLo = a(128), peakHi = a(128), bermMaxC = 0 }
end end
local cx, y0 = n * cell, n * cell          -- the wheel, and a sill 0.4 m beside its hub
local gx, gy = n + 2, n
local function z() local t, i = vref(gx, gy) return main.decodeZ(t, i) end
local function dig(body)
  P.setStampKind('mud', 0.3)
  P.stampWheel(cx, y0, 0.25, cx, y0, 0.25, 1, 0, 0, 1, 0.5, 0.3, 80)
  if body then P.stampBody(cx + 2 * cell, y0 - 0.4, 0.05, cx + 2 * cell, y0 + 0.4, 0.05) end
end
dig(true)
local bz = z()
P.setStampKind('mud', 0.3)
P.stampWheel(cx, y0, 0.05, cx, y0, 0.05, 1, 0, 0, 1, 0.5, 0.3, 80) -- digs 0.2 m deeper before the next body report
expect(z() <= bz + 0.01, ('berm stays out of the body: %.0f -> %.0f mm'):format(bz * 1000, z() * 1000))
P.liqTyres = {}
P.liquidTyre(1, 1, cx, y0, 0.05, 1, 0, 0, 1, 0.5, 0.3, 0)
up(P.liquidStep, 'simTime', 1)
P.liqTyres[65][11] = 1
P.liquidStep(1 / 60)
local w = P.liqWin[1]
expect(w.rep == 1 and w.acc == 0, 'the mud flows in the frame of the report, not on its own clock')
P.liquidStep(1 / 60)
expect(w.acc > 0, 'and waits for the next report')

os.exit(fails == 0 and 0 or 1)
