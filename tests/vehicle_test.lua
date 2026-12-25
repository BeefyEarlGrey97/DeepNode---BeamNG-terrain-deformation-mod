-- Offline test: a vehicle reset before the mod configured it must not raise (the game
-- disables the whole vehicle on a Lua exception). run: luajit tests/vehicle_test.lua
local function noop() end
obj = setmetatable({ getId = function() return 35063 end }, { __index = function() return noop end })
v = { data = { nodes = {}, beams = {} } }
wheels = { wheels = {}, wheelCount = 0 }
electrics, powertrain, input = { values = {} }, {}, {}
log = noop
vec3 = function(x, y, z) return { x = x, y = y, z = z } end
local veh = dofile('lua/vehicle/extensions/deepnode/vehicle.lua')
local ok, err = pcall(veh.onReset)
print((ok and 'ok   ' or 'FAIL ') .. 'reset before configure: ' .. tostring(err))

-- ground model channel: the soil grip multiplies the coat's and goes back to it; the sideways
-- push only acts along the axle, against the sideways velocity
local fails = ok and 0 or 1
local function expect(cond, msg) if not cond then fails = fails + 1 end print((cond and 'ok   ' or 'FAIL ') .. msg) end
local pos = { [0] = { x = 0, y = 0, z = 0 }, { x = 1, y = 0, z = 0 }, { x = 0.5, y = 0.5, z = 0 } }
local coef, force = nil, { 0, 0 }
local stub = {
  getId = function() return 1 end, getID = function() return 1 end,
  getPosition = function() return pos[0] end, getNodePosition = function(_, c) return pos[c] end,
  getNodeMass = function() return 500 end, getVelocity = function() return { x = 1, y = 1, z = 0 } end,
  getDirectionVector = function() return { x = 0, y = 1, z = 0 } end,
  setNodeFrictionSlidingCoefs = function(_, _, f) coef = f end,
  applyForceVectorTime = function(_, _, g) force[1], force[2] = force[1] + g.x, force[2] + g.y end,
}
obj = setmetatable(stub, { __index = function() return noop end })
vec3 = function() return { x = 0, y = 0, z = 0, set = function(s, x, y, z) s.x, s.y, s.z = x, y, z end } end
v.data.nodes = { [0] = { cid = 0, pos = pos[0] }, { cid = 1, pos = pos[1] }, { cid = 2, pos = pos[2], frictionCoef = 1 } }
v.data.wheels = { [0] = { treadNodes = { 2 } } }
wheels.wheels = { [0] = { node1 = 0, node2 = 1, wheelID = 0, radius = 0.5, tireWidth = 0.3 } }
veh = dofile('lua/vehicle/extensions/deepnode/vehicle.lua')
veh.configure({ ter = { ox = 0, oy = 0, sq = 1, ts = 8 } })
veh.setGrip({ 1, 0.8 })
expect(math.abs(coef - 0.8) < 1e-6, 'coat grip alone')
for _ = 1, 60 do veh.setPlow({ 1, 0, 0, 0.5 }, nil, 0.4); veh.updateGFX(1 / 60) end
expect(math.abs(coef - 0.4) < 0.01, 'soil grip x coat grip: ' .. coef)
for _ = 1, 90 do veh.updateGFX(1 / 60) end
expect(math.abs(coef - 0.8) < 0.01, 'back to the coat grip out of the soil: ' .. coef)
force[1], force[2] = 0, 0
veh.setPlow({ 1, 0, 100, 1 }, nil, 0.4); veh.updateGFX(1 / 60)
expect(math.abs(force[1] + 100 / math.sqrt(2)) < 0.1 and math.abs(force[2]) < 1e-6, 'side push = force x sin(slip angle), along the axle: ' .. force[1])
veh.setGrip(nil)
expect(coef == 1, 'mod stop: jbeam grip back')
os.exit(fails == 0 and 0 or 1)
