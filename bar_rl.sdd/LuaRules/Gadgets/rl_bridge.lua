function gadget:GetInfo()
  return {
    name = "RL_Bridge_Gadget", desc = "v7 3-Lane Strategic MaskablePPO Bridge",
    author = "BAR-RL", date = "2026", license = "MIT", layer = 0, enabled = true
  }
end

if gadgetHandler:IsSyncedCode() then
  local mapX, mapZ = Game.mapSizeX, Game.mapSizeZ
  local gameOver, winningAlly = false, -1
  local MAX_TOKENS = 10.0
  local metalSpots = {}
  local teams = {}
  local matchStarted = false
  local isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
  local lastDemoAct = 0

  local function getTeamCtx(tID)
    if not teams[tID] then
      teams[tID] = {
        id = tID, apmTokens = 4.0,
        homeX = mapX * 0.2, homeZ = mapZ * 0.2,
        enemyX = mapX * 0.8, enemyZ = mapZ * 0.8,
        enemyBaseX = mapX * 0.8, enemyBaseZ = mapZ * 0.8,
        enemyBaseConfirmed = false,
        farmX = nil, farmZ = nil,
        unitDefMap = {}, builderPos = {}, pendingMexSpots = {},
        laneDamageFrame = {0, 0, 0}, lastDamageFrame = -999,
        lastAct = 0, wastedAct = 0, active = (tID == 0),
        enemyAirSeen = false, t2BundlesQueued = 0, unitRole = {}
      }
    end
    return teams[tID]
  end

  local function getLaneIdx(ctx, wx, wz)
    local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
    local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
    local fx, fz = dx / len, dz / len
    local rx, rz = -fz, fx -- right-hand perpendicular vector
    local cross = (wx - ctx.homeX) * rx + (wz - ctx.homeZ) * rz
    local halfWidth = math.min(mapX, mapZ) * 0.16
    if cross < -halfWidth then return 1 end -- Left lane
    if cross > halfWidth then return 3 end  -- Right lane
    return 2                                -- Center lane
  end

  local function getUnitRole(def)
    if not def then return "raider" end
    if def.canFly then return "air" end
    if (def.techLevel or 1) >= 2 then return "t2" end
    if (def.maxWeaponRange or 0) >= 420 then return "skirm" end
    if (def.speed or 0) >= 85 then return "raider" end
    return "riot_assault"
  end

  local function resolveDefs(ctx)
    local side = select(5, Spring.GetTeamInfo(ctx.id)) or "armada"
    local prefix = (side:lower():find("cortex")) and "cor" or "arm"
    local isArm = (prefix == "arm")
    local names = {
      mex = prefix .. "mex", solar = prefix .. "solar", advsolar = prefix .. "advsol", wind = prefix .. "win",
      nano = prefix .. "nanotc", llt = prefix .. "llt", hlt = prefix .. "hlt", radar = prefix .. "rad",
      converter = prefix .. "makr", converter_t2 = prefix .. "mmkr",
      lab1 = prefix .. "lab", lab2 = prefix .. "alab", airlab = prefix .. "ap",
      t2_mex = prefix .. "moho", fusion = prefix .. "fus", con1 = prefix .. "ck", con2 = prefix .. "ack",
      assist_bot = isArm and "armfark" or "corfast",
      scout = isArm and "armflea" or "corak", raider = isArm and "armpw" or "corak",
      riot = isArm and "armham" or "corthud", assault = isArm and "armwar" or "corstorm",
      skirm = isArm and "armrock" or "corstorm", aa = isArm and "armjeth" or "corcrash",
      rez = isArm and "armrectr" or "cornecro",
      t2_brawler = isArm and "armzeus" or "corcan", t2_skirm = isArm and "armfido" or "cormort",
      t2_sniper = isArm and "armsnipe" or "corhrk",
      air_scout = isArm and "armpeep" or "corfink", air_fighter = isArm and "armfig" or "corveng",
      air_bomber = isArm and "armthund" or "corshad"
    }
    for k, uName in pairs(names) do
      if UnitDefNames[uName] then ctx.unitDefMap[k] = UnitDefNames[uName].id end
    end
  end
  local function scanMetalSpots()
    metalSpots = {}
    local rawSpots = (GG and GG.metalSpots) or (WG and WG.metalSpots)
    if rawSpots and #rawSpots > 0 then
      for _, s in ipairs(rawSpots) do
        if s.x and s.z then metalSpots[#metalSpots + 1] = {x = s.x, z = s.z} end
      end
    end
    if #metalSpots == 0 then
      local sq = Game.metalMapSquareSize or 16
      for mx = 0, math.floor(mapX / sq) - 1 do
        for mz = 0, math.floor(mapZ / sq) - 1 do
          local wx, wz = mx * sq + sq * 0.5, mz * sq + sq * 0.5
          if (Spring.GetMetalAmount(mx, mz) or 0) > 0 then
            local close = false
            for _, s in ipairs(metalSpots) do
              if (s.x - wx)^2 + (s.z - wz)^2 < 120^2 then close = true break end
            end
            if not close then metalSpots[#metalSpots + 1] = {x = wx, z = wz} end
          end
        end
      end
    end
  end

  local function findFactory(ctx, tier)
    local targetDef = (tier == 2 and ctx.unitDefMap.lab2) or (tier == "air" and ctx.unitDefMap.airlab) or ctx.unitDefMap.lab1
    if not targetDef then return nil end
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(uID) == targetDef then return uID end
    end
    return nil
  end

  local function getFactoryQueueLen(facID, filterDefID)
    if not facID then return 999 end
    local bq = Spring.GetFullBuildQueue and Spring.GetFullBuildQueue(facID)
    if not bq then return 0 end
    local total = 0
    for _, entry in ipairs(bq) do
      for uDefID, count in pairs(entry) do
        if not filterDefID or uDefID == filterDefID then total = total + count end
      end
    end
    return total
  end

  local function hasBuildingClearance(ctx, buildDefID, px, pz, pad)
    local bDef = UnitDefs[buildDefID or -1]
    if not bDef then return true end
    local hx, hz = ((bDef.xsize or 4) * 4) + pad, ((bDef.zsize or 4) * 4) + pad
    if buildDefID ~= ctx.unitDefMap.mex and buildDefID ~= ctx.unitDefMap.t2_mex then
      if #metalSpots == 0 then scanMetalSpots() end
      local minMexClearSq = (math.max(hx, hz) + 64)^2
      for _, s in ipairs(metalSpots) do
        if (px - s.x)^2 + (pz - s.z)^2 < minMexClearSq then return false end
      end
    end
    for _, uID in ipairs(Spring.GetUnitsInCylinder(px, pz, math.max(hx, hz) + 128, ctx.id)) do
      local uDef = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      if uDef and uDef.isBuilding then
        local ux, _, uz = Spring.GetUnitPosition(uID)
        if ux and math.abs(px - ux) < (hx + (uDef.xsize or 4) * 4) and math.abs(pz - uz) < (hz + (uDef.zsize or 4) * 4) then
          return false
        end
      end
    end
    return true
  end

  local function getEnergyFarmAnchor(ctx)
    if ctx.farmX and ctx.farmZ then return ctx.farmX, ctx.farmZ end
    local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
    local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
    local fx, fz = dx / len, dz / len
    local px, pz = -fz, fx
    ctx.farmX = math.max(180, math.min(mapX - 180, ctx.homeX - fx * 220 + px * 260))
    ctx.farmZ = math.max(180, math.min(mapZ - 180, ctx.homeZ - fz * 220 + pz * 260))
    return ctx.farmX, ctx.farmZ
  end
  local function isGuardingOnly(uID)
    local q = Spring.GetUnitCommands(uID, 4)
    if not q or #q == 0 then return false end
    local hasGuard = false
    for _, cmd in ipairs(q) do
      if cmd.id < 0 then return false end
      if cmd.id == CMD.GUARD or cmd.id == CMD.REPAIR then hasGuard = true end
    end
    return hasGuard
  end

  local function findBuilder(ctx, preferT2, maxQ, preferCom, ax, az, allowBaseCon)
    local bestUnit, bestScore, bestGuarding = nil, 1e18, false
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      if dID ~= ctx.unitDefMap.assist_bot and (allowBaseCon ~= false or uID ~= ctx.baseConID) and def and def.isBuilder and not def.isFactory and not def.isBuilding and def.canMove and not def.canResurrect then
        local isCom = def.customParams and def.customParams.iscommander
        if not (preferT2 and (def.techLevel or 1) < 2) then
          local guarding = isGuardingOnly(uID)
          local q = Spring.GetUnitCommands(uID, 5)
          local qLen = guarding and 0 or ((q and #q) or 0)
          if not guarding and Spring.GetUnitIsBuilding(uID) then qLen = qLen + 1 end
          local ux, _, uz = Spring.GetUnitPosition(uID)
          local distPen = (ax and az and ux) and (math.sqrt((ux - ax)^2 + (uz - az)^2) / 450.0) or 0.0
          local baseBonus = (ctx.baseConID == uID and allowBaseCon ~= false) and -0.4 or 0.0
          local score = qLen + distPen + baseBonus + (preferCom and (isCom and 0.0 or 0.5) or (isCom and 0.5 or 0.0))
          if qLen < (maxQ or 3) and score < bestScore then
            bestScore, bestUnit, bestGuarding = score, uID, guarding
          end
        end
      end
    end
    return bestUnit, (bestScore >= 1.0), bestGuarding
  end


  local function placeAtAnchor(ctx, buildDefID, ax, az, maxR, step, pad, preferT2, preferCom, overrideOpts)
    if not buildDefID then return false end
    local builder, isBusy, isGuarding = findBuilder(ctx, preferT2, 3, preferCom, ax, az)
    if not builder then return false end
    if isGuarding then Spring.GiveOrderToUnit(builder, CMD.STOP, {}, {}) end
    local opts = overrideOpts or ((isBusy and not isGuarding) and {"shift"} or {})
    local uxNow, _, uzNow = Spring.GetUnitPosition(builder)
    local bDefObj = UnitDefs[Spring.GetUnitDefID(builder) or -1]
    local isCom = bDefObj and bDefObj.customParams and bDefObj.customParams.iscommander
    local minClearSq = isCom and 128^2 or 64^2
    local spots = {}
    for dx = -maxR, maxR, step do
      for dz = -maxR, maxR, step do
        local dSq = dx * dx + dz * dz
        if dSq >= 48^2 and dSq <= maxR^2 then spots[#spots + 1] = {tx = ax + dx, tz = az + dz, d = dSq} end
      end
    end
    table.sort(spots, function(a, b) return a.d < b.d end)
    for _, sp in ipairs(spots) do
      local px, py, pz = Spring.Pos2BuildPos(buildDefID, math.max(64, math.min(mapX - 64, sp.tx)), 0, math.max(64, math.min(mapZ - 64, sp.tz)))
      local clearOfSelf = (not uxNow) or (((px - uxNow)^2 + (pz - uzNow)^2) >= minClearSq)
      if px and clearOfSelf and hasBuildingClearance(ctx, buildDefID, px, pz, pad) and Spring.TestBuildOrder(buildDefID, px, py, pz, 0) > 0 then
        Spring.GiveOrderToUnit(builder, -buildDefID, {px, py, pz, 0}, opts)
        return true
      end
    end
    return false
  end

  local function updateDynamicEnemyBase(ctx)
    local bestX, bestZ, bestD, found = nil, nil, math.huge, false
    for _, uID in ipairs(Spring.GetAllUnits()) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
        local los = Spring.GetUnitLosState(uID, ctx.id)
        local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
        if los and (los.los or los.prevLos) and def and def.isFactory then
          local ex, _, ez = Spring.GetUnitPosition(uID)
          if ex and ez then
            local d = (ex - ctx.homeX)^2 + (ez - ctx.homeZ)^2
            if d < bestD then bestD, bestX, bestZ, found = d, ex, ez, true end
          end
        end
      end
    end
    if found then
      ctx.enemyBaseX, ctx.enemyBaseZ, ctx.enemyBaseConfirmed = bestX, bestZ, true
    else
      ctx.enemyBaseX, ctx.enemyBaseZ, ctx.enemyBaseConfirmed = ctx.enemyX, ctx.enemyZ, false
    end
  end

  local function hasTurretOrComNear(ctx, cx, cz, radius)
    for _, uID in ipairs(Spring.GetUnitsInCylinder(cx, cz, radius)) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
        local los = Spring.GetUnitLosState(uID, ctx.id)
        if los and (los.los or los.radar or los.prevLos) then
          local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
          local isTurret = def and def.isBuilding and def.weapons and #def.weapons > 0
          local isCom = def and def.customParams and def.customParams.iscommander
          if isTurret or isCom then
            local tx, _, tz = Spring.GetUnitPosition(uID)
            return true, tx, tz, uID, (isCom == true)
          end
        end
      end
    end
    return false, nil, nil, nil, false
  end
  local function getCombatUnits(ctx)
    local army = {}
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      if def and not def.isBuilding and not def.isBuilder and not def.canResurrect and not (def.customParams and def.customParams.iscommander) and def.canMove then
        army[#army + 1] = uID
      end
    end
    return army
  end

  local function getPathDistance(builder, tx, tz, startX, startZ)
    local bx, by, bz = Spring.GetUnitPosition(builder)
    if startX and startZ then bx, bz, by = startX, startZ, Spring.GetGroundHeight(startX, startZ) or 0 end
    if not bx then return 0 end
    local straight = math.sqrt((tx - bx)^2 + (tz - bz)^2)
    if not Spring.RequestPath then return straight end
    local defID = Spring.GetUnitDefID(builder)
    local moveID = defID and UnitDefs[defID] and UnitDefs[defID].moveDef and UnitDefs[defID].moveDef.id
    if not moveID then return straight end
    local path = Spring.RequestPath(moveID, bx, by, bz, tx, Spring.GetGroundHeight(tx, tz) or 0, tz, 48)
    local pts = path and path.GetPathWayPoints and path:GetPathWayPoints()
    if not pts or #pts < 2 then return straight end
    local last = pts[#pts]
    if last and ((last[1] - tx)^2 + (last[3] - tz)^2) > 160^2 then return math.huge end
    local total = 0
    for i = 2, #pts do
      total = total + math.sqrt((pts[i][1] - pts[i - 1][1])^2 + (pts[i][3] - pts[i - 1][3])^2)
    end
    return total
  end

  local function snapWalkablePos(defID, wx, wz)
    wx, wz = math.max(80, math.min(mapX - 80, wx)), math.max(80, math.min(mapZ - 80, wz))
    local wy = Spring.GetGroundHeight(wx, wz) or 0
    if not defID or not Spring.TestMoveOrder or (wy >= -18 and Spring.TestMoveOrder(defID, wx, wy, wz)) then return wx, wz end
    for r = 64, 320, 64 do
      for ang = 0, math.pi * 1.75, math.pi * 0.25 do
        local cx, cz = math.max(80, math.min(mapX - 80, wx + math.cos(ang) * r)), math.max(80, math.min(mapZ - 80, wz + math.sin(ang) * r))
        local cy = Spring.GetGroundHeight(cx, cz) or 0
        if cy >= -18 and Spring.TestMoveOrder(defID, cx, cy, cz) then return cx, cz end
      end
    end
    return wx, wz
  end

  local function canUnitReachPoint(uID, tx, tz)
    return getPathDistance(uID, tx, tz) < math.huge
  end

  local function orderLaneRaid(ctx, laneIdx)
    if #metalSpots == 0 then scanMetalSpots() end
    local nowF = Spring.GetGameFrame()
    local raiders = {}
    for _, uID in ipairs(getCombatUnits(ctx)) do
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      local rec = ctx.unitRole[uID]
      local busy = rec and (rec.untilFrame or 0) > nowF
      if def and getUnitRole(def) == "raider" and not busy then raiders[#raiders + 1] = uID end
    end
    if #raiders == 0 then return false end
    local spots = {}
    for _, s in ipairs(metalSpots) do
      local dH, dE = (s.x - ctx.homeX)^2 + (s.z - ctx.homeZ)^2, (s.x - ctx.enemyX)^2 + (s.z - ctx.enemyZ)^2
      if getLaneIdx(ctx, s.x, s.z) == laneIdx and dE <= dH * 1.4 and not hasTurretOrComNear(ctx, s.x, s.z, 520) and canUnitReachPoint(raiders[1], s.x, s.z) then
        spots[#spots + 1] = {x = s.x, z = s.z, d = dH}
      end
    end
    if #spots == 0 then return false end
    table.sort(spots, function(a, b) return a.d < b.d end)
    local packSize = math.min(#raiders, 5)
    for i = 1, packSize do
      local uID = raiders[i]
      local t = (packSize == 1) and 0 or (((i - 1) / (packSize - 1)) - 0.5) * 2.0
      ctx.unitRole[uID] = {role = "raid_" .. laneIdx, untilFrame = nowF + 450}
      local prevX, prevZ = ctx.homeX, ctx.homeZ
      for j = 1, math.min(#spots, 3) do
        local sp = spots[j]
        local dx, dz = sp.x - prevX, sp.z - prevZ
        local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
        local px, pz = -dz / len, dx / len
        local wx, wz = snapWalkablePos(Spring.GetUnitDefID(uID), sp.x + px * (t * 140), sp.z + pz * (t * 140))
        Spring.GiveOrderToUnit(uID, CMD.FIGHT, {wx, Spring.GetGroundHeight(wx, wz), wz}, (j == 1) and {} or {"shift"})
        prevX, prevZ = sp.x, sp.z
      end
    end
    return true
  end

  local function orderLanePush(ctx, laneIdx, isAllIn)
    local nowF = Spring.GetGameFrame()
    local pool = {}
    for _, uID in ipairs(getCombatUnits(ctx)) do
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      local role = getUnitRole(def)
      local rec = ctx.unitRole[uID]
      local busy = rec and (rec.untilFrame or 0) > nowF
      if isAllIn or (role ~= "raider" and not busy) then pool[#pool + 1] = uID end
    end
    if #pool == 0 then return false end
    local take = math.min(#pool, isAllIn and #pool or math.max(4, math.ceil(#pool * 0.50)))
    local tx, tz = ctx.enemyBaseX, ctx.enemyBaseZ
    if not isAllIn then
      local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
      local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
      local fx, fz = dx / len, dz / len
      local rx, rz = -fz, fx
      local sideOff = (laneIdx == 1 and -1 or (laneIdx == 3 and 1 or 0)) * (math.min(mapX, mapZ) * 0.28)
      tx = math.max(120, math.min(mapX - 120, ctx.homeX + fx * (len * 0.65) + rx * sideOff))
      tz = math.max(120, math.min(mapZ - 120, ctx.homeZ + fz * (len * 0.65) + rz * sideOff))
    end
    local bdx, bdz = ctx.enemyBaseX - ctx.homeX, ctx.enemyBaseZ - ctx.homeZ
    local bLen = math.max(math.sqrt(bdx * bdx + bdz * bdz), 1)
    local fx, fz = bdx / bLen, bdz / bLen
    local px, pz = -fz, fx
    local lineHalfWidth = math.min(680, 180 + take * 36)
    local dur = isAllIn and 750 or 450
    for i = 1, take do
      local uID = pool[i]
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      local role = getUnitRole(def)
      local t = (take == 1) and 0 or (((i - 1) / (take - 1)) - 0.5) * 2.0
      ctx.unitRole[uID] = {role = isAllIn and "allin" or ("push_" .. laneIdx), untilFrame = nowF + dur}
      local curveBack = (t * t) * 50 + (role == "skirm" and 280 or 0)
      local rawX = math.max(100, math.min(mapX - 100, tx + px * (t * lineHalfWidth) - fx * curveBack))
      local rawZ = math.max(100, math.min(mapZ - 100, tz + pz * (t * lineHalfWidth) - fz * curveBack))
      local wx, wz = snapWalkablePos(Spring.GetUnitDefID(uID), rawX, rawZ)
      Spring.GiveOrderToUnit(uID, CMD.FIGHT, {wx, Spring.GetGroundHeight(wx, wz), wz}, {})
    end
    return true
  end
  local function computeActionMask(ctx)
    local mask = {}
    for i = 1, 21 do mask[i] = 0 end
    mask[1] = 1 -- Act 0: Wait / Save always legal
    if ctx.apmTokens < 1.0 then return mask end

    local uMap = ctx.unitDefMap
    local mCur, mStor, mPull, mInc = Spring.GetTeamResources(ctx.id, "metal")
    local eCur, eStor, ePull, eInc = Spring.GetTeamResources(ctx.id, "energy")
    local mRatio, eRatio = mCur / math.max(mStor, 1), eCur / math.max(eStor, 1)
    local f1, f2, fAir = findFactory(ctx, 1), findFactory(ctx, 2), findFactory(ctx, "air")

    if findBuilder(ctx, true, 3) or findBuilder(ctx, false, 3) then mask[2] = 1 end -- Act 1: Expand Mex

    local starterE, advE = 0, 0
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      if dID == uMap.wind or dID == uMap.solar then starterE = starterE + 1
      elseif dID == uMap.advsolar then advE = advE + 1 end
    end
    local maxPreLabE = ((Game.windMax or 0) > 12) and 5 or 2
    local preLabCapped = (not f1) and ((starterE + advE) >= maxPreLabE)
    local advCapped = (eInc >= 200.0) and (advE >= 4) and (not f2) and (not fAir)
    if (not preLabCapped) and (not advCapped) and (eRatio < 0.75 or eInc < ePull + 45) then
      mask[3] = 1 -- Act 2: Build Energy
    end

    local hasCompletedNano = false
    if uMap.nano then
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        if Spring.GetUnitDefID(uID) == uMap.nano then
          local _, _, _, _, prog = Spring.GetUnitHealth(uID)
          if not prog or prog >= 1.0 then hasCompletedNano = true break end
        end
      end
    end
    if (f1 and uMap.nano and (mRatio > 0.45 or mInc >= 12.0) and mInc > mPull + 2.0) or (f1 and eRatio > 0.70 and eInc > ePull + 25) then
      mask[4] = 1 -- Act 3: Build Nano / Converter
    end
    if (not f1 and starterE >= 1) or (f1 and not f2 and mInc >= 14.0 and eInc >= 240.0) then
      mask[5] = 1 -- Act 4: Build / Upgrade Lab (T1 -> T2)
    end
    if f1 and not fAir and uMap.airlab and hasCompletedNano and mInc >= 12.0 and eInc >= 200.0 then
      mask[6] = 1 -- Act 5: Build Aircraft Plant near Nano
    end
    local radCnt, hasUnprotectedMex = 0, false
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      if dID == uMap.radar then radCnt = radCnt + 1
      elseif dID == uMap.mex and uMap.llt and not hasUnprotectedMex then
        local mx, _, mz = Spring.GetUnitPosition(uID)
        local hasTurret = false
        for _, nID in ipairs(Spring.GetUnitsInCylinder(mx, mz, 360, ctx.id)) do
          local nDef = Spring.GetUnitDefID(nID)
          if nDef == uMap.llt or nDef == uMap.hlt then hasTurret = true break end
        end
        if not hasTurret then hasUnprotectedMex = true end
      end
    end
    if f1 and mInc >= 6.0 and (hasUnprotectedMex or radCnt < 3) and findBuilder(ctx, false, 3) then
      mask[7] = 1 -- Act 6: Fortify Mexes & Radar (LLTs on undefended Mexes + max 3 radars)
    end

    local rezCnt, t1Cons, t2Cons = 0, 0, 0
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      if dID == uMap.rez then rezCnt = rezCnt + 1
      elseif dID == uMap.con1 then t1Cons = t1Cons + 1
      elseif dID == uMap.con2 then t2Cons = t2Cons + 1 end
    end
    if rezCnt >= 1 then mask[8] = 1 end -- Act 7: Rez / Reclaim

    local f1Open = f1 and (getFactoryQueueLen(f1) < 5)
    if f1Open then
      if uMap.raider then mask[9] = 1 end -- Act 8: Queue Raiders
      if mInc >= 10.0 and (uMap.assault or uMap.skirm) then mask[10] = 1 end -- Act 9: Queue Mainline T1
    end
    local qCon1 = f1 and uMap.con1 and getFactoryQueueLen(f1, uMap.con1) or 0
    local qCon2 = f2 and uMap.con2 and getFactoryQueueLen(f2, uMap.con2) or 0
    local qRez = f1 and uMap.rez and getFactoryQueueLen(f1, uMap.rez) or 0
    local totCons = t1Cons + t2Cons + qCon1 + qCon2
    local totRez = rezCnt + qRez
    local needCon1 = f1Open and uMap.con1 and qCon1 == 0 and totCons < 4 and mInc >= totCons * 3.5
    local needRez = f1Open and uMap.rez and qRez == 0 and totRez < 2 and totCons >= 2 and mInc >= 6.0
    local f2Idle = f2 and (not Spring.GetUnitIsBuilding(f2)) and (getFactoryQueueLen(f2) == 0)
    if (f2Idle and uMap.con2 and ctx.t2BundlesQueued < 1 and (t2Cons + qCon2) == 0) or needCon1 or needRez then
      mask[11] = 1 -- Act 10: Queue Constructor / Rez
    end
    local bundlePending = f2 and (ctx.t2BundlesQueued >= 1) and (t2Cons == 0) and (Spring.GetUnitIsBuilding(f2) ~= nil or getFactoryQueueLen(f2) > 0)
    if f2 and not bundlePending and getFactoryQueueLen(f2) < 5 then mask[12] = 1 end -- Act 11: Queue T2 Combat
    if fAir and getFactoryQueueLen(fAir) < 5 then mask[13] = 1 end -- Act 12: Queue Aircraft

    local combatAll = getCombatUnits(ctx)
    local raiders, mainArmy, sampleGround, sampleRaider = 0, 0, nil, nil
    for _, uID in ipairs(combatAll) do
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      local r = getUnitRole(def)
      if def and not def.canFly then
        if not sampleGround then sampleGround = uID end
        if r == "raider" and not sampleRaider then sampleRaider = uID end
      end
      if r == "raider" then raiders = raiders + 1 else mainArmy = mainArmy + 1 end
    end
    local dxM, dzM = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
    local lenM = math.max(math.sqrt(dxM * dxM + dzM * dzM), 1)
    local fxM, fzM, rxM, rzM = dxM / lenM, dzM / lenM, -dzM / lenM, dxM / lenM
    for i = 1, 3 do
      local off = (i == 1 and -1 or (i == 3 and 1 or 0)) * (math.min(mapX, mapZ) * 0.28)
      local mx = math.max(80, math.min(mapX - 80, ctx.homeX + fxM * (lenM * 0.55) + rxM * off))
      local mz = math.max(80, math.min(mapZ - 80, ctx.homeZ + fzM * (lenM * 0.55) + rzM * off))
      local _, ny = Spring.GetGroundNormal(mx, mz)
      local passable = ((Spring.GetGroundHeight(mx, mz) or 0) >= -18 and (1.0 - (ny or 1.0)) <= 0.50)
      if passable and sampleGround and not canUnitReachPoint(sampleGround, mx, mz) then passable = false end
      if passable then
        if raiders >= 1 and (not sampleRaider or canUnitReachPoint(sampleRaider, mx, mz)) then mask[13 + i] = 1 end
        if mainArmy >= 2 then mask[16 + i] = 1 end
      end
    end
    local bdx, bdz = ctx.enemyBaseX - ctx.homeX, ctx.enemyBaseZ - ctx.homeZ
    local bLen = math.max(math.sqrt(bdx * bdx + bdz * bdz), 1)
    local fx, fz = bdx / bLen, bdz / bLen
    local frontProj, leadX, leadZ = 650, ctx.homeX + fx * 650, ctx.homeZ + fz * 650
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      local isCon = def and def.isBuilder and not def.isFactory and not (def.customParams and def.customParams.iscommander)
      if dID == uMap.mex or dID == uMap.t2_mex or isCon then
        local ux, _, uz = Spring.GetUnitPosition(uID)
        if ux then
          local p = (ux - ctx.homeX) * fx + (uz - ctx.homeZ) * fz
          if p > frontProj then frontProj, leadX, leadZ = p, ux, uz end
        end
      end
    end
    local needDefend = false
    for _, uID in ipairs(getCombatUnits(ctx)) do
      local hp, maxHp = Spring.GetUnitHealth(uID)
      if hp and maxHp and (hp / maxHp) < 0.50 then needDefend = true break end
    end
    if not needDefend then
      for _, eID in ipairs(Spring.GetAllUnits()) do
        local eTeam = Spring.GetUnitTeam(eID)
        if eTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, eTeam) then
          local los = Spring.GetUnitLosState(eID, ctx.id)
          if los and (los.los or los.radar) then
            local ex, _, ez = Spring.GetUnitPosition(eID)
            if ex and ((ex - ctx.homeX) * fx + (ez - ctx.homeZ) * fz) <= (frontProj + 400) then
              needDefend = true; break
            end
          end
        end
      end
    end
    local canAllIn = ((raiders + mainArmy) >= 10) and (not needDefend) and (not sampleGround or canUnitReachPoint(sampleGround, ctx.enemyBaseX, ctx.enemyBaseZ))
    if canAllIn then mask[20] = 1 end -- Act 19: All-In Enemy Base
    if (raiders + mainArmy) >= 1 and needDefend then mask[21] = 1 end -- Act 20: Defend & Retreat Wounded
    return mask
  end


  local function getBuilderAnchorPos(ctx, builder)
    local q = Spring.GetUnitCommands(builder, 10)
    if q and #q > 0 then
      for i = #q, 1, -1 do
        local cmd = q[i]
        if cmd and cmd.id ~= CMD.GUARD and cmd.params then
          if #cmd.params >= 3 then
            return cmd.params[1], cmd.params[3]
          elseif #cmd.params == 1 and Spring.ValidUnitID(cmd.params[1]) then
            local tx, _, tz = Spring.GetUnitPosition(cmd.params[1])
            if tx and tz then return tx, tz end
          end
        end
      end
    end
    local bx, _, bz = Spring.GetUnitPosition(builder)
    return bx or ctx.homeX, bz or ctx.homeZ
  end

  local function buildSingleMex(ctx)
    if #metalSpots == 0 then scanMetalSpots() end
    local builder, isBusy, isGuarding = findBuilder(ctx, false, 4, false, nil, nil, false)
    if not builder then builder, isBusy, isGuarding = findBuilder(ctx, false, 4, false, nil, nil, true) end
    if not builder or not ctx.unitDefMap.mex then return false end
    local bDef = UnitDefs[Spring.GetUnitDefID(builder) or -1]
    local isCom = bDef and bDef.customParams and bDef.customParams.iscommander
    local bx, bz = getBuilderAnchorPos(ctx, builder)
    local shortlist = {}
    for idx, s in ipairs(metalSpots) do
      local dHomeSq = (s.x - ctx.homeX)^2 + (s.z - ctx.homeZ)^2
      local isBaseCon = (ctx.baseConID == builder)
      local withinComLeash = ((not isCom) or (dHomeSq <= 420^2)) and ((not isBaseCon) or (dHomeSq <= 550^2))
      if withinComLeash and (ctx.pendingMexSpots[idx] or 0) <= Spring.GetGameFrame() and (Spring.GetGroundHeight(s.x, s.z) or 0) >= -18 then
        local hasBldg = false
        for _, uID in ipairs(Spring.GetUnitsInCylinder(s.x, s.z, 64, ctx.id)) do
          local uDef = UnitDefs[Spring.GetUnitDefID(uID) or -1]
          if uDef and uDef.isBuilding then hasBldg = true break end
        end
        if not hasBldg and not hasTurretOrComNear(ctx, s.x, s.z, 420) then
          shortlist[#shortlist + 1] = {s = s, idx = idx, d = (s.x - bx)^2 + (s.z - bz)^2}
        end
      end
    end
    table.sort(shortlist, function(a, b) return a.d < b.d end)
    local bestS, bestPathD, bestIdx = nil, math.huge, nil
    for i = 1, math.min(#shortlist, 10) do
      local item = shortlist[i]
      local px, py, pz = Spring.Pos2BuildPos(ctx.unitDefMap.mex, item.s.x, 0, item.s.z)
      if px and Spring.TestBuildOrder(ctx.unitDefMap.mex, px, py, pz, 0) > 0 then
        local pd = getPathDistance(builder, px, pz, bx, bz)
        if pd < bestPathD then bestPathD, bestS, bestIdx = pd, {px = px, py = py, pz = pz}, item.idx end
      end
    end
    if not bestS then return false end
    if isGuarding then Spring.GiveOrderToUnit(builder, CMD.STOP, {}, {}) end
    ctx.pendingMexSpots[bestIdx] = Spring.GetGameFrame() + 1200
    Spring.GiveOrderToUnit(builder, -ctx.unitDefMap.mex, {bestS.px, bestS.py, bestS.pz, 0}, (isBusy and not isGuarding) and {"shift"} or {})
    return true
  end

  local function buildBestMex(ctx)
    local built = 0
    for _ = 1, 3 do
      if buildSingleMex(ctx) then built = built + 1 else break end
    end
    return built > 0
  end

  local function executeAction(ctx, act)
    local uMap = ctx.unitDefMap
    local f1, f2, fAir = findFactory(ctx, 1), findFactory(ctx, 2), findFactory(ctx, "air")
    local _, _, _, mInc = Spring.GetTeamResources(ctx.id, "metal")
    local _, _, _, eInc = Spring.GetTeamResources(ctx.id, "energy")
    if act == 0 then return true
    elseif act == 1 then return buildBestMex(ctx)
    elseif act == 2 then
      local eCur, eStor, ePull = Spring.GetTeamResources(ctx.id, "energy")
      local lowEnergy = ((eCur / math.max(eStor, 1)) < 0.30) or (eInc < ePull)
      local fx, fz = getEnergyFarmAnchor(ctx)
      if f2 and uMap.fusion and mInc >= 18.0 and eInc >= 420.0 then
        return placeAtAnchor(ctx, uMap.fusion, fx, fz, 420, 64, 56, true, false)
      elseif eInc >= 200.0 and uMap.advsolar then
        return placeAtAnchor(ctx, uMap.advsolar, fx, fz, 420, 64, 48, false, false, lowEnergy and {"alt"} or nil)
      end
      local eDef = ((Game.windMax or 0) > 12 and uMap.wind) or uMap.solar
      local ax, az = f1 and fx or ctx.homeX, f1 and fz or ctx.homeZ
      local built = 0
      for _ = 1, 2 do
        if placeAtAnchor(ctx, eDef, ax, az, 360, 48, 36, false, not f1 or lowEnergy, lowEnergy and {"alt"} or nil) then built = built + 1 else break end
      end
      return built > 0
    elseif act == 3 then
      local fx, fz = getEnergyFarmAnchor(ctx)
      local mCur, mStor, mPull = Spring.GetTeamResources(ctx.id, "metal")
      local eCur, eStor, ePull = Spring.GetTeamResources(ctx.id, "energy")
      if f1 and uMap.nano and ((mCur / math.max(mStor, 1)) > 0.45 or mInc >= 12.0) and mInc > mPull + 2.0 then
        local lx, _, lz = Spring.GetUnitPosition(f1)
        local midX, midZ = ((lx or ctx.homeX) + fx) * 0.5, ((lz or ctx.homeZ) + fz) * 0.5
        if placeAtAnchor(ctx, uMap.nano, midX, midZ, 380, 48, 28, false, false)
          or placeAtAnchor(ctx, uMap.nano, lx or ctx.homeX, lz or ctx.homeZ, 480, 48, 28, false, false) then
          return true
        end
      end
      if f1 and (eCur / math.max(eStor, 1)) > 0.70 and eInc > ePull + 25 and uMap.converter then
        local cDef = (f2 and uMap.converter_t2) or uMap.converter
        if placeAtAnchor(ctx, cDef, fx, fz, 420, 56, 44, f2 ~= nil, false) then return true end
      end
      return false
    elseif act == 4 then
      if not f1 then return placeAtAnchor(ctx, uMap.lab1, ctx.homeX, ctx.homeZ, 380, 32, 24, false, true) end
      if not f2 and uMap.lab2 then
        local fx, fz = getEnergyFarmAnchor(ctx)
        local lx, _, lz = Spring.GetUnitPosition(f1)
        return placeAtAnchor(ctx, uMap.lab2, ((lx or ctx.homeX) + fx) * 0.5, ((lz or ctx.homeZ) + fz) * 0.5, 440, 48, 44, false, false)
      end
      return false
    elseif act == 5 then
      if f1 and not fAir and uMap.airlab and uMap.nano then
        for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          if Spring.GetUnitDefID(uID) == uMap.nano then
            local _, _, _, _, prog = Spring.GetUnitHealth(uID)
            if not prog or prog >= 1.0 then
              local nx, _, nz = Spring.GetUnitPosition(uID)
              if nx then return placeAtAnchor(ctx, uMap.airlab, nx, nz, 360, 48, 40, false, false) end
            end
          end
        end
      end
      return false
    elseif act == 6 then
      local existingRads, radQueued = {}, false
      if uMap.radar then
        for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          if Spring.GetUnitDefID(uID) == uMap.radar then
            local rx, _, rz = Spring.GetUnitPosition(uID)
            if rx then existingRads[#existingRads + 1] = {x = rx, z = rz} end
          else
            for _, cmd in ipairs(Spring.GetUnitCommands(uID, 6) or {}) do
              if cmd.id == -uMap.radar then radQueued = true break end
            end
          end
        end
        if #existingRads == 0 and not radQueued then
          if placeAtAnchor(ctx, uMap.radar, ctx.homeX, ctx.homeZ, 500, 64, 32, false, false) then return true end
        end
      end
      for _, mID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        if Spring.GetUnitDefID(mID) == uMap.mex and uMap.llt then
          local mx, _, mz = Spring.GetUnitPosition(mID)
          local hasTurret = false
          for _, nID in ipairs(Spring.GetUnitsInCylinder(mx, mz, 360, ctx.id)) do
            local nDef = Spring.GetUnitDefID(nID)
            if nDef == uMap.llt or nDef == uMap.hlt then hasTurret = true break end
          end
          if mx and not hasTurret then
            if placeAtAnchor(ctx, uMap.llt, mx, mz, 140, 48, 24, false, false) then return true end
          end
        end
      end
      if uMap.radar and not radQueued and #existingRads < 3 then
        local dx, dz = (mapX * 0.5) - ctx.homeX, (mapZ * 0.5) - ctx.homeZ
        local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
        local fx, fz, px, pz = dx / len, dz / len, -dz / len, dx / len
        local sign = (#existingRads == 1) and -1 or 1
        local ax = ctx.homeX + fx * math.min(len * 0.72, 1350) + px * (math.min(mapX, mapZ) * 0.24 * sign)
        local az = ctx.homeZ + fz * math.min(len * 0.72, 1350) + pz * (math.min(mapX, mapZ) * 0.24 * sign)
        if placeAtAnchor(ctx, uMap.radar, ax, az, 420, 64, 32, false, false) then return true end
      end
      return false
    elseif act == 7 then
      local mCur, mStor = Spring.GetTeamResources(ctx.id, "metal")
      local eCur, eStor, ePull = Spring.GetTeamResources(ctx.id, "energy")
      local mRatio, eRatio = mCur / math.max(mStor, 1), eCur / math.max(eStor, 1)
      local canRez = (mRatio >= 0.25) and (mInc >= 12.0) and (eRatio > 0.45) and (eInc >= ePull)
      local bestF, bestScore = nil, -1
      for _, fID in ipairs(Spring.GetAllFeatures()) do
        local mRem = Spring.GetFeatureResources(fID)
        local fx, _, fz = Spring.GetFeaturePosition(fID)
        if mRem and mRem > 25 and fx and fz and not hasTurretOrComNear(ctx, fx, fz, 520) then
          local fDef = FeatureDefs[Spring.GetFeatureDefID(fID) or -1]
          local isRezable = fDef and (fDef.resurrectable or 0) > 0 and mRem >= 120
          local score = mRem * (isRezable and canRez and 2.0 or 1.0)
          if score > bestScore then bestScore, bestF = score, {x = fx, z = fz, rez = (isRezable and canRez)} end
        end
      end
      if bestF then
        local gy = Spring.GetGroundHeight(bestF.x, bestF.z)
        for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          if Spring.GetUnitDefID(uID) == uMap.rez then
            if bestF.rez then
              Spring.GiveOrderToUnit(uID, CMD.RESURRECT, {bestF.x, gy, bestF.z, 220}, {})
              Spring.GiveOrderToUnit(uID, CMD.RECLAIM, {bestF.x, gy, bestF.z, 220}, {"shift"})
            else
              Spring.GiveOrderToUnit(uID, CMD.RECLAIM, {bestF.x, gy, bestF.z, 220}, {})
            end
          end
        end
        return true
      end
    elseif act == 8 and f1 and uMap.raider then
      local mCur, mStor = Spring.GetTeamResources(ctx.id, "metal")
      local n = ((mCur / math.max(mStor, 1)) > 0.50) and math.max(1, 5 - getFactoryQueueLen(f1)) or 1
      for i = 1, n do Spring.GiveOrderToUnit(f1, -uMap.raider, {}, (i == 1) and {} or {"shift"}) end
      return true
    elseif act == 9 and f1 then
      local choices = {}
      if uMap.assault then choices[#choices + 1] = uMap.assault end
      if uMap.skirm then choices[#choices + 1] = uMap.skirm end
      if uMap.riot then choices[#choices + 1] = uMap.riot end
      if #choices > 0 then
        local mCur, mStor = Spring.GetTeamResources(ctx.id, "metal")
        local n = ((mCur / math.max(mStor, 1)) > 0.50) and math.max(1, 5 - getFactoryQueueLen(f1)) or 1
        for i = 1, n do Spring.GiveOrderToUnit(f1, -choices[math.random(#choices)], {}, (i == 1) and {} or {"shift"}) end
        return true
      end
    elseif act == 10 then
      if f2 and uMap.con2 and ctx.t2BundlesQueued < 1 then
        ctx.t2BundlesQueued = 1
        Spring.GiveOrderToUnit(f2, -uMap.con2, {}, {})
        if uMap.assist_bot then
          Spring.GiveOrderToUnit(f2, -uMap.assist_bot, {}, {"shift"})
          Spring.GiveOrderToUnit(f2, -uMap.assist_bot, {}, {"shift"})
        end
        return true
      elseif f1 then
        local cCnt, rCnt = 0, 0
        for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          local dID = Spring.GetUnitDefID(uID)
          if dID == uMap.con1 or dID == uMap.con2 then cCnt = cCnt + 1
          elseif dID == uMap.rez then rCnt = rCnt + 1 end
        end
        local qC = uMap.con1 and getFactoryQueueLen(f1, uMap.con1) or 0
        local qR = uMap.rez and getFactoryQueueLen(f1, uMap.rez) or 0
        if uMap.rez and qR == 0 and (rCnt + qR) < 2 and (cCnt + qC) >= 2 and mInc >= 6.0 then
          Spring.GiveOrderToUnit(f1, -uMap.rez, {}, {})
          return true
        elseif uMap.con1 and qC == 0 and (cCnt + qC) < 4 then
          Spring.GiveOrderToUnit(f1, -uMap.con1, {}, {})
          return true
        end
      end
    elseif act == 11 and f2 then
      local c = {uMap.t2_brawler, uMap.t2_skirm, uMap.t2_sniper}
      local mCur, mStor = Spring.GetTeamResources(ctx.id, "metal")
      local n = ((mCur / math.max(mStor, 1)) > 0.50) and math.max(1, 5 - getFactoryQueueLen(f2)) or 1
      for i = 1, n do
        local pick = c[math.random(#c)]
        if pick then Spring.GiveOrderToUnit(f2, -pick, {}, (i == 1) and {} or {"shift"}) end
      end
      return true
    elseif act == 12 and fAir then
      local pick = uMap.air_fighter or uMap.air_bomber
      if pick then
        local mCur, mStor = Spring.GetTeamResources(ctx.id, "metal")
        local n = ((mCur / math.max(mStor, 1)) > 0.50) and math.max(1, 5 - getFactoryQueueLen(fAir)) or 1
        for i = 1, n do Spring.GiveOrderToUnit(fAir, -pick, {}, (i == 1) and {} or {"shift"}) end
        return true
      end
    elseif act >= 13 and act <= 15 then return orderLaneRaid(ctx, act - 12)
    elseif act >= 16 and act <= 18 then return orderLanePush(ctx, act - 15, false)
    elseif act == 19 then return orderLanePush(ctx, 2, true)
    elseif act == 20 then
      local hy = Spring.GetGroundHeight(ctx.homeX, ctx.homeZ)
      local bdx, bdz = ctx.enemyBaseX - ctx.homeX, ctx.enemyBaseZ - ctx.homeZ
      local bLen = math.max(math.sqrt(bdx * bdx + bdz * bdz), 1)
      local fx, fz = bdx / bLen, bdz / bLen
      local px, pz = -fz, fx
      local frontProj, leadX, leadZ, bestEnD = 650, ctx.homeX + fx * 650, ctx.homeZ + fz * 650, math.huge
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        local dID = Spring.GetUnitDefID(uID)
        local def = UnitDefs[dID or -1]
        local isCon = def and def.isBuilder and not def.isFactory and not (def.customParams and def.customParams.iscommander)
        if dID == uMap.mex or dID == uMap.t2_mex or isCon then
          local ux, _, uz = Spring.GetUnitPosition(uID)
          if ux then
            local dEn = (ux - ctx.enemyBaseX)^2 + (uz - ctx.enemyBaseZ)^2
            if dEn < bestEnD then
              bestEnD = dEn
              frontProj = math.max(650, (ux - ctx.homeX) * fx + (uz - ctx.homeZ) * fz)
              leadX, leadZ = ux, uz
            end
          end
        end
      end
      local threats = {}
      for _, eID in ipairs(Spring.GetAllUnits()) do
        local eTeam = Spring.GetUnitTeam(eID)
        if eTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, eTeam) then
          local los = Spring.GetUnitLosState(eID, ctx.id)
          if los and (los.los or los.radar) then
            local ex, _, ez = Spring.GetUnitPosition(eID)
            if ex then
              local ep = (ex - ctx.homeX) * fx + (ez - ctx.homeZ) * fz
              if ep <= (frontProj + 400) then
                threats[#threats + 1] = {id = eID, x = ex, z = ez, breach = (ep <= frontProj), units = {}}
              end
            end
          end
        end
      end
      local acted = false
      for _, uID in ipairs(getCombatUnits(ctx)) do
        local hp, maxHp = Spring.GetUnitHealth(uID)
        local ux, _, uz = Spring.GetUnitPosition(uID)
        if hp and maxHp and (hp / maxHp) < 0.50 then
          ctx.unitRole[uID] = {role = "retreat", untilFrame = Spring.GetGameFrame() + 300}
          Spring.GiveOrderToUnit(uID, CMD.MOVE, {ctx.homeX, hy, ctx.homeZ}, {})
          acted = true
        elseif ux and #threats > 0 then
          local bestT, bestD = nil, 3600^2
          for _, th in ipairs(threats) do
            local d = (ux - th.x)^2 + (uz - th.z)^2
            if d < bestD then bestD, bestT = d, th end
          end
          if bestT then bestT.units[#bestT.units + 1] = uID end
        end
      end
      for _, th in ipairs(threats) do
        local n = #th.units
        if n > 0 then
          local cx = th.breach and th.x or ((th.x + leadX) * 0.5)
          local cz = th.breach and th.z or ((th.z + leadZ) * 0.5)
          local halfW = math.min(540, 160 + n * 40)
          for i, uID in ipairs(th.units) do
            local t = th.breach and 0 or ((n == 1) and 0 or (((i - 1) / (n - 1)) - 0.5) * 2.0)
            local wx, wz = snapWalkablePos(Spring.GetUnitDefID(uID), cx + px * (t * halfW), cz + pz * (t * halfW))
            ctx.unitRole[uID] = {role = "defend", targetID = th.id, untilFrame = Spring.GetGameFrame() + 600}
            Spring.GiveOrderToUnit(uID, CMD.FIGHT, {wx, Spring.GetGroundHeight(wx, wz), wz}, {})
          end
          acted = true
        end
      end
      return acted
    end
    return false
  end
  local function buildStatePayload(ctx, frame)
    updateDynamicEnemyBase(ctx)
    local tID, uMap = ctx.id, ctx.unitDefMap
    local mCur, mStor, mPull, mInc = Spring.GetTeamResources(tID, "metal")
    local eCur, eStor, ePull, eInc = Spring.GetTeamResources(tID, "energy")
    local comHp, buildPower, fac1, fac2, airlab, conCount, idleCons, radCnt, t1Mex, t2Mex = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    local myRoles = {raider = 0, skirm = 0, riot_assault = 0, t2 = 0, air = 0}
    local enRoles = {raider = 0, skirm = 0, riot_assault = 0, t2 = 0, air = 0}
    local lanes = {}
    local dxL, dzL = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
    local lenL = math.max(math.sqrt(dxL * dxL + dzL * dzL), 1)
    local fxL, fzL, rxL, rzL = dxL / lenL, dzL / lenL, -dzL / lenL, dxL / lenL
    for i = 1, 3 do
      local off = (i == 1 and -1 or (i == 3 and 1 or 0)) * (math.min(mapX, mapZ) * 0.28)
      local okPts = 0
      for frac = 0.25, 0.85, 0.15 do
        local sx = math.max(64, math.min(mapX - 64, ctx.homeX + fxL * (lenL * frac) + rxL * off))
        local sz = math.max(64, math.min(mapZ - 64, ctx.homeZ + fzL * (lenL * frac) + rzL * off))
        local _, ny = Spring.GetGroundNormal(sx, sz)
        if (Spring.GetGroundHeight(sx, sz) or 0) >= -18 and (1.0 - (ny or 1.0)) <= 0.50 then okPts = okPts + 1 end
      end
      lanes[i] = {ally = 0, enVis = 0, radar = 0, enCon = 0, sdef = 0, com = 0, dist = 1.0, hasRad = 0, myMex = 0, enMex = 0, wreck = 0, dmg = ((frame - ctx.laneDamageFrame[i]) <= 150) and 1 or 0, pass = okPts / 5.0}
    end
    local base = {sdef = 0, army = 0, radar = 0, com = 0, labs = 0, allyAtBase = 0}
    local radPoints = {}
    for _, fID in ipairs(Spring.GetAllFeatures()) do
      local mRem = Spring.GetFeatureResources(fID)
      if mRem and mRem > 25 then
        local fx, _, fz = Spring.GetFeaturePosition(fID)
        if fx and fz then
          local l = getLaneIdx(ctx, fx, fz)
          lanes[l].wreck = lanes[l].wreck + mRem
        end
      end
    end

    for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
      local x, _, z = Spring.GetUnitPosition(uID)
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      if x and z and def then
        local l = getLaneIdx(ctx, x, z)
        if def.customParams and def.customParams.iscommander then local h, mh = Spring.GetUnitHealth(uID); comHp = h / math.max(mh, 1) end
        if (def.buildSpeed or 0) > 0 then buildPower = buildPower + def.buildSpeed end
        if dID == uMap.lab1 then fac1 = fac1 + 1 elseif dID == uMap.lab2 then fac2 = fac2 + 1 elseif dID == uMap.airlab then airlab = 1 end
        if dID == uMap.radar then radCnt = radCnt + 1; radPoints[#radPoints + 1] = {x = x, z = z, r = def.radarRadius or 1800} end
        if dID == uMap.mex then t1Mex = t1Mex + 1; lanes[l].myMex = lanes[l].myMex + 1
        elseif dID == uMap.t2_mex then t2Mex = t2Mex + 1; lanes[l].myMex = lanes[l].myMex + 1 end
        if def.isBuilder and not def.isFactory and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
          conCount = conCount + 1
          local q = Spring.GetUnitCommands(uID, 1)
          if (not q or #q == 0) and not Spring.GetUnitIsBuilding(uID) then idleCons = idleCons + 1 end
        elseif not def.isBuilding and not def.isBuilder and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
          local cost = def.metalCost or 0
          local r = getUnitRole(def)
          myRoles[r] = myRoles[r] + cost
          if ((x - ctx.enemyBaseX)^2 + (z - ctx.enemyBaseZ)^2) <= 1100^2 then base.allyAtBase = base.allyAtBase + cost
          else lanes[l].ally = lanes[l].ally + cost end
        end
      end
    end

    local mapDiag = math.sqrt(mapX^2 + mapZ^2)
    local totalBlips, enMexTotal = 0, 0
    for _, uID in ipairs(Spring.GetAllUnits()) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= tID and not Spring.AreTeamsAllied(tID, uTeam) then
        local los = Spring.GetUnitLosState(uID, tID)
        local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
        if los and (los.los or los.radar or (los.prevLos and def and def.isBuilding)) then
          local x, _, z = Spring.GetUnitPosition(uID)
          if x and z then
            local inBase = ((x - ctx.enemyBaseX)^2 + (z - ctx.enemyBaseZ)^2) <= 900^2
            local l = getLaneIdx(ctx, x, z)
            local dNorm = math.min(math.sqrt((x - ctx.homeX)^2 + (z - ctx.homeZ)^2) / mapDiag, 1.0)
            if not inBase and dNorm < lanes[l].dist then lanes[l].dist = dNorm end
            if los.los and def then
              local cost = def.metalCost or 150
              if def.isFactory then if inBase then base.labs = base.labs + 1 end
              elseif (def.extractsMetal or 0) > 0 then enMexTotal = enMexTotal + 1; lanes[l].enMex = lanes[l].enMex + 1
              elseif def.isBuilding and #(def.weapons or {}) > 0 then if inBase then base.sdef = base.sdef + cost else lanes[l].sdef = lanes[l].sdef + cost end
              elseif def.customParams and def.customParams.iscommander then if inBase then base.com = 1 else lanes[l].com = 1 end
              elseif (def.isBuilder or def.canResurrect) then lanes[l].enCon = lanes[l].enCon + 1
              elseif not def.isBuilding then
                local r = getUnitRole(def); enRoles[r] = enRoles[r] + cost
                if inBase then base.army = base.army + cost else lanes[l].enVis = lanes[l].enVis + cost end
              end
            elseif los.radar then
              totalBlips = totalBlips + 1
              if inBase then base.radar = base.radar + 1 else lanes[l].radar = lanes[l].radar + 1 end
            elseif los.prevLos and def then
              if def.isFactory and inBase then base.labs = base.labs + 1
              elseif (def.extractsMetal or 0) > 0 then enMexTotal = enMexTotal + 1; lanes[l].enMex = lanes[l].enMex + 1 end
            end
          end
        end
      end
    end
    local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
    local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
    local fx, fz, rx, rz = dx / len, dz / len, -dz / len, dx / len
    local laneCovSum, homeCovered, homeSamples = 0, 0, 0
    for i = 1, 3 do
      local off = (i == 1 and -1 or (i == 3 and 1 or 0)) * (math.min(mapX, mapZ) * 0.26)
      local mx, mz = ctx.homeX + fx * (len * 0.5) + rx * off, ctx.homeZ + fz * (len * 0.5) + rz * off
      for _, rp in ipairs(radPoints) do
        if ((rp.x - mx)^2 + (rp.z - mz)^2) <= rp.r^2 then lanes[i].hasRad = 1; laneCovSum = laneCovSum + 1; break end
      end
      for frac = 0.10, 0.50, 0.10 do
        homeSamples = homeSamples + 1
        local sx = math.max(64, math.min(mapX - 64, ctx.homeX + fx * (len * frac) + rx * off))
        local sz = math.max(64, math.min(mapZ - 64, ctx.homeZ + fz * (len * frac) + rz * off))
        for _, rp in ipairs(radPoints) do
          if ((rp.x - sx)^2 + (rp.z - sz)^2) <= rp.r^2 then homeCovered = homeCovered + 1; break end
        end
      end
    end
    if #metalSpots == 0 then scanMetalSpots() end
    local uncappedHomeMex = 0
    for _, s in ipairs(metalSpots) do
      if (Spring.GetGroundHeight(s.x, s.z) or 0) >= -18 then
        local dH = (s.x - ctx.homeX)^2 + (s.z - ctx.homeZ)^2
        local dE = (s.x - ctx.enemyX)^2 + (s.z - ctx.enemyZ)^2
        if dH < dE then
          local capped = false
          for _, uID in ipairs(Spring.GetUnitsInCylinder(s.x, s.z, 64)) do
            local uDef = UnitDefs[Spring.GetUnitDefID(uID) or -1]
            if uDef and (uDef.extractsMetal or 0) > 0 then capped = true break end
          end
          if not capped then uncappedHomeMex = uncappedHomeMex + 1 end
        end
      end
    end
    local myAlly = select(6, Spring.GetTeamInfo(tID))
    return Json.encode({
      frame = frame, game_over = gameOver, won = (gameOver and winningAlly == myAlly),
      action_mask = computeActionMask(ctx),
      econ = {
        m_ratio = mCur / math.max(mStor, 1), e_ratio = eCur / math.max(eStor, 1),
        m_inc = mInc, m_net = mInc - mPull, e_inc = eInc, e_net = eInc - ePull,
        w_min = (Game.windMin or 0) / 25, w_max = (Game.windMax or 0) / 25, com_hp = comHp,
        bp = buildPower, fac1 = fac1, fac2 = fac2, air = airlab, cons = conCount, idle = idleCons,
        rads = radCnt, rad_cov = laneCovSum / 3.0, home_rad_cov = homeCovered / math.max(homeSamples, 1),
        lost_eco = ctx.lostEco or 0, lost_cons = ctx.lostCons or 0, uncapped_home_mex = uncappedHomeMex,
        moho_rat = t2Mex / math.max(t1Mex + t2Mex, 1),
        my_mex = t1Mex + t2Mex, en_mex = enMexTotal, spots = math.max(#metalSpots, 1),
        blips = totalBlips, last_act = ctx.lastAct, wasted = ctx.wastedAct
      },
      base = base, lanes = lanes, my_roles = myRoles, en_roles = enRoles
    })
  end

  function gadget:UnitDamaged(uID, uDefID, uTeam, dmg)
    local ctx = teams[uTeam]
    if ctx and ctx.active then
      local ux, _, uz = Spring.GetUnitPosition(uID)
      if ux and uz then ctx.laneDamageFrame[getLaneIdx(ctx, ux, uz)] = Spring.GetGameFrame() end
    end
  end

  function gadget:UnitDestroyed(uID, uDefID, uTeam)
    local ctx = teams[uTeam]
    if ctx and ctx.active then
      local uMap = ctx.unitDefMap
      local def = UnitDefs[uDefID or -1]
      if uDefID == uMap.mex or uDefID == uMap.t2_mex or uDefID == uMap.solar or uDefID == uMap.advsolar or uDefID == uMap.wind then
        ctx.lostEco = (ctx.lostEco or 0) + 1
      elseif def and def.isBuilder and not def.isFactory and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
        ctx.lostCons = (ctx.lostCons or 0) + 1
      end
    end
  end

  function gadget:GameOver(winAllies)
    gameOver = true
    for k, v in pairs(winAllies or {}) do winningAlly = (type(v) == "number") and v or k; break end
  end

  function gadget:UnitCreated(uID, uDefID, uTeam)
    if not isRecordMode or uTeam ~= 0 then return end
    local ctx = teams[0]; local uMap = ctx and ctx.unitDefMap; local def = UnitDefs[uDefID or -1]
    if not uMap or not def then return end
    if uDefID == uMap.mex or uDefID == uMap.t2_mex then lastDemoAct = 1
    elseif uDefID == uMap.wind or uDefID == uMap.solar or uDefID == uMap.advsolar or uDefID == uMap.fusion then lastDemoAct = 2
    elseif uDefID == uMap.nano or uDefID == uMap.converter or uDefID == uMap.converter_t2 then lastDemoAct = 3
    elseif uDefID == uMap.lab1 or uDefID == uMap.lab2 then lastDemoAct = 4
    elseif uDefID == uMap.airlab then lastDemoAct = 5
    elseif uDefID == uMap.llt or uDefID == uMap.hlt or uDefID == uMap.radar then lastDemoAct = 6
    elseif uDefID == uMap.con1 or uDefID == uMap.con2 or uDefID == uMap.rez then lastDemoAct = 10
    elseif def.canFly then lastDemoAct = 12
    elseif not def.isBuilding and not def.isBuilder then
      local r = getUnitRole(def)
      lastDemoAct = (r == "t2" and 11) or (r == "raider" and 8) or 9
    end
  end

  function gadget:UnitCommand(uID, uDefID, uTeam, cmdID, cmdParams)
    if not isRecordMode or uTeam ~= 0 or not cmdParams or #cmdParams < 3 then return end
    local ctx = teams[0]; local def = UnitDefs[uDefID or -1]
    if not ctx or not def or def.isBuilding or def.isBuilder or def.canResurrect then return end
    if cmdID == CMD.MOVE or cmdID == CMD.FIGHT or cmdID == CMD.ATTACK then
      local tx, tz = cmdParams[1], cmdParams[3]
      local l = getLaneIdx(ctx, tx, tz)
      if ((tx - ctx.homeX)^2 + (tz - ctx.homeZ)^2) <= 750^2 then lastDemoAct = 20
      elseif ((tx - ctx.enemyBaseX)^2 + (tz - ctx.enemyBaseZ)^2) <= 950^2 then lastDemoAct = 19
      elseif getUnitRole(def) == "raider" then lastDemoAct = 12 + l
      else lastDemoAct = 15 + l end
    end
  end

  local function initTeamSpawn(ctx)
    if #metalSpots == 0 then scanMetalSpots() end
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local x, _, z = Spring.GetUnitPosition(uID)
      local defID = Spring.GetUnitDefID(uID)
      if x and z and defID then
        local refX, refZ = x, z
        local unplaced = (x <= 64 and z <= 64)
        if unplaced and Spring.GetTeamAllyTeamID and Spring.GetAllyTeamStartBox then
          local allyID = Spring.GetTeamAllyTeamID(ctx.id)
          local xmin, zmin, xmax, zmax = Spring.GetAllyTeamStartBox(allyID)
          if xmin and xmax and xmax > xmin then refX, refZ = (xmin + xmax) * 0.5, (zmin + zmax) * 0.5 end
        end
        local near = {}
        for _, s in ipairs(metalSpots) do
          if (Spring.GetGroundHeight(s.x, s.z) or 0) >= -18 then
            near[#near + 1] = {x = s.x, z = s.z, d = (s.x - refX)^2 + (s.z - refZ)^2}
          end
        end
        table.sort(near, function(a, b) return a.d < b.d end)
        if #near >= 2 and (unplaced or near[1].d < 700^2) then
          local sx, sz = (near[1].x + near[2].x) * 0.5, (near[1].z + near[2].z) * 0.5
          if (sx - near[1].x)^2 + (sz - near[1].z)^2 < 85^2 then
            local dx, dz = -(near[2].z - near[1].z), (near[2].x - near[1].x)
            local len = math.max(math.sqrt(dx*dx + dz*dz), 1)
            sx, sz = sx + (dx / len) * 90, sz + (dz / len) * 90
          end
          sx, sz = math.max(96, math.min(mapX - 96, sx)), math.max(96, math.min(mapZ - 96, sz))
          Spring.SetUnitPosition(uID, sx, sz)
          x, z = sx, sz
        end
        ctx.homeX, ctx.homeZ, ctx.enemyX, ctx.enemyZ = x, z, mapX - x, mapZ - z
        break
      end
    end
  end

  function gadget:Initialize()
    isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
    scanMetalSpots()
    local modOpts = Spring.GetModOptions and Spring.GetModOptions() or {}
    local optSP = (tostring(modOpts.rl_selfplay or "0") == "1")
    for _, tID in ipairs(Spring.GetTeamList()) do
      if tID ~= Spring.GetGaiaTeamID() then
        local aiShort = (Spring.GetAIInfo and select(4, Spring.GetAIInfo(tID))) or ""
        local aiName = (Spring.GetAIInfo and select(2, Spring.GetAIInfo(tID))) or ""
        local isNullAI = tostring(aiShort):lower():find("nullai") or tostring(aiName):lower():find("nullai")
        local ctx = getTeamCtx(tID); resolveDefs(ctx); ctx.active = (tID == 0 or (tID == 1 and (optSP or isNullAI ~= nil)))
        initTeamSpawn(ctx)
      end
    end
  end

  function gadget:GameStart()
    isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
    matchStarted = true; scanMetalSpots()
    local modOpts = Spring.GetModOptions and Spring.GetModOptions() or {}
    local optSP = (tostring(modOpts.rl_selfplay or "0") == "1")
    for _, tID in ipairs(Spring.GetTeamList()) do
      if tID ~= Spring.GetGaiaTeamID() then
        local aiShort = (Spring.GetAIInfo and select(4, Spring.GetAIInfo(tID))) or ""
        local aiName = (Spring.GetAIInfo and select(2, Spring.GetAIInfo(tID))) or ""
        local isNullAI = tostring(aiShort):lower():find("nullai") or tostring(aiName):lower():find("nullai")
        local ctx = getTeamCtx(tID); resolveDefs(ctx); ctx.active = (tID == 0 or (tID == 1 and (optSP or isNullAI ~= nil)))
        initTeamSpawn(ctx)
      end
    end
  end

  function gadget:GameFrame(frame)
    if not matchStarted then return end
    if not isRecordMode and frame % 60 == 0 then
      for tID, ctx in pairs(teams) do
        if ctx.active then
          for _, uID in ipairs(getCombatUnits(ctx)) do
            local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
            local ux, _, uz = Spring.GetUnitPosition(uID)
            if def and ux and uz and getUnitRole(def) == "raider" then
              local hit, tx, tz = hasTurretOrComNear(ctx, ux, uz, 650)
              if hit and tx then
                local ax, az = ux - tx, uz - tz; local l = math.max(math.sqrt(ax*ax + az*az), 1)
                local s = (uID % 2 == 0) and 1 or -1
                local bx, bz = snapWalkablePos(Spring.GetUnitDefID(uID), tx + (ax/l)*720 + (-az/l)*s*380, tz + (az/l)*720 + (ax/l)*s*380)
                ctx.unitRole[uID] = {role = "dodge", untilFrame = frame + 90}
                Spring.GiveOrderToUnit(uID, CMD.MOVE, {bx, Spring.GetGroundHeight(bx, bz), bz}, {})
              else
                local bestTgt, bestPri, bestD = nil, 99, 950^2
                for _, eID in ipairs(Spring.GetUnitsInCylinder(ux, uz, 950)) do
                  local eTeam = Spring.GetUnitTeam(eID)
                  if eTeam ~= tID and not Spring.AreTeamsAllied(tID, eTeam) then
                    local los = Spring.GetUnitLosState(eID, tID)
                    local eDef = UnitDefs[Spring.GetUnitDefID(eID) or -1]
                    if los and eDef and (los.los or (los.prevLos and eDef.isBuilding)) then
                      local isCon = (eDef.isBuilder or eDef.canResurrect) and not eDef.isFactory and not (eDef.customParams and eDef.customParams.iscommander)
                      local isMex = (eDef.extractsMetal or 0) > 0
                      local isEnergy = eDef.isBuilding and ((eDef.energyMake or 0) > 0 or (eDef.windGenerator or 0) > 0)
                      if isCon or isMex or isEnergy then
                        local ex, _, ez = Spring.GetUnitPosition(eID)
                        if ex and not hasTurretOrComNear(ctx, ex, ez, 500) then
                          local pri = isCon and 1 or (isMex and 2 or 3)
                          local dSq = (ex - ux)^2 + (ez - uz)^2
                          if pri < bestPri or (pri == bestPri and dSq < bestD) then
                            bestPri, bestD, bestTgt = pri, dSq, {id = eID, x = ex, z = ez, vis = los.los}
                          end
                        end
                      end
                    end
                  end
                end
                if bestTgt then
                  local q = Spring.GetUnitCommands(uID, 1)
                  local fCmd = q and q[1] and q[1].id
                  local fPar = q and q[1] and q[1].params and q[1].params[1]
                  if bestTgt.vis then
                    if not (fCmd == CMD.ATTACK and fPar == bestTgt.id) then
                      Spring.GiveOrderToUnit(uID, CMD.ATTACK, {bestTgt.id}, {})
                    end
                  elseif fCmd ~= CMD.FIGHT then
                    Spring.GiveOrderToUnit(uID, CMD.FIGHT, {bestTgt.x, Spring.GetGroundHeight(bestTgt.x, bestTgt.z), bestTgt.z}, {})
                  end
                end
              end
            elseif def and ux and uz and getUnitRole(def) == "riot_assault" then
              local hit, tx, tz, _, isCom = hasTurretOrComNear(ctx, ux, uz, 470)
              if hit and not isCom and tx then
                local hasSkirm = false
                for _, aID in ipairs(Spring.GetUnitsInCylinder(ux, uz, 550, tID)) do
                  if getUnitRole(UnitDefs[Spring.GetUnitDefID(aID) or -1]) == "skirm" then hasSkirm = true break end
                end
                if hasSkirm then
                  local ax, az = ux - tx, uz - tz; local l = math.max(math.sqrt(ax*ax + az*az), 1)
                  Spring.GiveOrderToUnit(uID, CMD.MOVE, {tx + (ax/l)*520, Spring.GetGroundHeight(tx, tz), tz + (az/l)*520}, {})
                end
              end
            end
            local rec = ctx.unitRole[uID]
            if def and ux and uz and rec and rec.role == "defend" then
              local bdx, bdz = ctx.enemyBaseX - ctx.homeX, ctx.enemyBaseZ - ctx.homeZ
              local bLen = math.max(math.sqrt(bdx * bdx + bdz * bdz), 1)
              local fx, fz = bdx / bLen, bdz / bLen
              local frontProj = 650
              for _, aID in ipairs(Spring.GetTeamUnits(tID)) do
                local dID = Spring.GetUnitDefID(aID)
                local aDef = UnitDefs[dID or -1]
                local isCon = aDef and aDef.isBuilder and not aDef.isFactory and not (aDef.customParams and aDef.customParams.iscommander)
                if dID == ctx.unitDefMap.mex or dID == ctx.unitDefMap.t2_mex or isCon then
                  local ax, _, az = Spring.GetUnitPosition(aID)
                  if ax then frontProj = math.max(frontProj, (ax - ctx.homeX) * fx + (az - ctx.homeZ) * fz) end
                end
              end
              local tgtID, tgtX, tgtZ, tgtVis = nil, nil, nil, false
              if rec.targetID and Spring.ValidUnitID(rec.targetID) then
                local los = Spring.GetUnitLosState(rec.targetID, tID)
                if los and (los.los or los.radar) then
                  local ex, _, ez = Spring.GetUnitPosition(rec.targetID)
                  if ex and ((ex - ctx.homeX) * fx + (ez - ctx.homeZ) * fz) <= (frontProj + 400) then
                    tgtID, tgtX, tgtZ, tgtVis = rec.targetID, ex, ez, los.los
                  end
                end
              end
              if not tgtID then
                local bestD = 3600^2
                for _, eID in ipairs(Spring.GetAllUnits()) do
                  local eTeam = Spring.GetUnitTeam(eID)
                  if eTeam ~= tID and not Spring.AreTeamsAllied(tID, eTeam) then
                    local los = Spring.GetUnitLosState(eID, tID)
                    if los and (los.los or los.radar) then
                      local ex, _, ez = Spring.GetUnitPosition(eID)
                      if ex and ((ex - ctx.homeX) * fx + (ez - ctx.homeZ) * fz) <= (frontProj + 400) then
                        local d = (ex - ux)^2 + (ez - uz)^2
                        if d < bestD then bestD, tgtID, tgtX, tgtZ, tgtVis = d, eID, ex, ez, los.los end
                      end
                    end
                  end
                end
              end
              if tgtID and tgtX then
                rec.targetID = tgtID
                rec.untilFrame = frame + 180
                if tgtVis then
                  Spring.GiveOrderToUnit(uID, CMD.ATTACK, {tgtID}, {})
                else
                  Spring.GiveOrderToUnit(uID, CMD.FIGHT, {tgtX, Spring.GetGroundHeight(tgtX, tgtZ), tgtZ}, {})
                end
              else
                ctx.unitRole[uID] = nil
              end
            end
            local q = Spring.GetUnitCommands(uID, 1)            
            if def and ux and uz and (not q or #q == 0) and (not rec or (rec.untilFrame or 0) <= frame) then
              local pts = {{x = ctx.homeX, z = ctx.homeZ}}
              for _, mID in ipairs(Spring.GetTeamUnits(tID)) do
                local mDef = Spring.GetUnitDefID(mID)
                if mDef == ctx.unitDefMap.mex or mDef == ctx.unitDefMap.t2_mex then
                  local mx, _, mz = Spring.GetUnitPosition(mID)
                  if mx then pts[#pts + 1] = {x = mx, z = mz} end
                end
              end
              if #pts >= 2 then
                local p1 = pts[((uID % #pts) + 1)]
                local p2 = pts[(((uID + 1) % #pts) + 1)]
                local x1, z1 = snapWalkablePos(Spring.GetUnitDefID(uID), p1.x, p1.z)
                local x2, z2 = snapWalkablePos(Spring.GetUnitDefID(uID), p2.x, p2.z)
                Spring.GiveOrderToUnit(uID, CMD.PATROL, {x1, Spring.GetGroundHeight(x1, z1), z1}, {})
                Spring.GiveOrderToUnit(uID, CMD.PATROL, {x2, Spring.GetGroundHeight(x2, z2), z2}, {"shift"})
              end
            end
          end
          if ctx.baseConID and not Spring.ValidUnitID(ctx.baseConID) then ctx.baseConID = nil end
          local fieldCons = {}
          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
            if def and def.isBuilder and not def.isFactory and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
              local ux, _, uz = Spring.GetUnitPosition(uID)
              fieldCons[#fieldCons + 1] = {id = uID, d = ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2) or 1e12}
            end
          end
          table.sort(fieldCons, function(a, b) return a.d < b.d end)
          if #fieldCons >= 2 and not ctx.baseConID then ctx.baseConID = fieldCons[1].id end
          if ctx.baseConID and Spring.ValidUnitID(ctx.baseConID) then
            local bx, _, bz = Spring.GetUnitPosition(ctx.baseConID)
            if bx and ((bx - ctx.homeX)^2 + (bz - ctx.homeZ)^2) > 550^2 then
              Spring.GiveOrderToUnit(ctx.baseConID, CMD.MOVE, {ctx.homeX, Spring.GetGroundHeight(ctx.homeX, ctx.homeZ), ctx.homeZ}, {})
            end
          end

          ctx.comIdleTicks = ctx.comIdleTicks or 0
          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local dID = Spring.GetUnitDefID(uID)
            if dID == ctx.unitDefMap.con2 and (#(Spring.GetUnitCommands(uID, 1) or {}) == 0) and ctx.unitDefMap.t2_mex then
              local first = true
              for _, mID in ipairs(Spring.GetTeamUnits(tID)) do
                if Spring.GetUnitDefID(mID) == ctx.unitDefMap.mex then
                  local mx, my, mz = Spring.GetUnitPosition(mID)
                  if mx then Spring.GiveOrderToUnit(uID, -ctx.unitDefMap.t2_mex, {mx, my, mz, 0}, first and {} or {"shift"}); first = false end
                end
              end
            elseif dID == ctx.unitDefMap.rez and (#(Spring.GetUnitCommands(uID, 1) or {}) == 0) then
              local rx, _, rz = Spring.GetUnitPosition(uID)
              if rx then
                local mCur, mStor, _, mInc = Spring.GetTeamResources(tID, "metal")
                local eCur, eStor, ePull, eInc = Spring.GetTeamResources(tID, "energy")
                local canRez = ((mCur / math.max(mStor, 1)) >= 0.25) and (mInc >= 12.0) and ((eCur / math.max(eStor, 1)) > 0.45) and (eInc >= ePull)
                local bestX, bestZ, bestRez, bestD = nil, nil, false, 2600^2
                for _, fID in ipairs(Spring.GetAllFeatures()) do
                  local mRem = Spring.GetFeatureResources(fID)
                  if mRem and mRem > 25 then
                    local fx, _, fz = Spring.GetFeaturePosition(fID)
                    if fx and not hasTurretOrComNear(ctx, fx, fz, 520) then
                      local d = (fx - rx)^2 + (fz - rz)^2
                      if d < bestD then
                        local fDef = FeatureDefs[Spring.GetFeatureDefID(fID) or -1]
                        local isRezable = fDef and (fDef.resurrectable or 0) > 0 and mRem >= 120
                        bestD, bestX, bestZ, bestRez = d, fx, fz, (isRezable and canRez)
                      end
                    end
                  end
                end
                if bestX then
                  local gy = Spring.GetGroundHeight(bestX, bestZ)
                  if bestRez then
                    Spring.GiveOrderToUnit(uID, CMD.RESURRECT, {bestX, gy, bestZ, 220}, {})
                    Spring.GiveOrderToUnit(uID, CMD.RECLAIM, {bestX, gy, bestZ, 220}, {"shift"})
                  else
                    Spring.GiveOrderToUnit(uID, CMD.RECLAIM, {bestX, gy, bestZ, 220}, {})
                  end
                end
              end
            elseif dID == ctx.unitDefMap.assist_bot and (#(Spring.GetUnitCommands(uID, 1) or {}) == 0) then
              local t2c = nil
              for _, cID in ipairs(Spring.GetTeamUnits(tID)) do if Spring.GetUnitDefID(cID) == ctx.unitDefMap.con2 then t2c = cID break end end
              local tgt = t2c or findFactory(ctx, 2) or findFactory(ctx, 1)
              if tgt then Spring.GiveOrderToUnit(uID, CMD.GUARD, {tgt}, {}) end
            else
              local def = UnitDefs[dID or -1]
              if def and def.customParams and def.customParams.iscommander then
                local cx, _, cz = Spring.GetUnitPosition(uID)
                local q = Spring.GetUnitCommands(uID, 1)
                if cx and ((cx - ctx.homeX)^2 + (cz - ctx.homeZ)^2) > 520^2 then
                  ctx.comIdleTicks = 0
                  Spring.GiveOrderToUnit(uID, CMD.MOVE, {ctx.homeX, Spring.GetGroundHeight(ctx.homeX, ctx.homeZ), ctx.homeZ}, {})
                elseif not q or #q == 0 then
                  ctx.comIdleTicks = ctx.comIdleTicks + 1
                  if ctx.comIdleTicks >= 2 then
                    local fac = findFactory(ctx, 2) or findFactory(ctx, 1)
                    if fac then Spring.GiveOrderToUnit(uID, CMD.GUARD, {fac}, {}); ctx.comIdleTicks = 0 end
                  end
                else
                  ctx.comIdleTicks = 0
                end
              elseif def and def.isBuilder and not def.isFactory and not def.isBuilding and def.canMove and not def.canResurrect and (#(Spring.GetUnitCommands(uID, 1) or {}) == 0) and not Spring.GetUnitIsBuilding(uID) then
                local ux, _, uz = Spring.GetUnitPosition(uID)
                local fac = findFactory(ctx, 2) or findFactory(ctx, 1)
                if fac and ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2) <= 600^2 then
                  Spring.GiveOrderToUnit(uID, CMD.GUARD, {fac}, {})
                end
              end
            end
          end
          local CMD_PRIORITY = 34571
          local mCur, mStor, mPull, mInc = Spring.GetTeamResources(tID, "metal")
          local eCur, eStor, ePull, eInc = Spring.GetTeamResources(tID, "energy")
          local mRatio, eRatio = mCur / math.max(mStor, 1), eCur / math.max(eStor, 1)
          local mStall = (mRatio < 0.15 and mInc < mPull)

          ctx.bpStartFrame = ctx.bpStartFrame or {}
          local slowBPs, hasUnfinishedMex = {}, false
          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local _, _, _, _, prog = Spring.GetUnitHealth(uID)
            local dID = Spring.GetUnitDefID(uID)
            local bDef = UnitDefs[dID or -1]
            if prog and prog < 1.0 and bDef and bDef.isBuilding then
              if dID == ctx.unitDefMap.mex then hasUnfinishedMex = true end
              ctx.bpStartFrame[uID] = ctx.bpStartFrame[uID] or frame
              local age = frame - ctx.bpStartFrame[uID]
              local isMajor = (dID == ctx.unitDefMap.lab1 or dID == ctx.unitDefMap.lab2 or dID == ctx.unitDefMap.fusion or dID == ctx.unitDefMap.nano)
              if isMajor or age >= 300 then
                local tx, _, tz = Spring.GetUnitPosition(uID)
                if tx then slowBPs[#slowBPs + 1] = {id = uID, x = tx, z = tz, major = isMajor, pri = isMajor and 1 or 2} end
              end
            else
              ctx.bpStartFrame[uID] = nil
            end
          end
          table.sort(slowBPs, function(a, b) return a.pri < b.pri end)

          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
            if def and (def.buildSpeed or 0) > 0 then
              local buildTarget = Spring.GetUnitIsBuilding(uID)
              local targetDef = buildTarget and Spring.GetUnitDefID(buildTarget)
              local q = Spring.GetUnitCommands(uID, 1)
              local fCmd = q and q[1] and q[1].id
              local doingMex = (targetDef == ctx.unitDefMap.mex) or (fCmd == -ctx.unitDefMap.mex)
              local desiredPri = (mStall and hasUnfinishedMex) and (doingMex and 2 or 0) or 1
              Spring.GiveOrderToUnit(uID, CMD_PRIORITY, {desiredPri}, {})
            end
          end

          for _, bID in ipairs(Spring.GetTeamUnits(tID)) do
            local def = UnitDefs[Spring.GetUnitDefID(bID) or -1]
            if def and def.isBuilder and not def.isFactory and not def.isBuilding and def.canMove and not def.canResurrect and not Spring.GetUnitIsBuilding(bID) then
              local isCom = def.customParams and def.customParams.iscommander
              local ux, _, uz = Spring.GetUnitPosition(bID)
              local q = Spring.GetUnitCommands(bID, 1)
              local fCmd = q and q[1] and q[1].id
              local fPar = q and q[1] and q[1].params and q[1].params[1]
              local headingToMex = (fCmd == -ctx.unitDefMap.mex)
              local bestBP, bestD = nil, 650^2
              for _, bp in ipairs(slowBPs) do
                local outOfComLeash = isCom and (((bp.x - ctx.homeX)^2 + (bp.z - ctx.homeZ)^2) > 520^2)
                if (bp.major or not headingToMex) and not outOfComLeash then
                  local d = (ux - bp.x)^2 + (uz - bp.z)^2
                  if d < bestD then bestD, bestBP = d, bp end
                end
              end
              if bestBP and not (fCmd == CMD.REPAIR and fPar == bestBP.id) then
                Spring.GiveOrderToUnit(bID, CMD.REPAIR, {bestBP.id}, {"alt"})
              end
            end
          end

          if (eCur / math.max(eStor, 1)) < 0.22 or (eCur < 100 and eInc < ePull) then
            local alreadyBuildingE = false
            for _, bID in ipairs(Spring.GetTeamUnits(tID)) do
              local bDef = UnitDefs[Spring.GetUnitDefID(bID) or -1]
              if bDef and bDef.isBuilder and not bDef.isFactory then
                local tgt = Spring.GetUnitIsBuilding(bID)
                local tDef = tgt and UnitDefs[Spring.GetUnitDefID(tgt) or -1]
                if tDef and ((tDef.energyMake or 0) > 0 or (tDef.windGenerator or 0) > 0) then alreadyBuildingE = true break end
                for _, cmd in ipairs(Spring.GetUnitCommands(bID, 4) or {}) do
                  if cmd.id == -ctx.unitDefMap.wind or cmd.id == -ctx.unitDefMap.solar or cmd.id == -ctx.unitDefMap.advsolar then
                    alreadyBuildingE = true; break
                  end
                end
              end
            end
            if not alreadyBuildingE then
              executeAction(ctx, 2)
            end
          end
        end
      end
    end
    if frame % 45 ~= 0 then return end
    for tID, ctx in pairs(teams) do
      if ctx and ctx.active then
        if isRecordMode and tID == 0 then
          Spring.Echo("RL_DEMO:" .. lastDemoAct .. "|" .. buildStatePayload(ctx, frame))
          lastDemoAct = 0
        else
          ctx.apmTokens = math.min(MAX_TOKENS, ctx.apmTokens + 1.0)
          local tag = (tID == 0) and "RL_STATE:" or "RL_STATE_1:"
          Spring.Echo(tag .. buildStatePayload(ctx, frame))
          ctx.wastedAct = 0
        end
      end
    end
  end

  function gadget:RecvLuaMsg(msg)
    if not msg then return end
    local teamStr, actStr = msg:match("^RL_ACT:(%d+):(%d+)$")
    if not actStr then actStr = msg:match("^RL_ACT:(%d+)$"); teamStr = "0" end
    local ctx = teams[tonumber(teamStr) or 0]
    if actStr and ctx and ctx.active then
      local act = tonumber(actStr) or 0; ctx.lastAct = act
      if ctx.id == 0 then Spring.Echo("RL_ACT_RECV:" .. act) end
      if act > 0 and ctx.apmTokens >= 1.0 then
        ctx.apmTokens = ctx.apmTokens - 1.0
        if not executeAction(ctx, act) then ctx.wastedAct = 1; if ctx.id == 0 then Spring.Echo("RL_ACT_FAIL:" .. act) end end
      end
    end
  end

else
  local lastSeq0, lastSeq1 = -1, -1
  function gadget:GameFrame(frame)
    if frame == 30 and tostring(Game.modName or ""):find("BAR RL") then
      local spd = (Spring.GetViewGeometry and select(1, Spring.GetViewGeometry()) <= 16) and "20" or "2"
      Spring.SendCommands("cheat", "setminspeed " .. spd, "setmaxspeed " .. spd, "speed " .. spd)
    end
    if frame % 3 ~= 0 then return end
    local raw0 = VFS.LoadFile("LuaUI/Config/rl_action.txt", VFS.RAW)
    if raw0 then
      local seq, cmd = raw0:match("^(%d+):(%d+)")
      seq = tonumber(seq)
      if seq and seq > lastSeq0 then lastSeq0 = seq; if (tonumber(cmd) or 0) > 0 then Spring.SendLuaRulesMsg("RL_ACT:0:" .. tonumber(cmd)) end end
    end
    local raw1 = VFS.LoadFile("LuaUI/Config/rl_action_1.txt", VFS.RAW)
    if raw1 then
      local seq, cmd = raw1:match("^(%d+):(%d+)")
      seq = tonumber(seq)
      if seq and seq > lastSeq1 then lastSeq1 = seq; if (tonumber(cmd) or 0) > 0 then Spring.SendLuaRulesMsg("RL_ACT:1:" .. tonumber(cmd)) end end
    end
  end
end
