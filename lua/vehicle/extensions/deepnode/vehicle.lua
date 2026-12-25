-- deepnode_vehicle (vehicle Lua VM)
-- Wheel/body reports and the vehicle's ground footprint (bounding box) to GE.
-- Physics is BeamNG's own: the mod applies no forces, except the heavy-physics rut guide
-- (physics.heavy.rutGuide, setGuide below: the lateral push of rut walls on the hubs),
-- the bulldozing drag of the drawn mud (physics.plow, setPlow) and the mud cake's mass on
-- the tread nodes (clods.mass, setMudMass; obj:setNodeMass as vanilla fuelTank.lua).
-- The vehicle drives on the lowered terrain (the hard floor) and the mud surface is
-- drawn above it.
--
-- Engine API used (confirmed in the shipped 0.39 vehicle Lua):
--  * obj:getPosition() + obj:getNodePosition(cid) = world node position
--      lua/vehicle/extensions/tech/wheelForces.lua:233
--  * obj:getNodeVelocityVector(cid) world velocity, obj:getNodeMass(cid), obj:getID(),
--    obj:getDirectionVector(), obj:queueGameEngineLua(str)
--  * obj:getNodeCluster(cid): id of the rigid cluster a node belongs to; the cluster of
--    v.data.refNodes[0].ref is the main body, parts that broke loose get their own
--      lua/vehicle/bdebugImpl.lua:1177 ("mainCluster" debug mode)
--  * extension hook onBeamBroke(id, energy)              lua/vehicle/main.lua:366-374
--  * obj:inWater(cid) node under the water surface      lua/vehicle/wheels.lua:247, sounds.lua:434
--  * wheels.wheels[0..] (node1, node2, radius, tireWidth, wheelID, angularVelocity,
--    wheelSpeed, isBroken), v.data.wheels[id].treadNodes, v.data.nodes[cid] (cid, pos, wheelID)
--      lua/vehicle/wheels.lua:1179-1260, wheelForces.lua:243-365
--  * v.data.flexbodies[k].mesh / .pos (tyre meshes of a dual wheel sit side by side)
--  * vehicle extension hooks onReset / updateGFX       lua/vehicle/main.lua:441, :92

local M = {}

local floor, min, max, abs, sqrt = math.floor, math.min, math.max, math.abs, math.sqrt
local huge = math.huge
local sfmt = string.format

local ter = nil
local REP = nil
local DU = nil
local configured = false
local vid = -1

local tiles = {}
local tileCount = 0
local wheelList = {}
local hubSet = {}
local bodyNodes = {}
local cands, ncand = {}, 0
local found, foundS = {}, {}
-- Collision triangles of the body (not tyres, rims or pressure triangles): their lower
-- envelope is stamped into the mud, so bumpers, sills, skid plates, tanks and panels plow
-- it, not only the nodes. triA/B/C: node cids; triSrc: v.data.triangles index (broken check)
local triA, triB, triC, triSrc = {}, {}, {}, {}
local nodeTris = {}      -- cid -> { tri, ... }
local candTri, ncandTri = {}, 0
local triMark, triMarkN, triDepth = {}, 0, {}
local vehMass, wheelLoad = 0, 1000
local accCand, accReport, accWater, accStats, accBox = 0, 0, 0, 0, 0
-- LOD: 1 = full rates (vehicles in an active ring), 2+ = divided rates (far vehicles)
local lod = 1

-- Footprint: an oriented box round the main body. Parts that broke loose (their own node
-- cluster) are left out, so a wheel or bumper lying 20 m away does not stretch the box.
-- hullNodes: the main-body nodes that can be extreme in the ground plane (picked once per
-- cluster change from the jbeam positions), so the box costs a few hundred node reads.
local hullNodes = {}
local clustersDirty = true
local clusterAge = 0 -- s since the hull was last picked (re-picked at most every HULL_GAP s)
local HULL_GAP = 0.5
local lastBox = nil

local function isFinite(v) return type(v) == 'number' and v == v and v > -1e7 and v < 1e7 end
local function clamp(v, a, b) if v < a then return a elseif v > b then return b end return v end

-- rest-surface z and mud depth at a world point (bilinear over the tile grid), nil = no mud
local function sample(x, y)
  if tileCount == 0 then return nil end
  local fx, fy = (x - ter.ox) / ter.sq, (y - ter.oy) / ter.sq
  local gx, gy = floor(fx), floor(fy)
  local ts = ter.ts
  local tx, ty = floor(gx / ts), floor(gy / ts)
  local t = tiles[ty * ter.key + tx]
  if not t then return nil end
  local i, j = gx - tx * ts, gy - ty * ts
  local u, v = fx - gx, fy - gy
  local W = ts + 1
  local k = j * W + i + 1
  local d = t.d
  local dep = d[k] * (1 - u) * (1 - v) + d[k + 1] * u * (1 - v) + d[k + W] * (1 - u) * v + d[k + W + 1] * u * v
  if not (dep > 0.005) then return nil end
  local r = t.r
  local rest = r[k] * (1 - u) * (1 - v) + r[k + 1] * u * (1 - v) + r[k + W] * (1 - u) * v + r[k + W + 1] * u * v
  return rest, dep
end
M.sampleForTests = sample

local function nodeWorld(cid)
  local o = obj:getPosition()
  local p = obj:getNodePosition(cid)
  return o.x + p.x, o.y + p.y, o.z + p.z
end

-- jbeam-space position of a node (v.data.nodes is keyed by cid in 0.39)
local function nodeJbeamPos(cid)
  local n = v.data.nodes and v.data.nodes[cid]
  if n and n.cid == cid and n.pos then return n.pos end
  for _, m in pairs(v.data.nodes or {}) do
    if m.cid == cid then return m.pos end
  end
  return nil
end

