function gadget:GetInfo()
  return {
    name = "RL_Bridge_Gadget",
    desc = "v8 Human-Paced Strategic MaskablePPO Bridge",
    author = "BAR-RL",
    date = "2026",
    license = "MIT",
    layer = 0,
    enabled = true
  }
end

if gadgetHandler:IsSyncedCode() then
  local mapX, mapZ = Game.mapSizeX, Game.mapSizeZ
  local mapDiag = math.sqrt(mapX * mapX + mapZ * mapZ)
  local DECISION_INTERVAL = 45
  local CONTROLLER_INTERVAL = 15
  local MAX_APM = 150.0
  local APM_PER_FRAME = MAX_APM / (60.0 * 30.0)
  local PLAN_DURATION = 900
  local WRECK_MEMORY_FRAMES = 2700
  local THREAT_MEMORY_FRAMES = 900
  local metalSpots = {}
  local teams = {}
  local matchStarted = false
  local gameOver = false
  local winningAlly = -1
  local isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
  local lastDemoPlan = 0
  local lastDemoPlanUntil = -1

  local PLAN_NAMES = {
    "hold",
    "economy",
    "production",
    "technology",
    "raider_pressure",
    "line_pressure",
    "air_t2",
    "reclaim",
    "defend",
    "all_in"
  }

  local function getTeamCtx(tID)
    if not teams[tID] then
      teams[tID] = {
        id = tID,
        active = (tID == 0),
        apmTokens = 10.0,
        commandCount = 0,
        failedPlans = 0,
        plan = 0,
        planStarted = 0,
        planUntil = 0,
        planProgress = 0,
        lastAction = 0,
        lastActionFrame = -999,
        wastedAction = 0,
        lastFailure = "none",
        homeX = mapX * 0.20,
        homeZ = mapZ * 0.20,
        enemyX = mapX * 0.80,
        enemyZ = mapZ * 0.80,
        enemyBaseX = mapX * 0.80,
        enemyBaseZ = mapZ * 0.80,
        enemyBaseConfirmed = false,
        farmX = nil,
        farmZ = nil,
        unitDefMap = {},
        pendingMexSpots = {},
        knownWrecks = {},
        laneDamageFrame = {0, 0, 0},
        unitRole = {},
        threatMemory = {},
        baseConID = nil,
        baseConUntil = 0,
        commanderBuildUntil = 3600,
        pathCache = {},
        pathRejects = 0,
        lostEco = 0,
        lostCons = 0,
        lastMexOrderFrame = -999,
        wreckMetalRecovered = 0,
        wreckMetalLost = 0,
        t2BundleQueued = 0
      }
    end
    return teams[tID]
  end

  local function clamp(v, lo, hi)
    return math.max(lo, math.min(hi, v))
  end

  local function getLaneIdx(ctx, wx, wz)
    local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
    local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
    local fx, fz = dx / len, dz / len
    local rx, rz = -fz, fx
    local cross = (wx - ctx.homeX) * rx + (wz - ctx.homeZ) * rz
    local halfWidth = math.min(mapX, mapZ) * 0.16
    if cross < -halfWidth then return 1 end
    if cross > halfWidth then return 3 end
    return 2
  end

  local function getUnitRole(def)
    if not def then return "raider" end
    if def.canFly then return "air" end
    if (def.techLevel or 1) >= 2 then return "t2" end
    if (def.maxWeaponRange or 0) >= 420 then return "skirm" end
    if (def.speed or 0) >= 85 then return "raider" end
    return "riot_assault"
  end

  local function isCommander(def)
    return def and def.customParams and def.customParams.iscommander
  end

  local function canFightUnit(unitID, def)
    if not isCommander(def) then return true end
    local hp, maxHp = Spring.GetUnitHealth(unitID)
    return hp and maxHp and hp / math.max(maxHp, 1) >= 0.65 or false
  end

  local function resolveDefs(ctx)
    local side = select(5, Spring.GetTeamInfo(ctx.id)) or "armada"
    local prefix = (side:lower():find("cortex")) and "cor" or "arm"
    local isArm = prefix == "arm"
    local names = {
      mex = prefix .. "mex",
      solar = prefix .. "solar",
      advsolar = prefix .. "advsol",
      wind = prefix .. "win",
      nano = prefix .. "nanotc",
      llt = prefix .. "llt",
      hlt = prefix .. "hlt",
      radar = prefix .. "rad",
      converter = prefix .. "makr",
      converter_t2 = prefix .. "mmkr",
      lab1 = prefix .. "lab",
      lab2 = prefix .. "alab",
      airlab = prefix .. "ap",
      t2_mex = prefix .. "moho",
      fusion = prefix .. "fus",
      con1 = prefix .. "ck",
      con2 = prefix .. "ack",
      assist_bot = isArm and "armfark" or "corfast",
      scout = isArm and "armflea" or "corak",
      raider = isArm and "armpw" or "corak",
      riot = isArm and "armham" or "corthud",
      assault = isArm and "armwar" or "corstorm",
      skirm = isArm and "armrock" or "corstorm",
      aa = isArm and "armjeth" or "corcrash",
      rez = isArm and "armrectr" or "cornecro",
      t2_brawler = isArm and "armzeus" or "corcan",
      t2_skirm = isArm and "armfido" or "cormort",
      t2_sniper = isArm and "armsnipe" or "corhrk",
      air_scout = isArm and "armpeep" or "corfink",
      air_fighter = isArm and "armfig" or "corveng",
      air_bomber = isArm and "armthund" or "corshad"
    }
    for key, unitName in pairs(names) do
      if UnitDefNames[unitName] then ctx.unitDefMap[key] = UnitDefNames[unitName].id end
    end
  end

  local function scanMetalSpots()
    metalSpots = {}
    local rawSpots = (GG and GG.metalSpots) or (WG and WG.metalSpots)
    if rawSpots and #rawSpots > 0 then
      for _, spot in ipairs(rawSpots) do
        if spot.x and spot.z then
          metalSpots[#metalSpots + 1] = {x = spot.x, z = spot.z}
        end
      end
    end
    if #metalSpots == 0 then
      local squareSize = Game.metalMapSquareSize or 16
      for mx = 0, math.floor(mapX / squareSize) - 1 do
        for mz = 0, math.floor(mapZ / squareSize) - 1 do
          local wx = mx * squareSize + squareSize * 0.5
          local wz = mz * squareSize + squareSize * 0.5
          if (Spring.GetMetalAmount(mx, mz) or 0) > 0 then
            local close = false
            for _, spot in ipairs(metalSpots) do
              if (spot.x - wx)^2 + (spot.z - wz)^2 < 120^2 then
                close = true
                break
              end
            end
            if not close then
              metalSpots[#metalSpots + 1] = {x = wx, z = wz}
            end
          end
        end
      end
    end
  end

  local function findFactory(ctx, tier)
    local targetDef = (tier == 2 and ctx.unitDefMap.lab2)
      or (tier == "air" and ctx.unitDefMap.airlab)
      or ctx.unitDefMap.lab1
    if not targetDef then return nil end
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(unitID) == targetDef then return unitID end
    end
    return nil
  end

  local function getFactoryQueueLen(factoryID, filterDefID)
    if not factoryID then return 999 end
    local queue = Spring.GetFullBuildQueue and Spring.GetFullBuildQueue(factoryID)
    if not queue then return 0 end
    local total = 0
    for _, entry in ipairs(queue) do
      for defID, count in pairs(entry) do
        if not filterDefID or defID == filterDefID then total = total + count end
      end
    end
    return total
  end

  local function getUnitCommands(unitID)
    return Spring.GetUnitCommands(unitID, 8) or {}
  end

  local function getPathInfo(ctx, unitID, tx, tz)
    if not unitID or not tx or not tz then
      return {reachable = false, length = math.huge, direct = math.huge, detour = math.huge}
    end
    local key = string.format("%d:%d:%d", unitID, math.floor(tx / 96), math.floor(tz / 96))
    local now = Spring.GetGameFrame()
    local cached = ctx.pathCache[key]
    if cached and now - cached.frame < 300 then return cached end

    local defID = Spring.GetUnitDefID(unitID)
    local moveDef = defID and UnitDefs[defID] and UnitDefs[defID].moveDef
    local moveID = moveDef and moveDef.id
    local bx, by, bz = Spring.GetUnitPosition(unitID)
    local direct = bx and math.sqrt((tx - bx)^2 + (tz - bz)^2) or math.huge
    local result = {
      reachable = false,
      length = math.huge,
      direct = direct,
      detour = math.huge,
      frame = now
    }
    if not moveID or not bx then
      ctx.pathCache[key] = result
      return result
    end
    local ty = Spring.GetGroundHeight(tx, tz) or 0
    if Spring.TestMoveOrder and not Spring.TestMoveOrder(defID, tx, ty, tz) then
      ctx.pathCache[key] = result
      return result
    end
    if not Spring.RequestPath then
      ctx.pathCache[key] = result
      return result
    end
    local path = Spring.RequestPath(moveID, bx, by, bz, tx, ty, tz, 48)
    local points = path and path.GetPathWayPoints and path:GetPathWayPoints()
    if not points or #points < 2 then
      ctx.pathCache[key] = result
      return result
    end
    local length = 0
    for i = 2, #points do
      local dx = points[i][1] - points[i - 1][1]
      local dz = points[i][3] - points[i - 1][3]
      length = length + math.sqrt(dx * dx + dz * dz)
    end
    result.reachable = true
    result.length = length
    result.detour = length / math.max(direct, 1)
    ctx.pathCache[key] = result
    return result
  end

  local function isEfficientPath(ctx, unitID, tx, tz, maxLength, maxDetour)
    local path = getPathInfo(ctx, unitID, tx, tz)
    if not path.reachable or path.length > maxLength or path.detour > maxDetour then
      return false
    end
    return true
  end

  local function findReachableTarget(ctx, unitID, tx, tz, radius, maxLength, maxDetour)
    local candidates = {{x = tx, z = tz, d = 0}}
    for r = 96, radius, 96 do
      for angle = 0, math.pi * 1.75, math.pi * 0.25 do
        candidates[#candidates + 1] = {
          x = clamp(tx + math.cos(angle) * r, 96, mapX - 96),
          z = clamp(tz + math.sin(angle) * r, 96, mapZ - 96),
          d = r
        }
      end
    end
    table.sort(candidates, function(a, b) return a.d < b.d end)
    for _, candidate in ipairs(candidates) do
      local path = getPathInfo(ctx, unitID, candidate.x, candidate.z)
      if path.reachable and path.length <= maxLength and path.detour <= maxDetour then
        return candidate.x, candidate.z, path
      end
    end
    ctx.pathRejects = ctx.pathRejects + 1
    return nil
  end

  local function hasCommand(unitID, commandID)
    for _, command in ipairs(getUnitCommands(unitID)) do
      if command.id == commandID then return true end
    end
    return false
  end

  local function issueCommand(ctx, unitID, commandID, params, options)
    if not unitID then
      ctx.lastFailure = "command_no_unit"
      return false
    end
    if ctx.apmTokens < 1.0 then
      ctx.lastFailure = "apm_budget"
      return false
    end
    Spring.GiveOrderToUnit(unitID, commandID, params or {}, options or {})
    ctx.apmTokens = ctx.apmTokens - 1.0
    ctx.commandCount = ctx.commandCount + 1
    ctx.lastFailure = "none"
    return true
  end

  local function getBuilders(ctx, includeCommander)
    local builders = {}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      if def and def.isBuilder and not def.isFactory and def.canMove
        and (isCommander(def) or not def.canResurrect)
        and (includeCommander or not isCommander(def)) then
        builders[#builders + 1] = unitID
      end
    end
    return builders
  end

  local function canBuilderLeaveBase(ctx, unitID)
    local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
    local frame = Spring.GetGameFrame()
    if isCommander(def) and frame < ctx.commanderBuildUntil then
      return true
    end
    if not ctx.baseConID or not Spring.ValidUnitID(ctx.baseConID) then
      local builders = getBuilders(ctx, false)
      local best, bestDistance = nil, math.huge
      for _, builderID in ipairs(builders) do
        local x, _, z = Spring.GetUnitPosition(builderID)
        if x then
          local distance = (x - ctx.homeX)^2 + (z - ctx.homeZ)^2
          if distance < bestDistance then best, bestDistance = builderID, distance end
        end
      end
      ctx.baseConID = best
      if not ctx.baseConID and isCommander(def) then
        ctx.baseConID = unitID
      end
    end
    return ctx.baseConID ~= nil and unitID ~= ctx.baseConID
  end

  local function canBuilderReachSite(ctx, unitID, targetX, targetZ, homeRadius)
    if canBuilderLeaveBase(ctx, unitID) then return true end
    if unitID ~= ctx.baseConID then return false end
    local x, _, z = Spring.GetUnitPosition(unitID)
    if not x or not targetX or not targetZ then return false end
    local dx, dz = x - targetX, z - targetZ
    return dx * dx + dz * dz <= homeRadius * homeRadius
  end

  local function getAvailableBuilder(ctx, preferT2, targetX, targetZ)
    local best, bestScore = nil, math.huge
    for _, unitID in ipairs(getBuilders(ctx, true)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      if def and (not preferT2 or (def.techLevel or 1) >= 2) then
        local ux, _, uz = Spring.GetUnitPosition(unitID)
        local targetDistance = targetX and ux and math.sqrt((ux - targetX)^2 + (uz - targetZ)^2) or 0
        if targetX and targetDistance > 700 and not canBuilderLeaveBase(ctx, unitID) then
          -- Keep the designated base constructor near the home economy.
        else
          local queue = getUnitCommands(unitID)
          local queuePenalty = #queue * 1.5
          local path = targetX and getPathInfo(ctx, unitID, targetX, targetZ) or nil
          if not targetX or (path.reachable and path.detour <= 1.65) then
            local distance = path and path.length / 500.0 or 0
            local commanderPenalty = isCommander(def) and 0.30 or 0
            local score = queuePenalty + distance + commanderPenalty
            if score < bestScore then best, bestScore = unitID, score end
          end
        end
      end
    end
    return best
  end

  local function hasPendingBuildOrder(ctx, buildDefID)
    if not buildDefID then return false end
    for _, builderID in ipairs(getBuilders(ctx, true)) do
      if hasCommand(builderID, -buildDefID) then return true end
      local targetID = Spring.GetUnitIsBuilding(builderID)
      if targetID and Spring.GetUnitDefID(targetID) == buildDefID then return true end
    end
    return false
  end

  local function hasBuildingClearance(ctx, buildDefID, px, pz, padding)
    local def = UnitDefs[buildDefID or -1]
    if not def then return true end
    local hx = ((def.xsize or 4) * 4) + padding
    local hz = ((def.zsize or 4) * 4) + padding
    if buildDefID ~= ctx.unitDefMap.mex and buildDefID ~= ctx.unitDefMap.t2_mex then
      local minMexClearSq = (math.max(hx, hz) + 64)^2
      for _, spot in ipairs(metalSpots) do
        if (px - spot.x)^2 + (pz - spot.z)^2 < minMexClearSq then return false end
      end
    end
    for _, tier in ipairs({1, 2}) do
      local factory = findFactory(ctx, tier)
      if factory then
        local fx, _, fz = Spring.GetUnitPosition(factory)
        if fx and fz then
          local dx, _, dz = Spring.GetUnitDirection(factory)
          if not dx or (dx == 0 and dz == 0) then
            dx, dz = (mapX * 0.5) - fx, (mapZ * 0.5) - fz
          end
          local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
          local ux, uz = dx / len, dz / len
          local projection = (px - fx) * ux + (pz - fz) * uz
          local perpendicular = math.abs((px - fx) * (-uz) + (pz - fz) * ux)
          if projection > -40 and projection < 440 and perpendicular < 210 then
            return false
          end
          if buildDefID ~= ctx.unitDefMap.nano
            and (px - fx)^2 + (pz - fz)^2 < 250^2 then
            return false
          end
        end
      end
    end
    for _, unitID in ipairs(Spring.GetUnitsInCylinder(px, pz, math.max(hx, hz) + 96, ctx.id)) do
      local otherDef = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      if otherDef and otherDef.isBuilding then
        local ux, _, uz = Spring.GetUnitPosition(unitID)
        if ux and math.abs(px - ux) < (hx + (otherDef.xsize or 4) * 4)
          and math.abs(pz - uz) < (hz + (otherDef.zsize or 4) * 4) then
          return false
        end
      end
    end
    return true
  end

  local function placeBuilding(ctx, buildDefID, anchorX, anchorZ, radius, step, padding, preferT2)
    if not buildDefID then return false end
    local candidates = {}
    for dx = -radius, radius, step do
      for dz = -radius, radius, step do
        local distanceSq = dx * dx + dz * dz
        if distanceSq >= 48^2 and distanceSq <= radius^2 then
          candidates[#candidates + 1] = {
            x = anchorX + dx,
            z = anchorZ + dz,
            d = distanceSq
          }
        end
      end
    end
    table.sort(candidates, function(a, b) return a.d < b.d end)
    local best = nil
    local bestScore = math.huge
    for _, position in ipairs(candidates) do
      local px, py, pz = Spring.Pos2BuildPos(
        buildDefID,
        clamp(position.x, 64, mapX - 64),
        0,
        clamp(position.z, 64, mapZ - 64)
      )
      if px and hasBuildingClearance(ctx, buildDefID, px, pz, padding)
        and Spring.TestBuildOrder(buildDefID, px, py, pz, 0) > 0 then
        for _, builder in ipairs(getBuilders(ctx, true)) do
          local def = UnitDefs[Spring.GetUnitDefID(builder) or -1]
          local bx, _, bz = Spring.GetUnitPosition(builder)
          local targetDistance = bx and math.sqrt((bx - px)^2 + (bz - pz)^2) or 0
          if def and (not preferT2 or (def.techLevel or 1) >= 2)
            and canBuilderReachSite(ctx, builder, px, pz, 700)
            and targetDistance > 96
            and isEfficientPath(ctx, builder, px, pz, math.max(1600, radius * 4), 1.65) then
            local path = getPathInfo(ctx, builder, px, pz)
            local score = path.length + #getUnitCommands(builder) * 500
              + (isCommander(def) and 200 or 0)
            if score < bestScore then
              bestScore = score
              best = {builder = builder, x = px, y = py, z = pz}
            end
          end
        end
      end
    end
    if not best then
      ctx.lastFailure = "building_unreachable"
      return false
    end
    return issueCommand(ctx, best.builder, -buildDefID, {best.x, best.y, best.z, 0}, {})
  end

  local function getEnergyAnchor(ctx)
    if ctx.farmX and ctx.farmZ then return ctx.farmX, ctx.farmZ end
    local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
    local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
    local fx, fz = dx / len, dz / len
    local rx, rz = -fz, fx
    ctx.farmX = clamp(ctx.homeX - fx * 220 + rx * 260, 180, mapX - 180)
    ctx.farmZ = clamp(ctx.homeZ - fz * 220 + rz * 260, 180, mapZ - 180)
    return ctx.farmX, ctx.farmZ
  end

  local function countUnits(ctx, defID)
    if not defID then return 0 end
    local count = 0
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(unitID) == defID then count = count + 1 end
    end
    return count
  end

  local function hasHomeBuilder(ctx)
    if ctx.baseConID and Spring.ValidUnitID(ctx.baseConID) then
      local x, _, z = Spring.GetUnitPosition(ctx.baseConID)
      local def = UnitDefs[Spring.GetUnitDefID(ctx.baseConID) or -1]
      if not isCommander(def) and x and (x - ctx.homeX)^2 + (z - ctx.homeZ)^2 <= 620^2 then
        return true
      end
    end
    for _, unitID in ipairs(getBuilders(ctx, false)) do
      local x, _, z = Spring.GetUnitPosition(unitID)
      if x and (x - ctx.homeX)^2 + (z - ctx.homeZ)^2 <= 620^2 then return true end
    end
    return false
  end

  local function countCombat(ctx)
    local counts = {raider = 0, skirm = 0, riot_assault = 0, t2 = 0, air = 0, total = 0}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      local commanderAllowed = isCommander(def) and hasHomeBuilder(ctx)
      if def and not def.isBuilding and (not def.isBuilder or isCommander(def)) and not def.canResurrect
        and (not isCommander(def) or (commanderAllowed and canFightUnit(unitID, def))) and def.canMove then
        local role = getUnitRole(def)
        counts[role] = (counts[role] or 0) + 1
        counts.total = counts.total + 1
      end
    end
    return counts
  end

  local function getMexCount(ctx)
    return countUnits(ctx, ctx.unitDefMap.mex) + countUnits(ctx, ctx.unitDefMap.t2_mex)
  end

  local function countUnitDef(ctx, defID)
    if not defID then return 0 end
    local count = 0
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(unitID) == defID then count = count + 1 end
    end
    return count
  end

  local function countUnfinishedBuildings(ctx, defID)
    if not defID then return 0 end
    local count = 0
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(unitID) == defID then
        local _, _, _, _, progress = Spring.GetUnitHealth(unitID)
        if progress and progress < 1.0 then count = count + 1 end
      end
    end
    return count
  end

  local function getUnfinishedMexCount(ctx)
    local count = 0
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local defID = Spring.GetUnitDefID(unitID)
      if defID == ctx.unitDefMap.mex or defID == ctx.unitDefMap.t2_mex then
        local _, _, _, _, progress = Spring.GetUnitHealth(unitID)
        if progress and progress < 1.0 then count = count + 1 end
      end
    end
    return count
  end

  local function getResourceState(ctx)
    local mCur, mStor, mPull, mInc = Spring.GetTeamResources(ctx.id, "metal")
    local eCur, eStor, ePull, eInc = Spring.GetTeamResources(ctx.id, "energy")
    local mRatio = mCur / math.max(mStor, 1)
    local eRatio = eCur / math.max(eStor, 1)
    return {
      mCur = mCur,
      mStor = mStor,
      mPull = mPull,
      mInc = mInc,
      eCur = eCur,
      eStor = eStor,
      ePull = ePull,
      eInc = eInc,
      mRatio = mRatio,
      eRatio = eRatio,
      mStall = mRatio < 0.15 and mInc < mPull,
      eStall = eRatio < 0.15 and eInc < ePull,
      mOverflow = mRatio > 0.95 and mInc > mPull + 8,
      eOverflow = eRatio > 0.95 and eInc > ePull + 80
    }
  end

  local function buildMex(ctx)
    if #metalSpots == 0 then scanMetalSpots() end
    local builders = getBuilders(ctx, true)
    if #builders == 0 then
      ctx.lastFailure = "mex_no_builder"
      return false
    end
    if not ctx.unitDefMap.mex then
      ctx.lastFailure = "mex_no_definition"
      return false
    end
    local frame = Spring.GetGameFrame()
    local hasMexCommand = false
    local hasUnfinishedMex = false
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local defID = Spring.GetUnitDefID(unitID)
      if defID == ctx.unitDefMap.mex or defID == ctx.unitDefMap.t2_mex then
        local _, _, _, _, progress = Spring.GetUnitHealth(unitID)
        if progress and progress < 1.0 then hasUnfinishedMex = true end
      end
      for _, command in ipairs(getUnitCommands(unitID)) do
        if command.id == -ctx.unitDefMap.mex then hasMexCommand = true end
      end
    end
    if hasUnfinishedMex or hasMexCommand then return true end
    if ctx.lastMexOrderFrame >= 0 and frame - ctx.lastMexOrderFrame > 120 then
      ctx.pendingMexSpots = {}
      ctx.lastMexOrderFrame = -999
    end
    local candidates = {}
    local nearestHomeDistance = math.huge
    local pendingCount, terrainCount, occupiedCount = 0, 0, 0
    for index, spot in ipairs(metalSpots) do
      local dHome = (spot.x - ctx.homeX)^2 + (spot.z - ctx.homeZ)^2
      nearestHomeDistance = math.min(nearestHomeDistance, dHome)
      if (ctx.pendingMexSpots[index] or 0) > frame then
        pendingCount = pendingCount + 1
      elseif (Spring.GetGroundHeight(spot.x, spot.z) or 0) < -18 then
        terrainCount = terrainCount + 1
      else
        local occupied = false
        for _, unitID in ipairs(Spring.GetUnitsInCylinder(spot.x, spot.z, 64, ctx.id)) do
          local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
          if def and (def.extractsMetal or 0) > 0 then occupied = true break end
        end
        if occupied then
          occupiedCount = occupiedCount + 1
        else
          local px, py, pz = Spring.Pos2BuildPos(ctx.unitDefMap.mex, spot.x, 0, spot.z)
          if px then
            for _, builder in ipairs(builders) do
              if canBuilderReachSite(ctx, builder, px, pz, 700) then
                local path = getPathInfo(ctx, builder, px, pz)
                if path.reachable and path.length <= 1800 and path.detour <= 1.65 then
                  local def = UnitDefs[Spring.GetUnitDefID(builder) or -1]
                  local score = path.length + #getUnitCommands(builder) * 500
                    + (isCommander(def) and 200 or 0)
                  candidates[#candidates + 1] = {
                    index = index,
                    builder = builder,
                    x = spot.x,
                    z = spot.z,
                    px = px,
                    py = py,
                    pz = pz,
                    d = score
                  }
                end
              end
            end
          end
        end
      end
    end
    table.sort(candidates, function(a, b) return a.d < b.d end)
    if #candidates == 0 then
      ctx.pathRejects = ctx.pathRejects + 1
      ctx.lastFailure = string.format(
        "mex_no_candidate:spots=%d:home=%d,%d:nearest=%d:pending=%d:terrain=%d:occupied=%d",
        #metalSpots,
        math.floor(ctx.homeX),
        math.floor(ctx.homeZ),
        math.floor(math.sqrt(nearestHomeDistance)),
        pendingCount,
        terrainCount,
        occupiedCount
      )
      return false
    end
    for _, candidate in ipairs(candidates) do
      local px, py, pz = candidate.px, candidate.py, candidate.pz
      if px and Spring.TestBuildOrder(ctx.unitDefMap.mex, px, py, pz, 0) > 0 then
        if issueCommand(ctx, candidate.builder, -ctx.unitDefMap.mex, {px, py, pz, 0}, {}) then
          ctx.pendingMexSpots[candidate.index] = frame + 1200
          ctx.lastMexOrderFrame = frame
          return true
        end
      end
    end
    ctx.lastFailure = "mex_invalid_placement"
    return false
  end

  local function buildOpeningEnergy(ctx)
    local resources = getResourceState(ctx)
    local windStrong = (Game.windMax or 0) >= 15 and (Game.windMin or 0) >= 6
    local energyDef = windStrong and ctx.unitDefMap.wind or ctx.unitDefMap.solar
    local target = windStrong and 4 or 2
    local count = countUnits(ctx, energyDef)
    if count >= target then return false end
    if hasPendingBuildOrder(ctx, energyDef) then return true end
    local fx, fz = getEnergyAnchor(ctx)
    local useAlt = resources.eRatio < 0.30 or resources.eInc < resources.ePull
    return placeBuilding(ctx, energyDef, fx, fz, 420, 64, 36, false)
  end

  local function buildLab(ctx)
    if findFactory(ctx, 1) or not ctx.unitDefMap.lab1 then return false end
    if getMexCount(ctx) < 1 or getUnfinishedMexCount(ctx) > 0 then return false end
    local windStrong = (Game.windMax or 0) >= 15 and (Game.windMin or 0) >= 6
    local energyDef = windStrong and ctx.unitDefMap.wind or ctx.unitDefMap.solar
    local energyTarget = windStrong and 4 or 2
    if countUnits(ctx, energyDef) < energyTarget
      or hasPendingBuildOrder(ctx, energyDef) then
      return false
    end
    if hasPendingBuildOrder(ctx, ctx.unitDefMap.lab1) then return true end
    return placeBuilding(ctx, ctx.unitDefMap.lab1, ctx.homeX, ctx.homeZ, 420, 48, 32, false)
  end

  local function assistUnfinishedFactory(ctx)
    local factory = findFactory(ctx, 1)
    if not factory then return false end
    local _, _, _, _, progress = Spring.GetUnitHealth(factory)
    if not progress or progress >= 1.0 then return false end
    if hasPendingBuildOrder(ctx, Spring.GetUnitDefID(factory)) then return true end
    local builder = getAvailableBuilder(ctx, false)
    if not builder then return false end
    for _, command in ipairs(getUnitCommands(builder)) do
      if command.id == CMD.REPAIR and command.params and command.params[1] == factory then
        return true
      end
    end
    return issueCommand(ctx, builder, CMD.REPAIR, {factory}, {})
  end

  local function queueOpeningUnits(ctx)
    local factory = findFactory(ctx, 1)
    if not factory then return false end
    local resources = getResourceState(ctx)
    local raiderCount = countUnits(ctx, ctx.unitDefMap.raider)
    local constructorCount = countUnitDef(ctx, ctx.unitDefMap.con1)
      + countUnitDef(ctx, ctx.unitDefMap.con2)
    local unfinishedMajor = countUnfinishedBuildings(ctx, ctx.unitDefMap.lab1)
      + countUnfinishedBuildings(ctx, ctx.unitDefMap.lab2)
      + countUnfinishedBuildings(ctx, ctx.unitDefMap.nano)
      + countUnfinishedBuildings(ctx, ctx.unitDefMap.fusion)
    local desiredConstructors = math.min(6, 2 + math.floor(resources.mInc / 15) + (unfinishedMajor > 0 and 1 or 0))
    local queueLen = getFactoryQueueLen(factory)
    if queueLen >= 5 then return false end
    if raiderCount < 5 and ctx.unitDefMap.raider and resources.mInc >= 4 then
      return issueCommand(ctx, factory, -ctx.unitDefMap.raider, {}, {})
    end
    if constructorCount < desiredConstructors and ctx.unitDefMap.con1 and resources.mInc >= 6 then
      return issueCommand(ctx, factory, -ctx.unitDefMap.con1, {}, {})
    end
    return false
  end

  local function assignBaseConstructor(ctx)
    local builders = getBuilders(ctx, false)
    if #builders == 0 then return end
    if ctx.baseConID and Spring.ValidUnitID(ctx.baseConID) then return end
    local best, bestDistance = nil, math.huge
    for _, unitID in ipairs(builders) do
      local x, _, z = Spring.GetUnitPosition(unitID)
      if x then
        local distance = (x - ctx.homeX)^2 + (z - ctx.homeZ)^2
        if distance < bestDistance then best, bestDistance = unitID, distance end
      end
    end
    ctx.baseConID = best
  end

  local function maintainBaseConstructor(ctx)
    assignBaseConstructor(ctx)
    if not ctx.baseConID or not Spring.ValidUnitID(ctx.baseConID) then return false end
    local x, _, z = Spring.GetUnitPosition(ctx.baseConID)
    local frame = Spring.GetGameFrame()
    if x and (x - ctx.homeX)^2 + (z - ctx.homeZ)^2 > 620^2
      and frame >= ctx.baseConUntil then
      local hy = Spring.GetGroundHeight(ctx.homeX, ctx.homeZ)
      ctx.baseConUntil = frame + 300
      return issueCommand(ctx, ctx.baseConID, CMD.MOVE, {ctx.homeX, hy, ctx.homeZ}, {})
    end
    return false
  end

  local function buildTechnology(ctx)
    local resources = getResourceState(ctx)
    local factory = findFactory(ctx, 1)
    if not factory then return false end
    if resources.mInc >= 30 and resources.eInc >= 500 and not findFactory(ctx, 2) then
      local fx, fz = getEnergyAnchor(ctx)
      local lx, _, lz = Spring.GetUnitPosition(factory)
      return placeBuilding(ctx, ctx.unitDefMap.lab2,
        ((lx or ctx.homeX) + fx) * 0.5,
        ((lz or ctx.homeZ) + fz) * 0.5,
        480, 64, 48, false)
    end
    return false
  end

  local function queueT2(ctx)
    local factory = findFactory(ctx, 2)
    if not factory or getFactoryQueueLen(factory) >= 5 then return false end
    local candidates = {ctx.unitDefMap.t2_brawler, ctx.unitDefMap.t2_skirm, ctx.unitDefMap.t2_sniper}
    for _, defID in ipairs(candidates) do
      if defID then return issueCommand(ctx, factory, -defID, {}, {}) end
    end
    return false
  end

  local function queueT2Support(ctx)
    local factory = findFactory(ctx, 2)
    if not factory or getFactoryQueueLen(factory) >= 5 then return false end
    local t2Cons = countUnitDef(ctx, ctx.unitDefMap.con2)
    local assistBots = countUnitDef(ctx, ctx.unitDefMap.assist_bot)
    if t2Cons < 2 and ctx.unitDefMap.con2 then
      return issueCommand(ctx, factory, -ctx.unitDefMap.con2, {}, {})
    end
    if assistBots < 2 and ctx.unitDefMap.assist_bot then
      return issueCommand(ctx, factory, -ctx.unitDefMap.assist_bot, {}, {})
    end
    return false
  end

  local function buildT2Economy(ctx)
    local resources = getResourceState(ctx)
    local t2Con = nil
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(unitID) == ctx.unitDefMap.con2 then
        t2Con = unitID
        break
      end
    end
    if not t2Con then return false end
    if resources.mInc >= 30 and resources.eInc >= 500 and ctx.unitDefMap.fusion then
      local fx, fz = getEnergyAnchor(ctx)
      if placeBuilding(ctx, ctx.unitDefMap.fusion, fx, fz, 520, 64, 56, true) then
        return true
      end
    end
    if not ctx.unitDefMap.t2_mex then return false end
    local candidates = {}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(unitID) == ctx.unitDefMap.mex then
        local x, _, z = Spring.GetUnitPosition(unitID)
        if x then
          if canBuilderReachSite(ctx, t2Con, x, z, 700) then
            local path = getPathInfo(ctx, t2Con, x, z)
            if path.reachable and path.length <= 2400 and path.detour <= 1.65 then
              candidates[#candidates + 1] = {x = x, z = z, d = path.length}
            end
          end
        end
      end
    end
    table.sort(candidates, function(a, b) return a.d < b.d end)
    for _, candidate in ipairs(candidates) do
      local px, py, pz = Spring.Pos2BuildPos(ctx.unitDefMap.t2_mex, candidate.x, 0, candidate.z)
      if px and Spring.TestBuildOrder(ctx.unitDefMap.t2_mex, px, py, pz, 0) > 0 then
        return issueCommand(ctx, t2Con, -ctx.unitDefMap.t2_mex, {px, py, pz, 0}, {})
      end
    end
    return false
  end

  local function buildAirLab(ctx)
    local resources = getResourceState(ctx)
    if not findFactory(ctx, 1) or findFactory(ctx, "air") or not ctx.unitDefMap.airlab then return false end
    if resources.mInc < 24 or resources.eInc < 700 then return false end
    local nano = nil
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(unitID) == ctx.unitDefMap.nano then nano = unitID break end
    end
    if not nano then return false end
    local nx, _, nz = Spring.GetUnitPosition(nano)
    return placeBuilding(ctx, ctx.unitDefMap.airlab, nx or ctx.homeX, nz or ctx.homeZ, 420, 64, 48, false)
  end

  local function queueAir(ctx)
    local factory = findFactory(ctx, "air")
    if not factory or getFactoryQueueLen(factory) >= 5 then return false end
    local fighterCount = countUnitDef(ctx, ctx.unitDefMap.air_fighter)
    local bomberCount = countUnitDef(ctx, ctx.unitDefMap.air_bomber)
    local queued = getFactoryQueueLen(factory)
    local unitDef = fighterCount <= bomberCount
      and ctx.unitDefMap.air_fighter
      or ctx.unitDefMap.air_bomber
    if not unitDef then unitDef = ctx.unitDefMap.air_fighter or ctx.unitDefMap.air_bomber end
    return unitDef and issueCommand(ctx, factory, -unitDef, {}, {}) or false
  end

  local function buildRadarAndDefense(ctx)
    local resources = getResourceState(ctx)
    local radarCount = countUnitDef(ctx, ctx.unitDefMap.radar)
    if radarCount < 3 and ctx.unitDefMap.radar and resources.mInc >= 8 and resources.eInc >= 80 then
      local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
      local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
      local fx, fz = dx / len, dz / len
      local rx, rz = -fz, fx
      local sign = radarCount == 0 and 1 or -1
      local anchorX = ctx.homeX + fx * math.min(len * 0.55, 1300)
        + rx * math.min(mapX, mapZ) * 0.20 * sign
      local anchorZ = ctx.homeZ + fz * math.min(len * 0.55, 1300)
        + rz * math.min(mapX, mapZ) * 0.20 * sign
      if placeBuilding(ctx, ctx.unitDefMap.radar, anchorX, anchorZ, 420, 64, 32, false) then
        return true
      end
    end
    if not ctx.unitDefMap.llt then return false end
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(unitID) == ctx.unitDefMap.mex then
        local x, _, z = Spring.GetUnitPosition(unitID)
        if x then
          local protected = false
          for _, nearbyID in ipairs(Spring.GetUnitsInCylinder(x, z, 360, ctx.id)) do
            local nearbyDef = Spring.GetUnitDefID(nearbyID)
            if nearbyDef == ctx.unitDefMap.llt or nearbyDef == ctx.unitDefMap.hlt then
              protected = true
              break
            end
          end
          if not protected then
            for angle = 0, math.pi * 1.75, math.pi * 0.25 do
              local px, py, pz = Spring.Pos2BuildPos(
                ctx.unitDefMap.llt,
                x + math.cos(angle) * 90,
                0,
                z + math.sin(angle) * 90
              )
              if px and Spring.TestBuildOrder(ctx.unitDefMap.llt, px, py, pz, 0) > 0
                and placeBuilding(ctx, ctx.unitDefMap.llt, px, pz, 96, 48, 24, false) then
                return true
              end
            end
          end
        end
      end
    end
    return false
  end

  local function findEnemyEconomyTarget(ctx)
    local targets = {}
    for _, enemyID in ipairs(Spring.GetAllUnits()) do
      local enemyTeam = Spring.GetUnitTeam(enemyID)
      if enemyTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, enemyTeam) then
        local los = Spring.GetUnitLosState(enemyID, ctx.id)
        if los and (los.los or los.radar) then
          local def = UnitDefs[Spring.GetUnitDefID(enemyID) or -1]
          local isEconomy = def and (
            (def.extractsMetal or 0) > 0
            or (def.energyMake or 0) > 0
            or (def.windGenerator or 0) > 0
          )
          if isEconomy then
            local x, _, z = Spring.GetUnitPosition(enemyID)
            if x then
              local guarded = hasThreatNear(ctx, x, z, 560)
              local commanderGuarded = false
              for _, nearbyID in ipairs(Spring.GetUnitsInCylinder(x, z, 560)) do
                local nearbyDef = UnitDefs[Spring.GetUnitDefID(nearbyID) or -1]
                if nearbyDef and isCommander(nearbyDef) then
                  commanderGuarded = true
                  break
                end
              end
              local value = (def.extractsMetal or 0) > 0 and 3 or 2
              local score = value * 1000 + (guarded or commanderGuarded and 0 or 500)
                - math.sqrt((x - ctx.homeX)^2 + (z - ctx.homeZ)^2) * 0.04
              targets[#targets + 1] = {
                id = enemyID,
                x = x,
                z = z,
                score = score,
                guarded = guarded or commanderGuarded,
                visible = los.los
              }
            end
          end
        end
      end
    end
    table.sort(targets, function(a, b)
      if a.guarded ~= b.guarded then return not a.guarded end
      return a.score > b.score
    end)
    return targets[1]
  end

  local function raidEnemyEconomy(ctx)
    local target = findEnemyEconomyTarget(ctx)
    if not target then return false end
    local raiders = {}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      if def and getUnitRole(def) == "raider" then
        local path = getPathInfo(ctx, unitID, target.x, target.z)
        if path.reachable and path.length <= 2200 and path.detour <= 1.80 then
          raiders[#raiders + 1] = {id = unitID, d = path.length}
        end
      end
    end
    table.sort(raiders, function(a, b) return a.d < b.d end)
    local take = math.min(#raiders, target.guarded and 2 or 4)
    local acted = false
    for i = 1, take do
      local unitID = raiders[i].id
      local ux, _, uz = Spring.GetUnitPosition(unitID)
      local enemyNear = false
      for _, enemyID in ipairs(Spring.GetUnitsInCylinder(ux, uz, 500)) do
        local enemyTeam = Spring.GetUnitTeam(enemyID)
        if enemyTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, enemyTeam) then
          enemyNear = true
          break
        end
      end
      if enemyNear and not target.guarded then
        local dx, dz = target.x - ux, target.z - uz
        local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
        local wx = clamp(ux - dx / len * 420, 100, mapX - 100)
        local wz = clamp(uz - dz / len * 420, 100, mapZ - 100)
        acted = issueCommand(ctx, unitID, CMD.MOVE,
          {wx, Spring.GetGroundHeight(wx, wz), wz}, {}) or acted
      elseif target.visible then
        acted = issueCommand(ctx, unitID, CMD.ATTACK, {target.id}, {}) or acted
      else
        acted = issueCommand(ctx, unitID, CMD.FIGHT,
          {target.x, Spring.GetGroundHeight(target.x, target.z), target.z}, {}) or acted
      end
    end
    return acted
  end

  local function orderAirUnits(ctx)
    local target = findEnemyEconomyTarget(ctx)
    local fighters, bombers = {}, {}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      if def and def.canFly then
        local defID = Spring.GetUnitDefID(unitID)
        if defID == ctx.unitDefMap.air_bomber then
          bombers[#bombers + 1] = unitID
        else
          fighters[#fighters + 1] = unitID
        end
      end
    end
    if #fighters == 0 and #bombers == 0 then return false end
    if not target then
      local enemyBase = ctx.enemyBaseX and ctx.enemyBaseZ
      if not enemyBase then return false end
      target = {id = nil, x = ctx.enemyBaseX, z = ctx.enemyBaseZ, visible = false}
    end
    local acted = false
    for _, unitID in ipairs(fighters) do
      local path = getPathInfo(ctx, unitID, target.x, target.z)
      if path.reachable and path.length <= 3200 and path.detour <= 1.85 then
        if target.id and target.visible then
          acted = issueCommand(ctx, unitID, CMD.ATTACK, {target.id}, {}) or acted
        else
          acted = issueCommand(ctx, unitID, CMD.FIGHT,
            {target.x, Spring.GetGroundHeight(target.x, target.z), target.z}, {}) or acted
        end
      end
    end
    local bomberTarget = target
    if bomberTarget.id and bomberTarget.visible then
      for i, unitID in ipairs(bombers) do
        local path = getPathInfo(ctx, unitID, bomberTarget.x, bomberTarget.z)
        if path.reachable and path.length <= 3600 and path.detour <= 1.90 then
          local offset = ((i - 1) % 3) - 1
          local tx = clamp(bomberTarget.x + offset * 160, 100, mapX - 100)
          local tz = clamp(bomberTarget.z + offset * 90, 100, mapZ - 100)
          acted = issueCommand(ctx, unitID, CMD.ATTACK,
            {tx, Spring.GetGroundHeight(tx, tz), tz}, {}) or acted
        end
      end
    else
      for i, unitID in ipairs(bombers) do
        local path = getPathInfo(ctx, unitID, bomberTarget.x, bomberTarget.z)
        if path.reachable and path.length <= 3600 and path.detour <= 1.90 then
          local offset = ((i - 1) % 3) - 1
          local tx = clamp(bomberTarget.x + offset * 160, 100, mapX - 100)
          local tz = clamp(bomberTarget.z + offset * 90, 100, mapZ - 100)
          acted = issueCommand(ctx, unitID, CMD.ATTACK,
            {tx, Spring.GetGroundHeight(tx, tz), tz}, {}) or acted
        end
      end
    end
    return acted
  end

  local function hasThreatNear(ctx, x, z, radius)
    for _, enemyID in ipairs(Spring.GetAllUnits()) do
      local enemyTeam = Spring.GetUnitTeam(enemyID)
      if enemyTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, enemyTeam) then
        local los = Spring.GetUnitLosState(enemyID, ctx.id)
        if los and (los.los or los.radar) then
          local ex, _, ez = Spring.GetUnitPosition(enemyID)
          if ex and (ex - x)^2 + (ez - z)^2 <= radius^2 then return true end
        end
      end
    end
    return false
  end

  local function isPointProtected(ctx, x, z, radius)
    if hasThreatNear(ctx, x, z, radius) then return false end
    for _, unitID in ipairs(Spring.GetUnitsInCylinder(x, z, radius, ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      if def and (def.isBuilding or (def.weapons and #def.weapons > 0)) then return true end
    end
    return false
  end

  local function updateWreckMemory(ctx, frame)
    for featureID, wreck in pairs(ctx.knownWrecks) do
      if frame - wreck.lastSeen > WRECK_MEMORY_FRAMES then
        ctx.knownWrecks[featureID] = nil
      end
    end
    local radars = {}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local defID = Spring.GetUnitDefID(unitID)
      local def = UnitDefs[defID or -1]
      if def and defID == ctx.unitDefMap.radar then
        local x, _, z = Spring.GetUnitPosition(unitID)
        radars[#radars + 1] = {x = x, z = z, r = def.radarRadius or 1800}
      end
    end
    for _, featureID in ipairs(Spring.GetAllFeatures()) do
      local metal, energy = Spring.GetFeatureResources(featureID)
      if metal and metal > 25 then
        local x, _, z = Spring.GetFeaturePosition(featureID)
        if x and z then
          local visible = false
          for _, unitID in ipairs(Spring.GetUnitsInCylinder(x, z, 850, ctx.id)) do
            local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
            if def and (not def.isBuilding or def.weapons and #def.weapons > 0) then
              visible = true
              break
            end
          end
          if not visible then
            for _, radar in ipairs(radars) do
              if (x - radar.x)^2 + (z - radar.z)^2 <= radar.r^2 then
                visible = true
                break
              end
            end
          end
          if visible then
            local def = FeatureDefs[Spring.GetFeatureDefID(featureID) or -1]
            local isBuilding = def and (def.footprintX or 1) >= 3
            ctx.knownWrecks[featureID] = {
              x = x,
              z = z,
              metal = metal,
              energy = energy or 0,
              resurrectable = def and (def.resurrectable or 0) > 0,
              building = isBuilding,
              lastSeen = frame
            }
          end
        end
      end
    end
  end

  local function findSafeWreck(ctx)
    local best, bestScore = nil, -1
    for _, wreck in pairs(ctx.knownWrecks) do
      local dHome = (wreck.x - ctx.homeX)^2 + (wreck.z - ctx.homeZ)^2
      local dEnemy = (wreck.x - ctx.enemyX)^2 + (wreck.z - ctx.enemyZ)^2
      local nearLab = false
      for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        local defID = Spring.GetUnitDefID(unitID)
        if defID == ctx.unitDefMap.lab1 or defID == ctx.unitDefMap.lab2 then
          local lx, _, lz = Spring.GetUnitPosition(unitID)
          if lx and (wreck.x - lx)^2 + (wreck.z - lz)^2 <= 1300^2 then
            nearLab = true
            break
          end
        end
      end
      local protected = isPointProtected(ctx, wreck.x, wreck.z, 650)
      local enemyControlled = dEnemy < dHome and hasThreatNear(ctx, wreck.x, wreck.z, 800)
      if wreck.metal >= 80 and (protected or nearLab) and not enemyControlled then
        local reachable = false
        local nearestPath = math.huge
        for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
          if def and (def.canResurrect or (def.isBuilder and not def.isFactory and not isCommander(def))) then
            local path = getPathInfo(ctx, unitID, wreck.x, wreck.z)
            if path.reachable and path.length <= 1800 and path.detour <= 1.65 then
              reachable = true
              nearestPath = math.min(nearestPath, path.length)
            end
          end
        end
        if reachable then
          local score = wreck.metal + (wreck.resurrectable and 120 or 0)
            + (nearLab and 100 or 0) + (protected and 80 or 0)
            - nearestPath * 0.08
          if score > bestScore then best, bestScore = wreck, score end
        end
      end
    end
    return best
  end

  local function reclaimWreck(ctx)
    local wreck = findSafeWreck(ctx)
    if not wreck then return false end
    local resources = getResourceState(ctx)
    local canResurrect = wreck.resurrectable and resources.mRatio >= 0.25
      and resources.mInc >= 12 and resources.eRatio >= 0.45
    local candidates = {}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      if def and (def.canResurrect or (def.isBuilder and not def.isFactory and not isCommander(def))) then
        local ux, _, uz = Spring.GetUnitPosition(unitID)
        if ux then
          local path = getPathInfo(ctx, unitID, wreck.x, wreck.z)
          if path.reachable and path.length <= 1800 and path.detour <= 1.65 then
            candidates[#candidates + 1] = {
              id = unitID,
              d = path.length,
              canRez = def.canResurrect
            }
          end
        end
      end
    end
    table.sort(candidates, function(a, b) return a.d < b.d end)
    if #candidates == 0 then
      ctx.pathRejects = ctx.pathRejects + 1
      return false
    end
    for _, candidate in ipairs(candidates) do
      if canResurrect and candidate.canRez then
        local gy = Spring.GetGroundHeight(wreck.x, wreck.z)
        if issueCommand(ctx, candidate.id, CMD.RESURRECT, {wreck.x, gy, wreck.z, 220}, {}) then
          return true
        end
      elseif not candidate.canRez then
        local gy = Spring.GetGroundHeight(wreck.x, wreck.z)
        if issueCommand(ctx, candidate.id, CMD.RECLAIM, {wreck.x, gy, wreck.z, 220}, {}) then
          return true
        end
      end
    end
    return false
  end

  local function getVisibleThreats(ctx)
    local threats = {}
    local frame = Spring.GetGameFrame()
    local visibleIDs = {}
    for enemyID, threat in pairs(ctx.threatMemory) do
      if frame - threat.lastSeen > THREAT_MEMORY_FRAMES then
        ctx.threatMemory[enemyID] = nil
      end
    end
    for _, enemyID in ipairs(Spring.GetAllUnits()) do
      local enemyTeam = Spring.GetUnitTeam(enemyID)
      if enemyTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, enemyTeam) then
        local los = Spring.GetUnitLosState(enemyID, ctx.id)
        if los and (los.los or los.radar) then
          local ex, _, ez = Spring.GetUnitPosition(enemyID)
          if ex then
            visibleIDs[enemyID] = true
            local vx, _, vz = Spring.GetUnitVelocity(enemyID)
            ctx.threatMemory[enemyID] = {
              x = ex,
              z = ez,
              vx = vx or 0,
              vz = vz or 0,
              lastSeen = frame
            }
            local predictionFrames = 30
            local predictedX = ex + (vx or 0) * predictionFrames
            local predictedZ = ez + (vz or 0) * predictionFrames
            local nearestDistance = math.huge
            for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
              local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
              if def and (def.isBuilding or (def.weapons and #def.weapons > 0)) then
                local ux, _, uz = Spring.GetUnitPosition(unitID)
                if ux then nearestDistance = math.min(nearestDistance, (ex - ux)^2 + (ez - uz)^2) end
              end
            end
            if nearestDistance < 1100^2 then
              threats[#threats + 1] = {
                id = enemyID,
                x = predictedX,
                z = predictedZ,
                d = nearestDistance
              }
            end
          end
        end
      end
    end
    for enemyID, threat in pairs(ctx.threatMemory) do
      if not visibleIDs[enemyID] then
        local age = frame - threat.lastSeen
        local predictionFrames = math.min(180, age)
        local px = threat.x + threat.vx * predictionFrames
        local pz = threat.z + threat.vz * predictionFrames
        local nearestDistance = math.huge
        for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
          if def and (def.isBuilding or (def.weapons and #def.weapons > 0)) then
            local ux, _, uz = Spring.GetUnitPosition(unitID)
            if ux then nearestDistance = math.min(nearestDistance, (px - ux)^2 + (pz - uz)^2) end
          end
        end
        if nearestDistance < 1400^2 then
          threats[#threats + 1] = {
            id = enemyID,
            x = px,
            z = pz,
            d = nearestDistance,
            stale = true
          }
        end
      end
    end
    table.sort(threats, function(a, b) return a.d < b.d end)
    return threats
  end

  local function defend(ctx)
    local threats = getVisibleThreats(ctx)
    if #threats == 0 then return false end
    local defenders = {}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      local commanderAllowed = isCommander(def) and hasHomeBuilder(ctx)
      if def and not def.isBuilding and (not def.isBuilder or isCommander(def)) and not def.canResurrect
        and (not isCommander(def) or (commanderAllowed and canFightUnit(unitID, def))) and def.canMove then
        local ux, _, uz = Spring.GetUnitPosition(unitID)
        if ux then defenders[#defenders + 1] = {id = unitID, x = ux, z = uz} end
      end
    end
    table.sort(defenders, function(a, b)
      local da = getPathInfo(ctx, a.id, threats[1].x, threats[1].z).length
      local db = getPathInfo(ctx, b.id, threats[1].x, threats[1].z).length
      return da < db
    end)
    local acted = false
    for i = 1, math.min(#defenders, 6) do
      local threat = threats[math.min(i, #threats)]
      local defender = defenders[i]
      local tx, tz = threat.x, threat.z
      if threat.stale then
        local defenderX, _, defenderZ = Spring.GetUnitPosition(defender.id)
        local dx, dz = tx - defenderX, tz - defenderZ
        local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
        tx = clamp(tx + dx / len * 220, 100, mapX - 100)
        tz = clamp(tz + dz / len * 220, 100, mapZ - 100)
      end
      if isEfficientPath(ctx, defender.id, tx, tz, 1800, 1.80) then
        acted = issueCommand(ctx, defender.id, CMD.FIGHT,
          {tx, Spring.GetGroundHeight(tx, tz), tz}, {}) or acted
      end
    end
    return acted
  end

  local function getLaneTarget(ctx, lane)
    local dx, dz = ctx.enemyBaseX - ctx.homeX, ctx.enemyBaseZ - ctx.homeZ
    local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
    local fx, fz = dx / len, dz / len
    local rx, rz = -fz, fx
    local offset = (lane == 1 and -1 or (lane == 3 and 1 or 0)) * math.min(mapX, mapZ) * 0.27
    return clamp(ctx.homeX + fx * len * 0.62 + rx * offset, 120, mapX - 120),
      clamp(ctx.homeZ + fz * len * 0.62 + rz * offset, 120, mapZ - 120)
  end

  local function pressure(ctx, lane, allIn)
    local combat = {}
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      local commanderAllowed = isCommander(def) and hasHomeBuilder(ctx)
      if def and not def.isBuilding and (not def.isBuilder or isCommander(def)) and not def.canResurrect
        and (not isCommander(def) or (commanderAllowed and canFightUnit(unitID, def))) and def.canMove then
        combat[#combat + 1] = unitID
      end
    end
    if #combat == 0 then return false end
    local take = allIn and #combat or math.min(#combat, math.max(4, math.ceil(#combat * 0.50)))
    local targetCandidates = {}
    if allIn then
      targetCandidates[1] = {x = ctx.enemyBaseX, z = ctx.enemyBaseZ}
    else
      local laneX, laneZ = getLaneTarget(ctx, lane)
      targetCandidates[1] = {x = laneX, z = laneZ}
      local lane1X, lane1Z = getLaneTarget(ctx, 1)
      local lane2X, lane2Z = getLaneTarget(ctx, 2)
      local lane3X, lane3Z = getLaneTarget(ctx, 3)
      targetCandidates[2] = {x = lane1X, z = lane1Z}
      targetCandidates[3] = {x = lane2X, z = lane2Z}
      targetCandidates[4] = {x = lane3X, z = lane3Z}
    end
    local acted = false
    for i = 1, take do
      local unitID = combat[i]
      local bestTarget, bestLength = nil, math.huge
      for _, target in ipairs(targetCandidates) do
        local path = getPathInfo(ctx, unitID, target.x, target.z)
        if path.reachable and path.length <= 2600 and path.detour <= 1.80
          and path.length < bestLength then
          bestTarget, bestLength = target, path.length
        end
      end
      if bestTarget then
        local tx, tz = bestTarget.x, bestTarget.z
        local angle = (take == 1) and 0 or (((i - 1) / (take - 1)) - 0.5) * 2
        local wx = clamp(tx + angle * 120, 100, mapX - 100)
        local wz = clamp(tz + angle * 80, 100, mapZ - 100)
        local reachableX, reachableZ = findReachableTarget(
          ctx,
          unitID,
          wx,
          wz,
          384,
          2600,
          1.80
        )
        if reachableX then
          acted = issueCommand(ctx, unitID, CMD.FIGHT,
            {reachableX, Spring.GetGroundHeight(reachableX, reachableZ), reachableZ}, {}) or acted
        end
      else
        ctx.pathRejects = ctx.pathRejects + 1
      end
    end
    return acted
  end

  local function updateEnemyBase(ctx)
    local bestDistance = math.huge
    local found = false
    local pathUnit = ctx.baseConID
    if not pathUnit or not Spring.ValidUnitID(pathUnit) then
      local builders = getBuilders(ctx, true)
      pathUnit = builders[1]
    end
    for _, unitID in ipairs(Spring.GetAllUnits()) do
      local enemyTeam = Spring.GetUnitTeam(unitID)
      if enemyTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, enemyTeam) then
        local los = Spring.GetUnitLosState(unitID, ctx.id)
        local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
        if los and (los.los or los.prevLos) and def and def.isFactory then
          local x, _, z = Spring.GetUnitPosition(unitID)
          local path = getPathInfo(ctx, pathUnit, x, z)
          local distance = path.reachable and path.length or math.huge
          if distance < bestDistance then
            bestDistance = distance
            ctx.enemyBaseX, ctx.enemyBaseZ = x, z
            ctx.enemyBaseConfirmed = true
            found = true
          end
        end
      end
    end
    if not found and not ctx.enemyBaseConfirmed then
      ctx.enemyBaseX, ctx.enemyBaseZ = ctx.enemyX, ctx.enemyZ
    end
  end

  local function runBaseline(ctx, frame)
    if frame < 30 then return false end
    local resources = getResourceState(ctx)
    local mexCount = getMexCount(ctx)
    local factory = findFactory(ctx, 1)
    local combat = countCombat(ctx)

    if #getVisibleThreats(ctx) > 0 then
      if defend(ctx) then return true end
    end
    if not factory and mexCount >= 1 and buildLab(ctx) then return true end
    if mexCount < 2 and buildMex(ctx) then return true end
    if countUnits(ctx, ctx.unitDefMap.solar) + countUnits(ctx, ctx.unitDefMap.wind) < 2
      and buildOpeningEnergy(ctx) then
      return true
    end
    if not factory and buildLab(ctx) then return true end
    if factory and assistUnfinishedFactory(ctx) then return true end
    if factory and queueOpeningUnits(ctx) then return true end
    if buildRadarAndDefense(ctx) then return true end
    if resources.eRatio < 0.22 or resources.eCur < 100 and resources.eInc < resources.ePull then
      return buildOpeningEnergy(ctx)
    end
    if combat.total >= 3 and resources.mRatio > 0.45 then
      local lane = (frame % 3) + 1
      return pressure(ctx, lane, false)
    end
    return false
  end

  local function executePlan(ctx, plan, frame)
    if plan == 0 then return true end
    if plan == 1 then
      local mexCount = getMexCount(ctx)
      local windStrong = (Game.windMax or 0) >= 15 and (Game.windMin or 0) >= 6
      local energyDef = windStrong and ctx.unitDefMap.wind or ctx.unitDefMap.solar
      local energyTarget = windStrong and 4 or 2
      if #getVisibleThreats(ctx) > 0 then
        if defend(ctx) then return true end
      end
      local factory = findFactory(ctx, 1)
      if not factory and mexCount >= 1 then return buildLab(ctx) end
      if mexCount < 2 then return buildMex(ctx) end
      if countUnits(ctx, energyDef) < energyTarget then return buildOpeningEnergy(ctx) end
      if not factory then return buildLab(ctx) end
      if assistUnfinishedFactory(ctx) then return true end
      if factory and queueOpeningUnits(ctx) then return true end
      if buildRadarAndDefense(ctx) then return true end
      if mexCount < 6 then return buildMex(ctx) end
      return buildOpeningEnergy(ctx)
    elseif plan == 2 then
      local factory = findFactory(ctx, 1)
      if factory then
        if assistUnfinishedFactory(ctx) then return true end
        if queueOpeningUnits(ctx) then return true end
        return buildRadarAndDefense(ctx)
      end
      if getMexCount(ctx) < 1 or getUnfinishedMexCount(ctx) > 0 then
        return buildMex(ctx)
      end
      local windStrong = (Game.windMax or 0) >= 15 and (Game.windMin or 0) >= 6
      local energyDef = windStrong and ctx.unitDefMap.wind or ctx.unitDefMap.solar
      local energyTarget = windStrong and 4 or 2
      if countUnits(ctx, energyDef) < energyTarget then
        return buildOpeningEnergy(ctx)
      end
      return buildLab(ctx)
    elseif plan == 3 then
      if not findFactory(ctx, 2) then return buildTechnology(ctx) end
      if queueT2Support(ctx) then return true end
      if buildT2Economy(ctx) then return true end
      return queueT2(ctx)
    elseif plan == 4 then
      local combat = countCombat(ctx)
      if queueOpeningUnits(ctx) then return true end
      if combat.raider < 1 then return false end
      if raidEnemyEconomy(ctx) then return true end
      return pressure(ctx, 1 + (frame % 3), false)
    elseif plan == 5 then
      local combat = countCombat(ctx)
      if queueOpeningUnits(ctx) then return true end
      if combat.total < 4 then return false end
      return pressure(ctx, 1 + (frame % 3), false)
    elseif plan == 6 then
      if not findFactory(ctx, "air") then
        if findFactory(ctx, 2) then return buildAirLab(ctx) end
        return buildTechnology(ctx)
      end
      if queueAir(ctx) then return true end
      return orderAirUnits(ctx)
    elseif plan == 7 then
      return reclaimWreck(ctx)
    elseif plan == 8 then
      return defend(ctx)
    elseif plan == 9 then
      local combat = countCombat(ctx)
      if combat.total < 10 then return false end
      return pressure(ctx, 2, true)
    end
    return false
  end

  local function computeActionMask(ctx, frame)
    local mask = {}
    for i = 1, 10 do mask[i] = 0 end
    mask[1] = 1
    local resources = getResourceState(ctx)
    local factory = findFactory(ctx, 1)
    local factory2 = findFactory(ctx, 2)
    local combat = countCombat(ctx)
    local mexCount = getMexCount(ctx)
    local safeWreck = findSafeWreck(ctx)
    local threats = getVisibleThreats(ctx)

    if mexCount < 8 or resources.eRatio < 0.35 then mask[2] = 1 end
    if (factory and getFactoryQueueLen(factory) < 5)
      or (not factory and ctx.unitDefMap.lab1 and #getBuilders(ctx, true) > 0) then
      mask[3] = 1
    end
    if resources.mInc >= 30 and resources.eInc >= 500 and factory then mask[4] = 1 end
    if combat.raider >= 1 or factory then mask[5] = 1 end
    if combat.total >= 4 or factory then mask[6] = 1 end
    if (factory2 or (resources.mInc >= 30 and resources.eInc >= 500))
      and resources.mInc >= 24 and resources.eInc >= 700 then
      mask[7] = 1
    end
    if safeWreck then mask[8] = 1 end
    if #threats > 0 then mask[9] = 1 end
    if combat.total >= 10 and #threats == 0 then mask[10] = 1 end
    return mask
  end

  local function getWreckSummary(ctx)
    local metal, energy, resurrectable, fields = 0, 0, 0, 0
    for _, wreck in pairs(ctx.knownWrecks) do
      metal = metal + wreck.metal
      energy = energy + wreck.energy
      if wreck.resurrectable then resurrectable = resurrectable + wreck.metal end
      fields = fields + 1
    end
    return metal, energy, resurrectable, fields
  end

  local function countUncappedHomeMex(ctx)
    local count = 0
    for _, spot in ipairs(metalSpots) do
      local dHome = (spot.x - ctx.homeX)^2 + (spot.z - ctx.homeZ)^2
      local dEnemy = (spot.x - ctx.enemyX)^2 + (spot.z - ctx.enemyZ)^2
      if dHome < dEnemy then
        local occupied = false
        for _, unitID in ipairs(Spring.GetUnitsInCylinder(spot.x, spot.z, 64)) do
          local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
          if def and (def.extractsMetal or 0) > 0 then occupied = true break end
        end
        if not occupied then count = count + 1 end
      end
    end
    return count
  end

  local function countIdleBuilders(ctx)
    local count = 0
    for _, unitID in ipairs(getBuilders(ctx, false)) do
      local commands = getUnitCommands(unitID)
      if #commands == 0 and not Spring.GetUnitIsBuilding(unitID) then count = count + 1 end
    end
    return count
  end

  local function getBuilderTelemetry(ctx)
    local queueLength, buildingCount, mexCommandCount = 0, 0, 0
    local buildSpeed, isBuilder, canMove, canResurrect = 0, 0, 0, 0
    local commandTargetX, commandTargetZ = 0, 0
    for _, unitID in ipairs(getBuilders(ctx, true)) do
      local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
      if def then
        buildSpeed = def.buildSpeed or 0
        isBuilder = def.isBuilder and 1 or 0
        canMove = def.canMove and 1 or 0
        canResurrect = def.canResurrect and 1 or 0
      end
      local commands = getUnitCommands(unitID)
      queueLength = math.max(queueLength, #commands)
      if Spring.GetUnitIsBuilding(unitID) then buildingCount = buildingCount + 1 end
      for _, command in ipairs(commands) do
        if command.id == -ctx.unitDefMap.mex then
          mexCommandCount = mexCommandCount + 1
          commandTargetX = command.params and command.params[1] or 0
          commandTargetZ = command.params and command.params[3] or 0
        end
      end
    end
    return queueLength, buildingCount, mexCommandCount, buildSpeed, isBuilder, canMove,
      canResurrect, commandTargetX, commandTargetZ
  end

  local function buildStatePayload(ctx, frame)
    updateEnemyBase(ctx)
    updateWreckMemory(ctx, frame)
    local resources = getResourceState(ctx)
    local combat = countCombat(ctx)
    local wreckMetal, wreckEnergy, resurrectableMetal, wreckFields = getWreckSummary(ctx)
    local lanes = {}
    for lane = 1, 3 do
      local allyValue, enemyValue, enemyCon, sdef, myMex, enemyMex, wreckValue = 0, 0, 0, 0, 0, 0, 0
      local closestEnemy = 1
      local passableSamples, passableCount = 0, 0
      local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
      local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
      local fx, fz = dx / len, dz / len
      local rx, rz = -fz, fx
      local offset = (lane == 1 and -1 or (lane == 3 and 1 or 0)) * math.min(mapX, mapZ) * 0.27
      for fraction = 0.25, 0.85, 0.15 do
        local x = clamp(ctx.homeX + fx * len * fraction + rx * offset, 64, mapX - 64)
        local z = clamp(ctx.homeZ + fz * len * fraction + rz * offset, 64, mapZ - 64)
        local _, normalY = Spring.GetGroundNormal(x, z)
        passableSamples = passableSamples + 1
        if (Spring.GetGroundHeight(x, z) or 0) >= -18
          and (1.0 - (normalY or 1.0)) <= 0.50 then
          passableCount = passableCount + 1
        end
      end
      for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        local x, _, z = Spring.GetUnitPosition(unitID)
        local def = UnitDefs[Spring.GetUnitDefID(unitID) or -1]
        if x and z and def and getLaneIdx(ctx, x, z) == lane then
          if def.isBuilding and (def.extractsMetal or 0) > 0 then myMex = myMex + 1
          elseif not def.isBuilding and not def.isBuilder and not def.canResurrect and not isCommander(def) then
            allyValue = allyValue + (def.metalCost or 0)
          elseif def.isBuilding and #(def.weapons or {}) > 0 then sdef = sdef + (def.metalCost or 0) end
        end
      end
      for _, enemyID in ipairs(Spring.GetAllUnits()) do
        local enemyTeam = Spring.GetUnitTeam(enemyID)
        if enemyTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, enemyTeam) then
          local los = Spring.GetUnitLosState(enemyID, ctx.id)
          if los and (los.los or los.radar) then
            local x, _, z = Spring.GetUnitPosition(enemyID)
            local def = UnitDefs[Spring.GetUnitDefID(enemyID) or -1]
            if x and z and def and getLaneIdx(ctx, x, z) == lane then
              local distance = math.min(math.sqrt((x - ctx.homeX)^2 + (z - ctx.homeZ)^2) / mapDiag, 1)
              closestEnemy = math.min(closestEnemy, distance)
              if (def.extractsMetal or 0) > 0 then enemyMex = enemyMex + 1
              elseif def.isBuilder or def.canResurrect then enemyCon = enemyCon + 1
              elseif not def.isBuilding then enemyValue = enemyValue + (def.metalCost or 0) end
            end
          end
        end
      end
      for _, wreck in pairs(ctx.knownWrecks) do
        if getLaneIdx(ctx, wreck.x, wreck.z) == lane then wreckValue = wreckValue + wreck.metal end
      end
      lanes[lane] = {
        ally = allyValue,
        enemy = enemyValue,
        enemy_con = enemyCon,
        sdef = sdef,
        dist = closestEnemy,
        my_mex = myMex,
        enemy_mex = enemyMex,
        wreck = wreckValue,
        damage = ((frame - ctx.laneDamageFrame[lane]) <= 150) and 1 or 0,
        pass = passableCount / math.max(passableSamples, 1)
      }
    end

    local factory1 = findFactory(ctx, 1)
    local factory2 = findFactory(ctx, 2)
    local airFactory = findFactory(ctx, "air")
    local factoryBuilding = factory1 and Spring.GetUnitIsBuilding(factory1) or nil
    local factoryBuildingDef = factoryBuilding and Spring.GetUnitDefID(factoryBuilding) or 0
    local factoryProgress = 1
    if factory1 then
      local _, _, _, _, progress = Spring.GetUnitHealth(factory1)
      factoryProgress = progress or 1
    end
    local builderQueue, builderBuilding, mexCommands, builderSpeed, builderIsBuilder,
      builderCanMove, builderCanResurrect, commandTargetX, commandTargetZ =
      getBuilderTelemetry(ctx)
    local planProgress = clamp(ctx.planProgress, 0, 1)
    local planRemaining = clamp((ctx.planUntil - frame) / PLAN_DURATION, 0, 1)
    local myAlly = select(6, Spring.GetTeamInfo(ctx.id))
    local actionMask = computeActionMask(ctx, frame)
    if ctx.plan > 0 and frame < ctx.planUntil then
      for i = 1, #actionMask do
        actionMask[i] = i == ctx.plan + 1 and 1 or 0
      end
    end
    local activePlan = ctx.plan
    local pathCacheSize = 0
    for _ in pairs(ctx.pathCache) do pathCacheSize = pathCacheSize + 1 end

    return Json.encode({
      frame = frame,
      game_over = gameOver,
      won = gameOver and winningAlly == myAlly,
      action_mask = actionMask,
      econ = {
        m_ratio = resources.mRatio,
        e_ratio = resources.eRatio,
        m_stall = resources.mStall and 1 or 0,
        e_stall = resources.eStall and 1 or 0,
        m_overflow = resources.mOverflow and 1 or 0,
        e_overflow = resources.eOverflow and 1 or 0,
        m_inc = resources.mInc,
        e_inc = resources.eInc,
        m_net = resources.mInc - resources.mPull,
        e_net = resources.eInc - resources.ePull,
        w_min = (Game.windMin or 0) / 25,
        w_max = (Game.windMax or 0) / 25,
        mex = getMexCount(ctx),
        unfinished_mex = getUnfinishedMexCount(ctx),
        uncapped_mex = countUncappedHomeMex(ctx),
        fac1 = factory1 and 1 or 0,
        fac2 = factory2 and 1 or 0,
        air = airFactory and 1 or 0,
        cons = #getBuilders(ctx, false),
        base_con = ctx.baseConID and 1 or 0,
        home_builder = hasHomeBuilder(ctx) and 1 or 0,
        idle_cons = countIdleBuilders(ctx),
        builder_queue = builderQueue,
        builder_building = builderBuilding,
        mex_commands = mexCommands,
        builder_speed = builderSpeed,
        builder_is_builder = builderIsBuilder,
        builder_can_move = builderCanMove,
        builder_can_resurrect = builderCanResurrect,
        mex_command_x = commandTargetX,
        mex_command_z = commandTargetZ,
        queue1 = factory1 and getFactoryQueueLen(factory1) or 0,
        factory_building = factoryBuilding and 1 or 0,
        factory_building_def = factoryBuildingDef,
        factory_progress = factoryProgress or 1,
        raider_def = ctx.unitDefMap.raider or 0,
        con1_def = ctx.unitDefMap.con1 or 0,
        raider_name = UnitDefs[ctx.unitDefMap.raider or -1]
          and UnitDefs[ctx.unitDefMap.raider].name or "",
        con1_name = UnitDefs[ctx.unitDefMap.con1 or -1]
          and UnitDefs[ctx.unitDefMap.con1].name or "",
        queue2 = factory2 and getFactoryQueueLen(factory2) or 0,
        lost_eco = ctx.lostEco,
        lost_cons = ctx.lostCons,
        wreck_metal = wreckMetal,
        wreck_energy = wreckEnergy,
        resurrectable_metal = resurrectableMetal,
        wreck_fields = wreckFields,
        wreck_recovered = ctx.wreckMetalRecovered,
        wreck_lost = ctx.wreckMetalLost,
        failed_plans = ctx.failedPlans,
        last_failure = ctx.lastFailure,
        apm = clamp(ctx.commandCount * 60.0 / math.max(frame / 30.0, 1), 0, 180) / 180,
        apm_tokens = ctx.apmTokens / (MAX_APM / 15.0),
        path_rejects = ctx.pathRejects,
        path_cache_size = pathCacheSize
      },
      army = {
        raider = combat.raider,
        skirm = combat.skirm,
        riot_assault = combat.riot_assault,
        t2 = combat.t2,
        air = combat.air,
        total = combat.total
      },
      lanes = lanes,
      plan = {
        active = activePlan,
        progress = planProgress,
        remaining = planRemaining,
        action = ctx.lastAction,
        wasted = ctx.wastedAction
      }
    })
  end

  local function initTeamSpawn(ctx)
    if #metalSpots == 0 then scanMetalSpots() end
    for _, unitID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local x, _, z = Spring.GetUnitPosition(unitID)
      local defID = Spring.GetUnitDefID(unitID)
      if x and z and defID then
        local refX, refZ = x, z
        local unplaced = x <= 64 and z <= 64
        if unplaced and Spring.GetTeamAllyTeamID and Spring.GetAllyTeamStartBox then
          local allyID = Spring.GetTeamAllyTeamID(ctx.id)
          local xmin, zmin, xmax, zmax = Spring.GetAllyTeamStartBox(allyID)
          if xmin and xmax and xmax > xmin then refX, refZ = (xmin + xmax) * 0.5, (zmin + zmax) * 0.5 end
        end
        local nearest = {}
        for _, spot in ipairs(metalSpots) do
          if (Spring.GetGroundHeight(spot.x, spot.z) or 0) >= -18 then
            nearest[#nearest + 1] = {
              x = spot.x,
              z = spot.z,
              d = (spot.x - refX)^2 + (spot.z - refZ)^2
            }
          end
        end
        table.sort(nearest, function(a, b) return a.d < b.d end)
        if #nearest >= 2 and (unplaced or nearest[1].d < 700^2) then
          local sx = (nearest[1].x + nearest[2].x) * 0.5
          local sz = (nearest[1].z + nearest[2].z) * 0.5
          if (sx - nearest[1].x)^2 + (sz - nearest[1].z)^2 < 85^2 then
            local dx = -(nearest[2].z - nearest[1].z)
            local dz = nearest[2].x - nearest[1].x
            local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
            sx = sx + dx / len * 90
            sz = sz + dz / len * 90
          end
          sx = clamp(sx, 96, mapX - 96)
          sz = clamp(sz, 96, mapZ - 96)
          Spring.SetUnitPosition(unitID, sx, sz)
          x, z = sx, sz
        end
        ctx.homeX, ctx.homeZ = x, z
        ctx.enemyX, ctx.enemyZ = mapX - x, mapZ - z
        break
      end
    end
  end

  function gadget:UnitDamaged(unitID, unitDefID, teamID)
    local ctx = teams[teamID]
    if ctx and ctx.active then
      local x, _, z = Spring.GetUnitPosition(unitID)
      if x and z then
        ctx.laneDamageFrame[getLaneIdx(ctx, x, z)] = Spring.GetGameFrame()
      end
    end
  end

  function gadget:UnitDestroyed(unitID, unitDefID, teamID)
    local ctx = teams[teamID]
    if ctx and ctx.active then
      local def = UnitDefs[unitDefID or -1]
      if unitDefID == ctx.unitDefMap.mex or unitDefID == ctx.unitDefMap.t2_mex
        or unitDefID == ctx.unitDefMap.solar or unitDefID == ctx.unitDefMap.wind
        or unitDefID == ctx.unitDefMap.advsolar then
        ctx.lostEco = ctx.lostEco + 1
      elseif def and def.isBuilder and not def.isFactory and not def.canResurrect
        and not isCommander(def) then
        ctx.lostCons = ctx.lostCons + 1
      end
    end
  end

  function gadget:FeatureDestroyed(featureID, allyTeamID)
    for _, ctx in pairs(teams) do
      if ctx.active then
        local wreck = ctx.knownWrecks[featureID]
        if wreck then
          local friendly = false
          for _, unitID in ipairs(Spring.GetUnitsInCylinder(wreck.x, wreck.z, 500, ctx.id)) do
            if Spring.ValidUnitID(unitID) then friendly = true break end
          end
          if friendly then ctx.wreckMetalRecovered = ctx.wreckMetalRecovered + wreck.metal
          else ctx.wreckMetalLost = ctx.wreckMetalLost + wreck.metal end
          ctx.knownWrecks[featureID] = nil
        end
      end
    end
  end

  function gadget:GameOver(winAllies)
    gameOver = true
    for key, value in pairs(winAllies or {}) do
      winningAlly = type(value) == "number" and value or key
      break
    end
  end

  function gadget:UnitCreated(unitID, unitDefID, teamID)
    if not isRecordMode or teamID ~= 0 then return end
    local ctx = teams[0]
    local def = UnitDefs[unitDefID or -1]
    if not ctx or not def then return end
    local unitName = tostring(def.name or ""):lower()
    local demoPlan = 0
    if (def.extractsMetal or 0) > 0 or (def.energyMake or 0) > 0 then demoPlan = 1
    elseif unitDefID == ctx.unitDefMap.lab1 then demoPlan = 2
    elseif unitDefID == ctx.unitDefMap.lab2 then demoPlan = 3
    elseif unitDefID == ctx.unitDefMap.airlab or unitName:match("ap$") then demoPlan = 6
    elseif unitName:match("lab$") or unitName:match("vp$")
      or unitName:match("sy$") or unitName:match("hp$") then demoPlan = 2
    elseif def.isBuilding and not def.isBuilder and def.buildOptions
      and #def.buildOptions > 0 then demoPlan = 2
    elseif unitDefID == ctx.unitDefMap.con1 or unitDefID == ctx.unitDefMap.con2 then demoPlan = 2
    elseif def.canFly then demoPlan = 6
    elseif not def.isBuilding and not def.isBuilder then demoPlan = 4 end
    if demoPlan > 0 then
      lastDemoPlan = demoPlan
      lastDemoPlanUntil = Spring.GetGameFrame() + DECISION_INTERVAL * 8
    end
  end

  function gadget:Initialize()
    isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
    scanMetalSpots()
    local modOptions = Spring.GetModOptions and Spring.GetModOptions() or {}
    local selfPlay = tostring(modOptions.rl_selfplay or "0") == "1"
    for _, teamID in ipairs(Spring.GetTeamList()) do
      if teamID ~= Spring.GetGaiaTeamID() then
        local aiShort = (Spring.GetAIInfo and select(4, Spring.GetAIInfo(teamID))) or ""
        local aiName = (Spring.GetAIInfo and select(2, Spring.GetAIInfo(teamID))) or ""
        local isNullAI = tostring(aiShort):lower():find("nullai") or tostring(aiName):lower():find("nullai")
        local ctx = getTeamCtx(teamID)
        resolveDefs(ctx)
        ctx.active = teamID == 0 or (teamID == 1 and (selfPlay or isNullAI ~= nil))
        initTeamSpawn(ctx)
      end
    end
  end

  function gadget:GameStart()
    isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
    matchStarted = true
    scanMetalSpots()
    for _, teamID in ipairs(Spring.GetTeamList()) do
      if teamID ~= Spring.GetGaiaTeamID() then
        local ctx = teams[teamID]
        if ctx and ctx.active then
          resolveDefs(ctx)
          initTeamSpawn(ctx)
        end
      end
    end
  end

  function gadget:GameFrame(frame)
    if not matchStarted then return end
    local modOptions = Spring.GetModOptions and Spring.GetModOptions() or {}
    local selfPlay = tostring(modOptions.rl_selfplay or "0") == "1"

    for _, teamID in ipairs(Spring.GetTeamList()) do
      if teamID ~= Spring.GetGaiaTeamID() then
        local ctx = teams[teamID]
        if ctx and ctx.active then
          if not (isRecordMode and teamID == 0) then
            ctx.apmTokens = math.min(MAX_APM / 15.0, ctx.apmTokens + APM_PER_FRAME)
            if frame % CONTROLLER_INTERVAL == 0 then
              maintainBaseConstructor(ctx)
              if ctx.plan > 0 and frame >= ctx.planUntil then
                ctx.plan = 0
                ctx.planProgress = 1
              end
              local planValid = ctx.plan == 0
                or computeActionMask(ctx, frame)[ctx.plan + 1] == 1
              if not planValid then
                ctx.plan = 0
                ctx.failedPlans = ctx.failedPlans + 1
              end
              local acted = false
              if ctx.plan > 0 then
                ctx.lastFailure = "none"
                acted = executePlan(ctx, ctx.plan, frame)
                ctx.planProgress = clamp((frame - ctx.planStarted) / PLAN_DURATION, 0, 1)
                if not acted and ctx.lastFailure ~= "apm_budget" then
                  ctx.plan = 0
                  ctx.planUntil = frame
                  ctx.planProgress = 1
                  ctx.failedPlans = ctx.failedPlans + 1
                  ctx.wastedAction = 1
                  if ctx.lastFailure == "none" then ctx.lastFailure = "plan_no_action" end
                end
              end
              if ctx.plan == 0 and not acted then
                runBaseline(ctx, frame)
              end
            end
          end
          if frame % DECISION_INTERVAL == 0 then
            if isRecordMode and teamID == 0 then
              if frame > lastDemoPlanUntil then lastDemoPlan = 0 end
              Spring.Echo("RL_DEMO:" .. lastDemoPlan .. "|" .. buildStatePayload(ctx, frame))
            else
              Spring.Echo((teamID == 0 and "RL_STATE:" or "RL_STATE_1:")
                .. buildStatePayload(ctx, frame))
            end
            ctx.wastedAction = 0
          end
        end
      end
    end
  end

  function gadget:RecvLuaMsg(message)
    if not message then return end
    local teamText, planText = message:match("^RL_ACT:(%d+):(%d+)$")
    if not planText then
      planText = message:match("^RL_ACT:(%d+)$")
      teamText = "0"
    end
    local teamID = tonumber(teamText or "0") or 0
    local plan = tonumber(planText or "0") or 0
    local ctx = teams[teamID]
    if not ctx or not ctx.active or plan < 0 or plan > 9 then return end
    local frame = Spring.GetGameFrame()
    if ctx.plan > 0 and frame < ctx.planUntil then return end
    local mask = computeActionMask(ctx, frame)
    ctx.lastAction = plan
    ctx.lastActionFrame = frame
    if plan > 0 and mask[plan + 1] == 0 then
      ctx.wastedAction = 1
      ctx.failedPlans = ctx.failedPlans + 1
      if teamID == 0 then Spring.Echo("RL_ACT_FAIL:" .. plan) end
      return
    end
    ctx.plan = plan
    ctx.planStarted = frame
    ctx.planUntil = frame + PLAN_DURATION
    ctx.planProgress = 0
    if teamID == 0 then Spring.Echo("RL_ACT_RECV:" .. plan) end
  end
else
  local lastSequence0, lastSequence1 = -1, -1

  function gadget:GameFrame(frame)
    if frame == 30 and tostring(Game.modName or ""):find("BAR RL") then
      local speed = (Spring.GetViewGeometry and select(1, Spring.GetViewGeometry()) <= 16) and "20" or "2"
      Spring.SendCommands("cheat", "setminspeed " .. speed, "setmaxspeed " .. speed, "speed " .. speed)
    end
    if frame % 3 ~= 0 then return end
    local raw0 = VFS.LoadFile("LuaUI/Config/rl_action.txt", VFS.RAW)
    if raw0 then
      local sequence, command = raw0:match("^(%d+):(%d+)")
      sequence = tonumber(sequence)
      if sequence and sequence > lastSequence0 then
        lastSequence0 = sequence
        Spring.SendLuaRulesMsg("RL_ACT:0:" .. tonumber(command))
      end
    end
    local raw1 = VFS.LoadFile("LuaUI/Config/rl_action_1.txt", VFS.RAW)
    if raw1 then
      local sequence, command = raw1:match("^(%d+):(%d+)")
      sequence = tonumber(sequence)
      if sequence and sequence > lastSequence1 then
        lastSequence1 = sequence
        Spring.SendLuaRulesMsg("RL_ACT:1:" .. tonumber(command))
      end
    end
  end
end
