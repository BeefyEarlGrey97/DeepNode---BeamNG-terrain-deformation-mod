-- Offline test: bulldozing drag factors and the detail-fade texture (deepnode_main).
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

os.exit(fails == 0 and 0 or 1)
