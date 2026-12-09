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
  local function findBuilder(ctx, preferT2, maxQ, preferCom)
    local bestUnit, bestScore = nil, 999
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      if dID ~= ctx.unitDefMap.assist_bot and def and def.isBuilder and not def.isFactory and not def.isBuilding and def.canMove and not def.canResurrect then
        local isCom = def.customParams and def.customParams.iscommander
        if not (preferT2 and (def.techLevel or 1) < 2) then
          local q = Spring.GetUnitCommands(uID, 5)
          local qLen = (q and #q) or 0
          if qLen == 1 and q[1] and (q[1].id == CMD.GUARD or q[1].id == CMD.REPAIR) then qLen = 0 end
          if Spring.GetUnitIsBuilding(uID) then qLen = qLen + 1 end
          local score = qLen + (preferCom and (isCom and 0.0 or 0.5) or (isCom and 0.5 or 0.0))
          if qLen < (maxQ or 3) and score < bestScore then bestScore, bestUnit = score, uID end
        end
      end
    end
    return bestUnit, (bestScore >= 1.0)
  end

  local function placeAtAnchor(ctx, buildDefID, ax, az, maxR, step, pad, preferT2, preferCom)
    if not buildDefID then return false end
    local builder, isBusy = findBuilder(ctx, preferT2, 3, preferCom)
    if not builder then return false end
    local opts = isBusy and {"shift"} or {}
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
      if px and hasBuildingClearance(ctx, buildDefID, px, pz, pad) and Spring.TestBuildOrder(buildDefID, px, py, pz, 0) > 0 then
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
      if getLaneIdx(ctx, s.x, s.z) == laneIdx and dE <= dH * 1.4 and not hasTurretOrComNear(ctx, s.x, s.z, 520) then
        spots[#spots + 1] = {x = s.x, z = s.z, d = dH}
      end
    end
    if #spots == 0 then return false end
    table.sort(spots, function(a, b) return a.d < b.d end)
    local packSize = math.min(#raiders, 5)
    for i = 1, packSize do
      local uID = raiders[i]
      ctx.unitRole[uID] = {role = "raid_" .. laneIdx, untilFrame = nowF + 450}
      for j = 1, math.min(#spots, 3) do
        local sp = spots[j]
        Spring.GiveOrderToUnit(uID, CMD.FIGHT, {sp.x, Spring.GetGroundHeight(sp.x, sp.z), sp.z}, (j == 1) and {} or {"shift"})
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
    local take = isAllIn and #pool or math.max(4, math.ceil(#pool * 0.50))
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
    local dur = isAllIn and 750 or 450
    for i = 1, math.min(take, #pool) do
      local uID = pool[i]
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      local role = getUnitRole(def)
      ctx.unitRole[uID] = {role = isAllIn and "allin" or ("push_" .. laneIdx), untilFrame = nowF + dur}
      local wx, wz = tx, tz
      if role == "skirm" then
        local ax, az = ctx.homeX - tx, ctx.homeZ - tz
        local aLen = math.max(math.sqrt(ax * ax + az * az), 1)
        wx = math.max(100, math.min(mapX - 100, tx + (ax / aLen) * 320))
        wz = math.max(100, math.min(mapZ - 100, tz + (az / aLen) * 320))
      end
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

    if (mRatio > 0.55 and mInc > mPull + 3.0 and uMap.nano) or (f1 and eRatio > 0.70 and eInc > ePull + 25) then
      mask[4] = 1 -- Act 3: Build Nano / Converter
    end
    if (not f1 and starterE >= 1) or (f1 and not f2 and mInc >= 16.0 and eInc >= 380.0) then
      mask[5] = 1 -- Act 4: Build / Upgrade Lab (T1 -> T2)
    end
    if f1 and not fAir and uMap.airlab and mInc >= 14.0 and eInc >= 320.0 then
      mask[6] = 1 -- Act 5: Build Aircraft Plant
    end
    if f1 and mInc >= 6.0 and findBuilder(ctx, false, 3) then
      mask[7] = 1 -- Act 6: Fortify Mexes & Radar
    end

    local rezCnt, t1Cons, t2Cons = 0, 0, 0
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      if dID == uMap.rez then rezCnt = rezCnt + 1
      elseif dID == uMap.con1 then t1Cons = t1Cons + 1
      elseif dID == uMap.con2 then t2Cons = t2Cons + 1 end
    end
    if rezCnt >= 1 then mask[8] = 1 end -- Act 7: Rez / Reclaim

    local f1Open = f1 and (getFactoryQueueLen(f1) < 3)
    if f1Open then
      if uMap.raider then mask[9] = 1 end -- Act 8: Queue Raiders
      if mInc >= 12.0 and (uMap.assault or uMap.skirm) then mask[10] = 1 end -- Act 9: Queue Mainline T1
    end
    local f2Idle = f2 and (not Spring.GetUnitIsBuilding(f2)) and (getFactoryQueueLen(f2) == 0)
    if (f2Idle and uMap.con2 and ctx.t2BundlesQueued < 1 and t2Cons == 0) or (f1Open and uMap.con1 and (t1Cons + t2Cons) < 4) then
      mask[11] = 1 -- Act 10: Queue Constructor / Rez
    end
    local bundlePending = f2 and (ctx.t2BundlesQueued >= 1) and (t2Cons == 0) and (Spring.GetUnitIsBuilding(f2) ~= nil or getFactoryQueueLen(f2) > 0)
    if f2 and not bundlePending and getFactoryQueueLen(f2) < 3 then mask[12] = 1 end -- Act 11: Queue T2 Combat
    if fAir and getFactoryQueueLen(fAir) < 3 then mask[13] = 1 end -- Act 12: Queue Aircraft

    local raiders, mainArmy = 0, 0
    for _, uID in ipairs(getCombatUnits(ctx)) do
      local r = getUnitRole(UnitDefs[Spring.GetUnitDefID(uID) or -1])
      if r == "raider" then raiders = raiders + 1 else mainArmy = mainArmy + 1 end
    end
    if raiders >= 1 then mask[14], mask[15], mask[16] = 1, 1, 1 end -- Acts 13..15: Raid Left/Center/Right
    if mainArmy >= 2 then mask[17], mask[18], mask[19] = 1, 1, 1 end -- Acts 16..18: Push Left/Center/Right
    if (raiders + mainArmy) >= 6 then mask[20] = 1 end -- Act 19: All-In Enemy Base
    if (raiders + mainArmy) >= 1 then mask[21] = 1 end -- Act 20: Defend & Retreat Wounded
    return mask
  end
  local function buildBestMex(ctx)
    if #metalSpots == 0 then scanMetalSpots() end
    local builder = findBuilder(ctx, false, 3)
    if not builder or not ctx.unitDefMap.mex then return false end
    local bx, _, bz = Spring.GetUnitPosition(builder)
    local bestS, bestD, bestIdx = nil, math.huge, nil
    for idx, s in ipairs(metalSpots) do
      if (ctx.pendingMexSpots[idx] or 0) <= Spring.GetGameFrame() and (Spring.GetGroundHeight(s.x, s.z) or 0) >= -18 then
        if not hasTurretOrComNear(ctx, s.x, s.z, 420) and #Spring.GetUnitsInCylinder(s.x, s.z, 64, ctx.id) == 0 then
          local d = (s.x - bx)^2 + (s.z - bz)^2
          if d < bestD then bestD, bestS, bestIdx = d, s, idx end
        end
      end
    end
    if not bestS then return false end
    local px, py, pz = Spring.Pos2BuildPos(ctx.unitDefMap.mex, bestS.x, 0, bestS.z)
    if px and Spring.TestBuildOrder(ctx.unitDefMap.mex, px, py, pz, 0) > 0 then
      ctx.pendingMexSpots[bestIdx] = Spring.GetGameFrame() + 1200
      Spring.GiveOrderToUnit(builder, -ctx.unitDefMap.mex, {px, py, pz, 0}, {})
      return true
    end
    return false
  end

  local function executeAction(ctx, act)
    local uMap = ctx.unitDefMap
    local f1, f2, fAir = findFactory(ctx, 1), findFactory(ctx, 2), findFactory(ctx, "air")
    local _, _, _, mInc = Spring.GetTeamResources(ctx.id, "metal")
    local _, _, _, eInc = Spring.GetTeamResources(ctx.id, "energy")
    if act == 0 then return true
    elseif act == 1 then return buildBestMex(ctx)
    elseif act == 2 then
      local fx, fz = getEnergyFarmAnchor(ctx)
      if f2 and uMap.fusion and mInc >= 18.0 and eInc >= 420.0 then
        return placeAtAnchor(ctx, uMap.fusion, fx, fz, 420, 64, 56, true, false)
      elseif eInc >= 200.0 and uMap.advsolar then
        return placeAtAnchor(ctx, uMap.advsolar, fx, fz, 420, 64, 48, false, false)
      end
      local eDef = ((Game.windMax or 0) > 12 and uMap.wind) or uMap.solar
      local ax, az = f1 and fx or ctx.homeX, f1 and fz or ctx.homeZ
      return placeAtAnchor(ctx, eDef, ax, az, 360, 48, 36, false, not f1)
    elseif act == 3 then
      local fx, fz = getEnergyFarmAnchor(ctx)
      if f1 and eInc >= 250.0 and uMap.converter then
        local cDef = (f2 and uMap.converter_t2) or uMap.converter
        return placeAtAnchor(ctx, cDef, fx, fz, 420, 56, 44, f2 ~= nil, false)
      elseif f1 and uMap.nano then
        local lx, _, lz = Spring.GetUnitPosition(f1)
        local midX, midZ = ((lx or ctx.homeX) + fx) * 0.5, ((lz or ctx.homeZ) + fz) * 0.5
        return placeAtAnchor(ctx, uMap.nano, midX, midZ, 260, 48, 40, false, false)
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
      return f1 and not fAir and placeAtAnchor(ctx, uMap.airlab, ctx.homeX, ctx.homeZ, 520, 48, 44, false, false) or false
    elseif act == 6 then
      for _, mID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        if Spring.GetUnitDefID(mID) == uMap.mex and uMap.llt then
          local mx, _, mz = Spring.GetUnitPosition(mID)
          if mx and #Spring.GetUnitsInCylinder(mx, mz, 360, ctx.id) <= 1 then
            return placeAtAnchor(ctx, uMap.llt, mx, mz, 140, 48, 24, false, false)
          end
        end
      end
      return uMap.radar and placeAtAnchor(ctx, uMap.radar, ctx.homeX, ctx.homeZ, 500, 64, 32, false, false) or false
    elseif act == 7 then
      for _, fID in ipairs(Spring.GetAllFeatures()) do
        local mRem = Spring.GetFeatureResources(fID)
        local fx, _, fz = Spring.GetFeaturePosition(fID)
        if mRem and mRem > 20 and fx and fz then
          for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
            if Spring.GetUnitDefID(uID) == uMap.rez then
              Spring.GiveOrderToUnit(uID, CMD.RESURRECT, {fx, Spring.GetGroundHeight(fx, fz), fz, 180}, {})
              Spring.GiveOrderToUnit(uID, CMD.RECLAIM, {fx, Spring.GetGroundHeight(fx, fz), fz, 180}, {"shift"})
            end
          end
          return true
        end
      end
    elseif act == 8 and f1 and uMap.raider then Spring.GiveOrderToUnit(f1, -uMap.raider, {}, {}) return true
    elseif act == 9 and f1 then
      local choices = {}
      if uMap.assault then choices[#choices + 1] = uMap.assault end
      if uMap.skirm then choices[#choices + 1] = uMap.skirm end
      if uMap.riot then choices[#choices + 1] = uMap.riot end
      if #choices > 0 then Spring.GiveOrderToUnit(f1, -choices[math.random(#choices)], {}, {}) return true end
    elseif act == 10 then
      if f2 and uMap.con2 and ctx.t2BundlesQueued < 1 then
        ctx.t2BundlesQueued = 1
        Spring.GiveOrderToUnit(f2, -uMap.con2, {}, {})
        if uMap.assist_bot then
          Spring.GiveOrderToUnit(f2, -uMap.assist_bot, {}, {"shift"})
          Spring.GiveOrderToUnit(f2, -uMap.assist_bot, {}, {"shift"})
        end
        return true
      elseif f1 and uMap.con1 then Spring.GiveOrderToUnit(f1, -uMap.con1, {}, {}) return true end
    elseif act == 11 and f2 then
      local c = {uMap.t2_brawler, uMap.t2_skirm, uMap.t2_sniper}
      local pick = c[math.random(#c)]
      if pick then Spring.GiveOrderToUnit(f2, -pick, {}, {}) return true end
    elseif act == 12 and fAir then
      local pick = uMap.air_fighter or uMap.air_bomber
      if pick then Spring.GiveOrderToUnit(fAir, -pick, {}, {}) return true end
    elseif act >= 13 and act <= 15 then return orderLaneRaid(ctx, act - 12)
    elseif act >= 16 and act <= 18 then return orderLanePush(ctx, act - 15, false)
    elseif act == 19 then return orderLanePush(ctx, 2, true)
    elseif act == 20 then
      local hy = Spring.GetGroundHeight(ctx.homeX, ctx.homeZ)
      for _, uID in ipairs(getCombatUnits(ctx)) do
        local hp, maxHp = Spring.GetUnitHealth(uID)
        if hp and maxHp and (hp / maxHp) < 0.50 then Spring.GiveOrderToUnit(uID, CMD.MOVE, {ctx.homeX, hy, ctx.homeZ}, {}) end
      end
      return true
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
    for i = 1, 3 do
      lanes[i] = {ally = 0, enVis = 0, radar = 0, enCon = 0, sdef = 0, com = 0, dist = 1.0, hasRad = 0, myMex = 0, enMex = 0, wreck = 0, dmg = ((frame - ctx.laneDamageFrame[i]) <= 150) and 1 or 0}
    end
    local base = {sdef = 0, army = 0, radar = 0, com = 0, labs = 0, allyAtBase = 0}
    local radPoints = {}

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
    local laneCovSum = 0
    for i = 1, 3 do
      local off = (i == 1 and -1 or (i == 3 and 1 or 0)) * (math.min(mapX, mapZ) * 0.26)
      local mx, mz = ctx.homeX + fx * (len * 0.5) + rx * off, ctx.homeZ + fz * (len * 0.5) + rz * off
      for _, rp in ipairs(radPoints) do
        if ((rp.x - mx)^2 + (rp.z - mz)^2) <= rp.r^2 then lanes[i].hasRad = 1; laneCovSum = laneCovSum + 1; break end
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
        rads = radCnt, rad_cov = laneCovSum / 3.0, moho_rat = t2Mex / math.max(t1Mex + t2Mex, 1),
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

  function gadget:GameStart()
    isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
    matchStarted = true; scanMetalSpots()
    for _, tID in ipairs(Spring.GetTeamList()) do
      if tID ~= Spring.GetGaiaTeamID() then
        local ctx = getTeamCtx(tID); resolveDefs(ctx); ctx.active = (tID == 0)
        for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
          local x, _, z = Spring.GetUnitPosition(uID)
          if x and z then ctx.homeX, ctx.homeZ, ctx.enemyX, ctx.enemyZ = x, z, mapX - x, mapZ - z; break end
        end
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
              local hit, tx, tz = hasTurretOrComNear(ctx, ux, uz, 500)
              if hit and tx then
                local ax, az = ux - tx, uz - tz; local l = math.max(math.sqrt(ax*ax + az*az), 1)
                local s = (uID % 2 == 0) and 1 or -1
                local bx, bz = math.max(80, math.min(mapX - 80, tx + (ax/l)*560 + (-az/l)*s*340)), math.max(80, math.min(mapZ - 80, tz + (az/l)*560 + (ax/l)*s*340))
                Spring.GiveOrderToUnit(uID, CMD.MOVE, {bx, Spring.GetGroundHeight(bx, bz), bz}, {"alt"})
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
          end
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
            elseif dID == ctx.unitDefMap.assist_bot and (#(Spring.GetUnitCommands(uID, 1) or {}) == 0) then
              local t2c = nil
              for _, cID in ipairs(Spring.GetTeamUnits(tID)) do if Spring.GetUnitDefID(cID) == ctx.unitDefMap.con2 then t2c = cID break end end
              local tgt = t2c or findFactory(ctx, 2) or findFactory(ctx, 1)
              if tgt then Spring.GiveOrderToUnit(uID, CMD.GUARD, {tgt}, {}) end
            end
          end
        end
      end
    end
    if frame % 75 ~= 0 then return end
    local ctx = teams[0]
    if ctx and ctx.active then
      if isRecordMode then
        Spring.Echo("RL_DEMO:" .. lastDemoAct .. "|" .. buildStatePayload(ctx, frame))
        lastDemoAct = 0
      else
        ctx.apmTokens = math.min(MAX_TOKENS, ctx.apmTokens + 1.5)
        Spring.Echo("RL_STATE:" .. buildStatePayload(ctx, frame))
        ctx.wastedAct = 0
      end
    end
  end

  function gadget:RecvLuaMsg(msg)
    local actStr = msg and msg:match("^RL_ACT:(%d+)$")
    local ctx = teams[0]
    if actStr and ctx and ctx.active then
      local act = tonumber(actStr) or 0; ctx.lastAct = act
      if act > 0 and ctx.apmTokens >= 1.0 then
        ctx.apmTokens = ctx.apmTokens - 1.0
        if not executeAction(ctx, act) then ctx.wastedAct = 1 end
      end
    end
  end
else
  local lastSeq = -1
  function gadget:GameFrame(frame)
    if frame == 30 and tostring(Game.modName or ""):find("BAR RL") then
      local spd = (Spring.GetViewGeometry and select(1, Spring.GetViewGeometry()) <= 16) and "20" or "2"
      Spring.SendCommands("cheat", "setminspeed " .. spd, "setmaxspeed " .. spd, "speed " .. spd)
    end
    if frame % 5 ~= 0 then return end
    local raw = VFS.LoadFile("LuaUI/Config/rl_action.txt", VFS.RAW)
    local seq, cmd = raw and raw:match("^(%d+):(%d+)")
    if seq and tonumber(seq) > lastSeq then
      lastSeq = tonumber(seq)
      if (tonumber(cmd) or 0) > 0 then Spring.SendLuaRulesMsg("RL_ACT:" .. tonumber(cmd)) end
    end
  end
end