-- Tyres of one wheel: { {o = offset along node1->node2 from the hub centre, w = width} }.
-- A dual wheel ("dually") is one physics wheel with two tyre meshes side by side: the
-- tyre flexbodies whose mesh position lies on this wheel's axle give the tyre centres.
-- Without usable flexbody positions a very wide, short wheel (width / radius above
-- dually.autoRatio) is split into two tyres with dually.gap between them.
-- Tyre meshes with a position: { p = pos, width = visual width (m) or nil }. The width
-- comes from the mesh name when it carries one (e.g. "tire_02c_315_22.5": 315 mm);
-- jbeam tireWidth is often narrower than the visible tyre.
local tyreMeshes = nil
local function meshWidth(name)
  for num in name:gmatch('%d+') do
    local n = tonumber(num)
    if #num == 3 and n and n >= 125 and n <= 455 then return n / 1000 end
  end
  return nil
end
local function collectTyreMeshes()
  tyreMeshes = {}
  for _, f in pairs(v.data.flexbodies or {}) do
    local m = tostring(f.mesh or ''):lower()
    local p = f.pos
    if p and (m:find('tire', 1, true) or m:find('tyre', 1, true)) and isFinite(p.x) and isFinite(p.y) and isFinite(p.z) then
      tyreMeshes[#tyreMeshes + 1] = { p = p, width = meshWidth(m) }
    end
  end
end

-- visual tyre width / tread node span of one tyre (tread nodes sit inside the shoulders;
-- us_semi: 0.214 m of tread nodes for a ~0.27 m tyre)
local TREAD_VIS = 1.25

-- tread node span along node1->node2, from the hub centre (jbeam positions): lo, hi or nil
local function treadSpan(w, a, b)
  if not (a and b) then return nil end
  local cx, cy, cz = (a.x + b.x) * 0.5, (a.y + b.y) * 0.5, (a.z + b.z) * 0.5
  local ax, ay, az = b.x - a.x, b.y - a.y, b.z - a.z
  local L = sqrt(ax * ax + ay * ay + az * az)
  if L < 1e-3 then return nil end
  ax, ay, az = ax / L, ay / L, az / L
  local lo, hi = math.huge, -math.huge
  for _, cid in ipairs(w.treadNodes or {}) do
    local p = nodeJbeamPos(cid)
    if p then
      local q = (p.x - cx) * ax + (p.y - cy) * ay + (p.z - cz) * az
      lo, hi = min(lo, q), max(hi, q)
    end
  end
  if not (hi - lo > 0.03 and hi - lo < 2) then return nil end
  return lo, hi
end

-- returns the tyre list; each tyre { o, w, vis = true when w is the visual width }.
-- A tyre is centred on its tread nodes, not on the hub nodes: rear hubs are often
-- off-centre (wheel offset, dual spacing).
local function tyreLayout(w)
  local a, b = nodeJbeamPos(w.n1), nodeJbeamPos(w.n2)
  local lo, hi = treadSpan(w, a, b)
  local single = { { o = lo and (lo + hi) * 0.5 or 0, w = lo and max(w.W, hi - lo) or w.W } }
  if not DU or DU.enabled == false then return single end
  if a and b and tyreMeshes then
    local cx, cy, cz = (a.x + b.x) * 0.5, (a.y + b.y) * 0.5, (a.z + b.z) * 0.5
    local ax, ay, az = b.x - a.x, b.y - a.y, b.z - a.z
    local L = sqrt(ax * ax + ay * ay + az * az)
    if L > 1e-3 then
      ax, ay, az = ax / L, ay / L, az / L
      local offs, widths = {}, {}
      for _, tmesh in ipairs(tyreMeshes) do
        local p = tmesh.p
        local rx, ry, rz = p.x - cx, p.y - cy, p.z - cz
        local q = rx * ax + ry * ay + rz * az
        local px, py, pz = rx - ax * q, ry - ay * q, rz - az * q
        -- only tyres over this wheel's own tread nodes: two physics wheels can share the
        -- hub nodes (HT-55 dump truck rear: RR1 and RR2 on one 1.27 m axle span), and the
        -- other wheel's tyre must not make this one a dual
        local onTread = not lo or (q > lo - 0.1 and q < hi + 0.1)
        if onTread and sqrt(px * px + py * py + pz * pz) < 0.35 * w.R and abs(q) < L * 0.5 + 0.2 then
          local dup = false
          for _, o in ipairs(offs) do if abs(o - q) < 0.05 then dup = true; break end end
          if not dup then offs[#offs + 1] = q; widths[q] = tmesh.width end
        end
      end
      if #offs >= 2 then
        table.sort(offs)
        offs = { offs[1], offs[#offs] }
        local span = offs[2] - offs[1]
        local named = widths[offs[1]]
        -- no width in the mesh name: from the tread nodes outside each tyre centre
        local fromTread = lo and 2 * min(offs[1] - lo, hi - offs[2]) * TREAD_VIS
        if fromTread and fromTread < 0.08 then fromTread = nil end
        local tw = clamp(min(span * 0.97, named or fromTread or w.W * 0.55), 0.08, 0.6)
        return { { o = offs[1], w = tw, vis = true }, { o = offs[2], w = tw, vis = true } }
      end
      if #offs == 1 then
        local named = widths[offs[1]]
        if named then return { { o = offs[1], w = named, vis = true } } end
        return single
      end
    end
  end
  local ratio = tonumber(DU.autoRatio) or 0
  if ratio > 0 and w.R > 0 and w.W / w.R > ratio then
    local gap = tonumber(DU.gap) or 0.04
    local tw = (w.W - gap) * 0.5
    local o = (tw + gap) * 0.5
    local oc = single[1].o
    return { { o = oc - o, w = tw }, { o = oc + o, w = tw } }
  end
  return single
end

local function collectWheels()
  wheelList = {}
  hubSet = {}
  if not wheels or not wheels.wheels then return end
  collectTyreMeshes()
  local i = 0
  while wheels.wheels[i] do
    local wd = wheels.wheels[i]
    local wdata = v.data.wheels and (v.data.wheels[wd.wheelID] or v.data.wheels[i])
    local tread = nil
    local treadList = {}
    if wdata and wdata.treadNodes then
      for _, cid in pairs(wdata.treadNodes) do
        if type(cid) == 'number' then
          treadList[#treadList + 1] = cid
          if not tread or cid < tread then tread = cid end
        end
      end
    end
    if wd.node1 and wd.node2 and tread then
      local w = { wd = wd, n1 = wd.node1, n2 = wd.node2, tread = tread,
        R = tonumber(wd.radius) or 0.3, W = tonumber(wd.tireWidth) or 0.2, treadNodes = treadList, water = 0,
        rimR = tonumber(wdata and wdata.hubRadius) or 0 }
      w.tyres = tyreLayout(w)
      wheelList[#wheelList + 1] = w
      hubSet[wd.node1], hubSet[wd.node2] = true, true
    end
    i = i + 1
  end
end

-- Chassis nodes that can carve dents: every non-wheel node with mass.
local function collectNodes()
  vehMass = 0
  bodyNodes = {}
  for _, n in pairs(v.data.nodes) do
    local cid = n.cid
    if cid then
      local m = obj:getNodeMass(cid) or 0
      vehMass = vehMass + m
      if n.pos and not n.wheelID and not hubSet[cid] and m > 0 then bodyNodes[#bodyNodes + 1] = cid end
    end
  end
  wheelLoad = vehMass * 9.81 / max(1, #wheelList)
end

local function collectTris()
  triA, triB, triC, triSrc, nodeTris = {}, {}, {}, {}, {}
  candTri, ncandTri, triMark, triDepth = {}, 0, {}, {}
  local tris = v.data.triangles
  if not tris then return end
  local wheelNode = {}
  for _, n in pairs(v.data.nodes) do
    if n.cid and (n.wheelID or hubSet[n.cid]) then wheelNode[n.cid] = true end
  end
  for i, t in pairs(tris) do
    local a, b, c = t.id1, t.id2, t.id3
    if type(a) == 'number' and type(b) == 'number' and type(c) == 'number' and not t.pressure
        and t.triangleType ~= 2 and not wheelNode[a] and not wheelNode[b] and not wheelNode[c] then
      local k = #triA + 1
      triA[k], triB[k], triC[k], triSrc[k] = a, b, c, i
      for _, cid in ipairs({ a, b, c }) do
        local l = nodeTris[cid]
        if not l then l = {}; nodeTris[cid] = l end
        l[#l + 1] = k
      end
    end
  end
end

-------------------------------------------------------------------------------
-- footprint box
-------------------------------------------------------------------------------
-- 16 directions in the ground plane; the BOX_PER_DIR most extreme main-body nodes along
-- each (by jbeam position) are read every box update. Deformation moves nodes by
-- centimetres to decimetres, so the extremes of the undeformed shape stay close.
local BOX_DIRS = 16
local BOX_PER_DIR = 10

local function mainCluster()
  local ref = v.data.refNodes and v.data.refNodes[0] and v.data.refNodes[0].ref
  if ref == nil or not obj.getNodeCluster then return nil end
  local ok, c = pcall(obj.getNodeCluster, obj, ref)
  if ok then return c end
  return nil
end

local function collectHull()
  hullNodes = {}
  local main = mainCluster()
  local list = {}
  for _, n in pairs(v.data.nodes) do
    local cid, p = n.cid, n.pos
    if cid and p and isFinite(p.x) and isFinite(p.y) then
      local keep = true
      if main ~= nil then
        local ok, c = pcall(obj.getNodeCluster, obj, cid)
        keep = ok and c == main
      end
      if keep then list[#list + 1] = { cid = cid, x = p.x, y = p.y } end
    end
  end
  if #list <= BOX_DIRS * BOX_PER_DIR then
    for k, e in ipairs(list) do hullNodes[k] = e.cid end
    return
  end
  -- top BOX_PER_DIR per direction by insertion into a short list (no full sorts: this
  -- runs again whenever parts break off)
  local seen = {}
  local topS, topC = {}, {}
  for d = 0, BOX_DIRS - 1 do
    local a = d / BOX_DIRS * 2 * math.pi
    local ca, sa = math.cos(a), math.sin(a)
    local n = 0
    for _, e in ipairs(list) do
      local s = e.x * ca + e.y * sa
      if n < BOX_PER_DIR or s > topS[n] then
        local k = n < BOX_PER_DIR and n + 1 or n
        while k > 1 and topS[k - 1] < s do
          topS[k], topC[k] = topS[k - 1], topC[k - 1]
          k = k - 1
        end
        topS[k], topC[k] = s, e.cid
        if n < BOX_PER_DIR then n = n + 1 end
      end
    end
    for k = 1, n do
      local cid = topC[k]
      if not seen[cid] then seen[cid] = true; hullNodes[#hullNodes + 1] = cid end
    end
  end
end

-- The box in the ground plane, aligned with the vehicle's heading: centre, forward unit
-- vector, half length, half width. nil when no node gives a valid position.
local function computeBox()
  if clustersDirty and (clusterAge >= HULL_GAP or #hullNodes == 0) then
    clustersDirty = false
    clusterAge = 0
    collectHull()
  end
  if #hullNodes == 0 then return nil end
  local op = obj:getPosition()
  local d = obj:getDirectionVector()
  local fx, fy = d.x, d.y
  local fl = sqrt(fx * fx + fy * fy)
  if not (fl > 1e-3) then fx, fy = 1, 0 else fx, fy = fx / fl, fy / fl end
  local rx, ry = -fy, fx
  local f0, f1, r0, r1 = huge, -huge, huge, -huge
  local n = 0
  for k = 1, #hullNodes do
    local p = obj:getNodePosition(hullNodes[k])
    local x, y = p.x, p.y
    if isFinite(x) and isFinite(y) then
      local f = x * fx + y * fy
      local r = x * rx + y * ry
      if f < f0 then f0 = f end
      if f > f1 then f1 = f end
      if r < r0 then r0 = r end
      if r > r1 then r1 = r end
      n = n + 1
    end
  end
  if n == 0 then return nil end
  local fc, rc = (f0 + f1) * 0.5, (r0 + r1) * 0.5
  local cx, cy = op.x + fx * fc + rx * rc, op.y + fy * fc + ry * rc
  local hl, hw = (f1 - f0) * 0.5, (r1 - r0) * 0.5
  -- a vehicle torn into a 300 m long "body" is broken: never send that
  if not (isFinite(cx) and isFinite(cy) and hl < 60 and hw < 60) then return nil end
  return cx, cy, fx, fy, hl, hw, op.x, op.y
end

local function sendBox(force)
  local cx, cy, fx, fy, hl, hw, px, py = computeBox()
  if not cx then return end
  local b = lastBox
  if b and not force and abs(b[1] - cx) < 0.05 and abs(b[2] - cy) < 0.05 and abs(b[3] - fx) < 0.01
    and abs(b[4] - fy) < 0.01 and abs(b[5] - hl) < 0.05 and abs(b[6] - hw) < 0.05 then
    return
  end
  lastBox = { cx, cy, fx, fy, hl, hw }
  -- with the vehicle position it was measured at: GE moves the box with the vehicle
  obj:queueGameEngineLua(sfmt('if deepnode_main then deepnode_main.onVehicleBox(%d,%.3f,%.3f,%.4f,%.4f,%.3f,%.3f,%.3f,%.3f) end',
    vid, cx, cy, fx, fy, hl, hw, px, py))
end

-------------------------------------------------------------------------------
-- wheels
-------------------------------------------------------------------------------
local function measureWheel(w)
  local ax, ay, az = nodeWorld(w.n1)
  local bx, by, bz = nodeWorld(w.n2)
  local dx, dy, dz = bx - ax, by - ay, bz - az
  local l = sqrt(dx * dx + dy * dy + dz * dz)
  if not (l > 1e-4) then return w.R, w.W end
  dx, dy, dz = dx / l, dy / l, dz / l
  local tx, ty, tz = nodeWorld(w.tread)
  local rx, ry, rz = tx - ax, ty - ay, tz - az
  local p = rx * dx + ry * dy + rz * dz
  rx, ry, rz = rx - dx * p, ry - dy * p, rz - dz * p
  local r = sqrt(rx * rx + ry * ry + rz * rz)
  if not (r > 0.05 and r < 3) then r = w.R end
  local width = w.W
  if not (width > 0.05) then
    local lo, hi = math.huge, -math.huge
    for _, cid in ipairs(w.treadNodes or {}) do
      local x, y, z = nodeWorld(cid)
      local q = (x - ax) * dx + (y - ay) * dy + (z - az) * dz
      lo, hi = min(lo, q), max(hi, q)
    end
    width = (hi > lo) and (hi - lo) or 0.2
  end
  return r, width
end

-- wheel definitions to GE: array order index (pitfall 5), hub nodes, tread node, radius,
-- width, tyre count and up to two tyres (offset along node1->node2, width), rim radius
-- (jbeam hubRadius, 0 = unknown), 1 when the tyre widths are the visual widths
local function sendWheelDefs()
  local parts = {}
  for i, w in ipairs(wheelList) do
    local r, width = measureWheel(w)
    if isFinite(r) and isFinite(width) then
      local t1, t2 = w.tyres[1], w.tyres[2] or w.tyres[1]
      local rim = isFinite(w.rimR) and w.rimR or 0
      parts[#parts + 1] = sfmt('%d,%d,%d,%d,%.3f,%.3f,%d,%.3f,%.3f,%.3f,%.3f,%.3f,%d', i, w.n1, w.n2, w.tread, r, width,
        #w.tyres, t1.o, t1.w, t2.o, t2.w, rim, t1.vis and 1 or 0)
    end
  end
  obj:queueGameEngineLua(sfmt('if deepnode_main then deepnode_main.onWheelDefs(%d,{%s}) end', vid, table.concat(parts, ',')))
end

-- tyre air pressure over ambient (Pa), -1 = the wheel has none (as gauges/customModules/tireData.lua)
local function tyreAir(wd)
  local pid = wd.pressureGroup and v.data.pressureGroups and v.data.pressureGroups[wd.pressureGroup]
  local p = pid and obj:getGroupPressure(pid)
  return p and isFinite(p) and max(0, p - obj:getEnvPressure()) or -1
end

-- m the tyre is squashed under its hub: lowest tread node above hub - R (a flattened tyre is
-- not that much deeper in the soil). 3 % of R is the gap of the tread's node polygon
local function tyreFlat(w, op, hz)
  local lo = huge
  for _, cid in ipairs(w.treadNodes) do lo = min(lo, obj:getNodePosition(cid).z) end
  return clamp(op.z + lo - (hz - w.R) - 0.03 * w.R, 0, 0.4 * w.R)
end

-- wheel state for the reports; returns nil when not in mud
local function wheelState(w, op, vdx, vdy)
  local wd = w.wd
  if wd.isBroken then return nil end
  local p1 = obj:getNodePosition(w.n1)
  local p2 = obj:getNodePosition(w.n2)
  local hx, hy, hz = op.x + (p1.x + p2.x) * 0.5, op.y + (p1.y + p2.y) * 0.5, op.z + (p1.z + p2.z) * 0.5
  if not (isFinite(hx) and isFinite(hy) and isFinite(hz)) then return nil end
  local rest = sample(hx, hy)
  if not rest then return nil end
  local imm = rest - (hz - w.R)
  if not (imm > 0) then return nil end
  local ax, ay, az = p2.x - p1.x, p2.y - p1.y, p2.z - p1.z
  local al = sqrt(ax * ax + ay * ay + az * az)
  if not (al > 1e-4) then return nil end
  ax, ay, az = ax / al, ay / al, az / al
  local ah = sqrt(ax * ax + ay * ay)
  local ahx, ahy = 1, 0
  if ah > 1e-3 then ahx, ahy = ax / ah, ay / ah end
  local fx, fy = -ahy, ahx
  if fx * vdx + fy * vdy < 0 then fx, fy = -fx, -fy end
  local v1 = obj:getNodeVelocityVector(w.n1)
  local v2 = obj:getNodeVelocityVector(w.n2)
  local vx, vy, vz = (v1.x + v2.x) * 0.5, (v1.y + v2.y) * 0.5, (v1.z + v2.z) * 0.5
  if not (isFinite(vx) and isFinite(vy) and isFinite(vz)) then return nil end
  return hx, hy, hz, imm, ax, ay, az, ahx, ahy, fx, fy, vx, vy, vz
end

-- low-rate refresh of chassis nodes that may touch the mud (no tables made per call)
local function refreshCandidates()
  ncand = 0
  if tileCount == 0 then
    for k = 1, #cands do cands[k] = nil end
    return
  end
  local margin = REP.candidateMargin or 0.15
  local cap = REP.maxCandidates or 48
  local op = obj:getPosition()
  local nf = 0
  for _, cid in ipairs(bodyNodes) do
    local p = obj:getNodePosition(cid)
    local x, y, z = op.x + p.x, op.y + p.y, op.z + p.z
    if isFinite(x) and isFinite(y) and isFinite(z) then
      local rest = sample(x, y)
      if rest and z < rest + margin then
        nf = nf + 1
        found[nf] = cid
        foundS[cid] = rest - z
      end
    end
  end
  for k = nf + 1, #found do found[k] = nil end
  -- over the cap, the deepest nodes win (they cut the deepest dents)
  if nf > cap then table.sort(found, function(a, b) return foundS[a] > foundS[b] end) end
  for k = 1, min(nf, cap) do
    ncand = ncand + 1
    cands[ncand] = found[k]
  end
  for k = ncand + 1, #cands do cands[k] = nil end
  -- hull triangles at any candidate node (all found nodes, not only the capped ones)
  ncandTri = 0
  triMarkN = triMarkN + 1
  local tcap = REP.maxHullTris or 64
  for k = 1, nf do
    local cid = found[k]
    local l = nodeTris[cid]
    if l then
      for q = 1, #l do
        local ti = l[q]
        if triMark[ti] ~= triMarkN then
          triMark[ti] = triMarkN
          ncandTri = ncandTri + 1
          candTri[ncandTri] = ti
          triDepth[ti] = foundS[cid]
        elseif foundS[cid] > triDepth[ti] then
          triDepth[ti] = foundS[cid]
        end
      end
    end
  end
  for k = ncandTri + 1, #candTri do candTri[k] = nil end
  if ncandTri > tcap then
    table.sort(candTri, function(a, b) return triDepth[a] > triDepth[b] end)
    for k = tcap + 1, ncandTri do candTri[k] = nil end
    ncandTri = tcap
  end
end

local function fmtNum(x) return sfmt('%.3f', x) end

local deep = {}
local wheelsInMud = 0
local bodyTick = 0
local function sendReport()
  if tileCount == 0 then wheelsInMud = 0; return end
  local op = obj:getPosition()
  local vd = obj:getDirectionVector()
  local wparts = {}
  for i, w in ipairs(wheelList) do
    local hx, hy, hz, imm, ax, ay, az, ahx, ahy, fx, fy, vx, vy, vz = wheelState(w, op, vd.x, vd.y)
    if hx then
      local om = abs(tonumber(w.wd.angularVelocity) or 0)
      local vf = vx * fx + vy * fy
      local slip = om * w.R - abs(vf)
      -- the wheel's own load (smoothed down force: weight transfer under throttle and
      -- braking) and drive torque; the static share of the weight when the engine has none
      local load = tonumber(w.wd.downForce) or 0
      if not isFinite(load) or load <= 0 then load = wheelLoad end
      local torque = tonumber(w.wd.propulsionTorque) or 0
      if not isFinite(torque) then torque = 0 end
      local vals = { i, hx, hy, hz, ax, ay, az, fx, fy, load, w.R, w.W, imm, slip, om, torque, tyreAir(w.wd), tyreFlat(w, op, hz) }
      local ok = true
      for q = 1, #vals do if not isFinite(vals[q]) then ok = false; break end end
      if ok then
        wparts[#wparts + 1] = sfmt('%d,%s,%s,%s,%s,%s,%s,%s,%s,%.0f,%s,%s,%s,%s,%s,%.0f,%.0f,%s', i,
          fmtNum(hx), fmtNum(hy), fmtNum(hz), fmtNum(ax), fmtNum(ay), fmtNum(az), fmtNum(fx), fmtNum(fy),
          load, fmtNum(w.R), fmtNum(w.W), fmtNum(imm), fmtNum(slip), fmtNum(om), torque, vals[17], fmtNum(vals[18]))
      end
    end
  end
  wheelsInMud = #wparts
  local nparts = {}
  local nd = 0
  -- chassis dents change slowly and lie under the vehicle: every bodyEvery-th report
  -- (the GE sweeps each node from its last report, so the dents stay continuous)
  bodyTick = bodyTick + 1
  local ncandNow = (bodyTick % max(1, REP.bodyEvery or 1) == 0) and ncand or 0
  for k = 1, ncandNow do
    local cid = cands[k]
    local p = obj:getNodePosition(cid)
    local x, y, z = op.x + p.x, op.y + p.y, op.z + p.z
    if isFinite(x) and isFinite(y) and isFinite(z) then
      local rest = sample(x, y)
      if rest and z < rest then
        nd = nd + 1
        local d = deep[nd]
        if not d then d = {}; deep[nd] = d end
        d.cid, d.x, d.y, d.z, d.s = cid, x, y, z, rest - z
      end
    end
  end
  if nd > REP.maxBodyNodes then
    for k = nd + 1, #deep do deep[k].s = -math.huge end
    table.sort(deep, function(a, b) return a.s > b.s end)
  end
  for k = 1, min(nd, REP.maxBodyNodes) do
    local d = deep[k]
    nparts[#nparts + 1] = sfmt('%d,%s,%s,%s', d.cid, fmtNum(d.x), fmtNum(d.y), fmtNum(d.z))
  end
  -- hull triangles with a corner under the undisturbed surface or up to candidateMargin above
  -- it, where the berms stand (same rate as the nodes)
  local tparts = {}
  if ncandNow > 0 then
    for k = 1, ncandTri do
      local ti = candTri[k]
      if not obj:isTriangleBroken(triSrc[ti]) then
        local p1, p2, p3 = obj:getNodePosition(triA[ti]), obj:getNodePosition(triB[ti]), obj:getNodePosition(triC[ti])
        local x1, y1, z1 = op.x + p1.x, op.y + p1.y, op.z + p1.z
        local x2, y2, z2 = op.x + p2.x, op.y + p2.y, op.z + p2.z
        local x3, y3, z3 = op.x + p3.x, op.y + p3.y, op.z + p3.z
        local lx, ly, lz = x1, y1, z1
        if z2 < lz then lx, ly, lz = x2, y2, z2 end
        if z3 < lz then lx, ly, lz = x3, y3, z3 end
        local rest = sample(lx, ly)
        if rest and lz < rest + (REP.candidateMargin or 0.15) and isFinite(x1 + y1 + z1 + x2 + y2 + z2 + x3 + y3 + z3) then
          tparts[#tparts + 1] = sfmt('%d,%s,%s,%s,%s,%s,%s,%s,%s,%s', ti, fmtNum(x1), fmtNum(y1), fmtNum(z1),
            fmtNum(x2), fmtNum(y2), fmtNum(z2), fmtNum(x3), fmtNum(y3), fmtNum(z3))
        end
      end
    end
  end
  if #wparts == 0 and #nparts == 0 and #tparts == 0 then return end
  obj:queueGameEngineLua(sfmt('if deepnode_main then deepnode_main.onMudReport(%d,{%s},{%s},{%s}) end',
    vid, table.concat(wparts, ','), table.concat(nparts, ','), table.concat(tparts, ',')))
end

-- Water on the tyres: share of tread nodes under water (0..1), hub under water = 1.
-- Sent when a wheel's value changes by more than 0.1 (GE washes the mud off), and the
-- whole state again every waterResend checks while any wheel is wet or after a reset.
local waterTick, waterForce = 0, true
local function checkWater()
  local parts = nil
  waterTick = waterTick + 1
  local all = waterForce                -- after a reset: every wheel
  local resendWet = waterTick % 10 == 0 -- every 10th check: every wet wheel again
  waterForce = false
  for i, w in ipairs(wheelList) do
    local f = 0
    if not w.wd.isBroken then
      if obj:inWater(w.n1) or obj:inWater(w.n2) then
        f = 1
      else
        local n, wet = 0, 0
        local tn = w.treadNodes
        local step = max(1, floor(#tn / 8)) -- 8 samples around the tread are plenty
        for k = 1, #tn, step do
          n = n + 1
          if obj:inWater(tn[k]) then wet = wet + 1 end
        end
        if n > 0 then f = wet / n end
      end
    end
    if all or (resendWet and f > 0) or abs(f - (w.water or 0)) > 0.1 or (f == 0 and (w.water or 0) ~= 0) then
      w.water = f
      parts = parts or {}
      parts[#parts + 1] = sfmt('%d,%.2f', i, f)
    end
  end
  if parts then
    obj:queueGameEngineLua(sfmt('if deepnode_main then deepnode_main.onWheelWater(%d,{%s}) end', vid, table.concat(parts, ',')))
  end
end

local function sendStats()
  obj:queueGameEngineLua(sfmt('if deepnode_main then deepnode_main.onVehicleStats(%d,%d,%d,%d,%.0f,%d,%d) end',
    vid, wheelsInMud, ncand, tileCount, collectgarbage('count'), lod, #hullNodes))
end

-------------------------------------------------------------------------------
-- interface for GE
-------------------------------------------------------------------------------
function M.configure(p)
  if type(p) ~= 'table' or type(p.ter) ~= 'table' then return end
  ter = p.ter
  ter.key = ter.key or 65536
  REP = p.report or { rateHz = 30, maxBodyNodes = 24, boxHz = 10 }
  DU = p.dually or { enabled = true, autoRatio = 1.05, gap = 0.04 }
  lod = max(1, floor(tonumber(p.lod) or 1))
  vid = obj:getID()
  tiles = {}
  tileCount = 0
  ncand = 0
  collectWheels()
  collectNodes()
  collectTris()
  clustersDirty, clusterAge = true, HULL_GAP
  lastBox = nil
  configured = true
  sendWheelDefs()
  sendBox(true)
end

function M.setTile(key, gx0, gy0, rest, depth)
  if not ter or type(rest) ~= 'table' or type(depth) ~= 'table' then return end
  local W = ter.ts + 1
  if #rest < W * W or #depth < W * W then return end
  if not tiles[key] then tileCount = tileCount + 1 end
  tiles[key] = { r = rest, d = depth, gx0 = gx0, gy0 = gy0 }
end

function M.dropTile(key)
  if tiles[key] then
    tiles[key] = nil
    tileCount = tileCount - 1
    if tileCount <= 0 then tileCount = 0; ncand = 0 end
  end
end
function M.dropAllTiles() tiles = {}; tileCount = 0; ncand = 0 end
function M.setLod(k) lod = max(1, floor(tonumber(k) or 1)) end

-- Heavy physics rut guide: lateral force per wheel from GE (N, along the axle node1 ->
-- node2), from the rut walls of the mud mesh under the tyre. Applied to the two hub
-- nodes, horizontal, for each frame until it is 0.35 s old.
local guide = {}   -- [wheel list index] = force
local guideT = -1
function M.setGuide(flat)
  for k in pairs(guide) do guide[k] = nil end
  if type(flat) == 'table' then
    for k = 1, #flat - 1, 2 do
      local i, f = flat[k], flat[k + 1]
      if isFinite(i) and isFinite(f) then guide[floor(i)] = f end
    end
  end
  guideT = 0
end

-- Slick tyres (clods.grip): GE sends a grip factor per wheel from its mud coat (packed mud
-- fills the tread). It scales the tread nodes' jbeam friction coefficients, the way vanilla
-- beamstate lowers them for a deflated tyre (which then owns them: skipped here).
-- The soil's own factor (ground.grip: slip, load, tyre pressure) comes with setPlow and
-- multiplies it.
local grip = {}    -- [wheel list index] = factor applied (absent = jbeam values)
local coatG = {}   -- [wheel list index] = coat factor (absent = clean)
local soilT, soilG = {}, {} -- [wheel list index] = soil factor wanted / reached (absent = 1)
local function applyGrip(i, f)
  local w = wheelList[i]
  if not w or w.wd.isTireDeflated then grip[i] = nil; return end
  f = max(0.2, min(1.5, f))
  for _, cid in ipairs(w.treadNodes or {}) do
    local n = v.data.nodes[cid]
    local fc = n and tonumber(n.frictionCoef) or 1
    local sc = n and tonumber(n.slidingFrictionCoef) or fc
    obj:setNodeFrictionSlidingCoefs(cid, fc * f, sc * f)
  end
  grip[i] = f ~= 1 and f or nil
end
-- flat {index, factor, ...}; nil = every wheel back to its jbeam friction
function M.setGrip(flat)
  if type(flat) ~= 'table' then
    for i in pairs(grip) do applyGrip(i, 1) end
    coatG, soilT, soilG = {}, {}, {}
    return
  end
  for k = 1, #flat - 1, 2 do
    local i, f = flat[k], flat[k + 1]
    if isFinite(i) and isFinite(f) then
      i = floor(i)
      coatG[i] = f
      applyGrip(i, f * (soilG[i] or 1))
    end
  end
end

-- Mud weight (clods.mass): GE sends the cake mass per wheel (kg); it is spread over the
-- tread nodes on top of their original mass, so it weighs on the axle and sits on the
-- tyre's rim as rotating mass.
local mudMass = {} -- [wheel list index] = kg applied
local function applyMudMass(i, kg)
  local w = wheelList[i]
  if not w then mudMass[i] = nil; return end
  local tn = w.treadNodes or {}
  if #tn == 0 then return end
  local per = max(0, kg) / #tn
  for _, cid in ipairs(tn) do obj:setNodeMass(cid, obj:getOriginalNodeMass(cid) + per) end
  mudMass[i] = kg > 0 and kg or nil
end
-- flat {index, kg, ...}; nil = every wheel back to its own mass
function M.setMudMass(flat)
  if type(flat) ~= 'table' then
    for i in pairs(mudMass) do applyMudMass(i, 0) end
    return
  end
  for k = 1, #flat - 1, 2 do
    local i, kg = flat[k], flat[k + 1]
    if isFinite(i) and isFinite(kg) then applyMudMass(floor(i), kg) end
  end
end

-- Bulldozing drag (physics.plow): force sizes (N) from GE for wheels (split over the two
-- hub nodes) and chassis nodes pushing through the drawn mud. Each frame they act against
-- the vehicle's CURRENT horizontal velocity, x min(1, speed / vRef): a damper that can only
-- take energy out. (Directions sent from GE came from report positions: they lagged and
-- jittered with the suspension and shook a parked car, 2026-12-02.) Kept until the list is
-- 0.35 s old. wflat {index, N along, N sideways, soil grip factor, ...}: the sideways part (soil
-- pushed aside) acts against the velocity along the axle, x the sine of the slip angle. nflat {cid, N, ...} or nil (no body report this
-- time: the last body list stays)
local plowW, plowN = {}, {}
local plowWT, plowNT = -1, -1
local plowVRef = 0.4
local function readPairs(t, flat)
  for k = #t, 1, -1 do t[k] = nil end
  for k = 1, #flat - 1, 2 do
    local a, f = flat[k], flat[k + 1]
    if isFinite(a) and isFinite(f) and f > 0 then t[#t + 1] = floor(a); t[#t + 1] = f end
  end
end
function M.setPlow(wflat, nflat, vRef)
  if type(wflat) == 'table' then
    for k = #plowW, 1, -1 do plowW[k] = nil end
    for i in pairs(soilT) do soilT[i] = nil end
    for k = 1, #wflat - 3, 4 do
      local i, f, s, g = wflat[k], wflat[k + 1], wflat[k + 2], wflat[k + 3]
      if isFinite(i) and isFinite(f) and isFinite(s) and isFinite(g) then
        i = floor(i)
        soilT[i] = g
        if f > 0 or s > 0 then
          local n = #plowW
          plowW[n + 1], plowW[n + 2], plowW[n + 3] = i, max(0, f), max(0, s)
        end
      end
    end
    plowWT = 0
  end
  if type(nflat) == 'table' then readPairs(plowN, nflat); plowNT = 0 end
  if isFinite(vRef) and vRef > 0.05 then plowVRef = vRef end
end

-- probe: current plow force sizes (N, wheels / body) and mud mass (kg)
function M.physState()
  local fw, fs, fb, kg = 0, 0, 0, 0
  if plowWT >= 0 then for k = 2, #plowW, 3 do fw, fs = fw + plowW[k], fs + plowW[k + 1] end end
  local gs = {}
  for i = 1, #wheelList do gs[i] = sfmt('%.2f', grip[i] or 1) end
  if plowNT >= 0 then for k = 2, #plowN, 2 do fb = fb + plowN[k] end end
  for _, m in pairs(mudMass) do kg = kg + m end
  local e = electrics and electrics.values or {}
  return sfmt('plowWheels %.0f N, side %.0f N, grip %s, plowBody %.0f N (%d nodes), mudMass %.1f kg, vehMass %.0f kg | gear %s rpm %.0f thr %.2f brk %.2f ws %.1f',
    fw, fs, table.concat(gs, ' '), fb, #plowN / 2, kg, vehMass, tostring(e.gear), e.rpm or 0, e.throttle or 0, e.brake or 0, e.wheelspeed or 0)
end

local gvec = vec3()
local function applyPlow(dt)
  if plowWT >= 0 then plowWT = plowWT + dt; if plowWT > 0.35 then plowWT = -1 end end
  if plowNT >= 0 then plowNT = plowNT + dt; if plowNT > 0.35 then plowNT = -1 end end
  if plowWT < 0 and plowNT < 0 then return end
  local vel = obj:getVelocity()
  local vx, vy = vel.x, vel.y
  local sp = sqrt(vx * vx + vy * vy)
  if not (sp > 0.005) then return end
  local sum = 0
  if plowWT >= 0 then for k = 2, #plowW, 3 do sum = sum + plowW[k] + plowW[k + 1] end end
  if plowNT >= 0 then for k = 2, #plowN, 2 do sum = sum + plowN[k] end end
  -- N per (m/s): below vRef the drag is viscous (sum / vRef); held for a whole frame, so it
  -- may take at most half the speed per frame or it overshoots and shakes a light vehicle
  local c = min(1 / max(sp, plowVRef), 0.5 * max(vehMass, 100) / max(dt * sum, 1e-6))
  if plowWT >= 0 then
    for k = 1, #plowW - 2, 3 do
      local w = wheelList[plowW[k]]
      if w and not w.wd.isBroken then
        local h = -0.5 * plowW[k + 1] * c
        local fx, fy = vx * h, vy * h
        local side = plowW[k + 2]
        if side > 0 then
          local a, b = obj:getNodePosition(w.n1), obj:getNodePosition(w.n2)
          local ax, ay = b.x - a.x, b.y - a.y
          local s = -0.5 * side * c * (vx * ax + vy * ay) / max(ax * ax + ay * ay, 1e-4)
          fx, fy = fx + ax * s, fy + ay * s
        end
        gvec:set(fx, fy, 0)
        obj:applyForceVectorTime(w.n1, gvec, dt)
        obj:applyForceVectorTime(w.n2, gvec, dt)
      end
    end
  end
  if plowNT >= 0 then
    for k = 1, #plowN - 1, 2 do
      local h = -plowN[k + 1] * c
      gvec:set(vx * h, vy * h, 0)
      obj:applyForceVectorTime(plowN[k], gvec, dt)
    end
  end
end

-- soil grip factor eased towards the last one sent (0.15 s; back to 1 out of the soil), the
-- tread nodes rewritten when the total moved 0.03
local function applySoilGrip(dt)
  if plowWT < 0 then for i in pairs(soilT) do soilT[i] = nil end end
  if next(soilT) == nil and next(soilG) == nil then return end
  local e = min(1, dt / 0.15)
  for i = 1, #wheelList do
    local g, t = soilG[i] or 1, soilT[i] or 1
    g = g + (t - g) * e
    if abs(g - t) < 0.01 then g = t end
    soilG[i] = g ~= 1 and g or nil
    local f, now = g * (coatG[i] or 1), grip[i] or 1
    if abs(f - now) > 0.03 or (g == t and abs(f - now) > 0.005) then applyGrip(i, f) end
  end
end

local function applyGuide(dt)
  if guideT < 0 then return end
  guideT = guideT + dt
  if guideT > 0.35 then guideT = -1; return end
  for i, f in pairs(guide) do
    local w = wheelList[i]
    if w and f ~= 0 and not w.wd.isBroken then
      local a, b = obj:getNodePosition(w.n1), obj:getNodePosition(w.n2)
      local ax, ay = b.x - a.x, b.y - a.y
      local l = sqrt(ax * ax + ay * ay)
      if l > 0.01 then
        local h = 0.5 * f / l
        gvec:set(ax * h, ay * h, 0)
        obj:applyForceVectorTime(w.n1, gvec, dt)
        obj:applyForceVectorTime(w.n2, gvec, dt)
      end
    end
  end
end

local function updateGFX(dt)
  if not configured then return end
  applyPlow(dt)
  applySoilGrip(dt)
  applyGuide(dt)
  accStats = accStats + dt
  if accStats >= 1 then
    accStats = 0
    sendStats()
  end
  -- the box is needed before the vehicle reaches the mud: GE activates tiles from it
  clusterAge = clusterAge + dt
  accBox = accBox + dt
  if accBox >= lod / (REP.boxHz or 10) then
    accBox = 0
    sendBox(false)
  end
  accWater = accWater + dt
  if accWater >= 1 / (REP.waterHz or 5) then
    accWater = 0
    checkWater()
  end
  if tileCount == 0 then wheelsInMud = 0; return end
  accCand = accCand + dt
  if accCand >= lod / (REP.candidateHz or 10) then
    accCand = 0
    refreshCandidates()
  end
  accReport = accReport + dt
  if accReport >= lod / REP.rateHz then
    accReport = 0
    sendReport()
  end
end

local function onBeamBroke()
  clustersDirty = true
end

local function onReset()
  M.setGrip(nil) -- GE resends from the fresh (clean) coat
  M.setMudMass(nil)
  plowWT, plowNT = -1, -1
  ncand = 0
  ncandTri = 0
  guideT = -1
  waterForce = true -- new wheel tables start dry: send the real state once
  if not configured then return end -- reset while the mod starts: no REP yet, an error disables the vehicle
  -- each vehicle on its own report phase: trucks reset together reported in the same GE
  -- frame (8 reports, ~4 ms, every 4th frame: bench stutter, 2026-11-09)
  local ph = (obj:getId() * 0.618034) % 1
  accCand, accReport = ph * lod / (REP.candidateHz or 10), ph * lod / REP.rateHz
  accBox = ph * lod / (REP.boxHz or 10)
  collectWheels()
  collectNodes()
  collectTris()
  clustersDirty, clusterAge = true, HULL_GAP
  lastBox = nil
  sendWheelDefs()
  sendBox(true)
end

M.updateGFX = updateGFX
M.onReset = onReset
M.onExtensionUnloaded = function() M.setGrip(nil); M.setMudMass(nil) end
M.onBeamBroke = onBeamBroke

return M
