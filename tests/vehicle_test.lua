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
os.exit(ok and 0 or 1)
