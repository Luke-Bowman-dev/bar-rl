function gadget:GetInfo()
  return {
    name = "RL_Bridge_Gadget", desc = "v6 Spatial Grid MaskablePPO & Terrain-Aware Bridge",
    author = "BAR-RL", date = "2026", license = "MIT", layer = 0, enabled = true
  }
end

if gadgetHandler:IsSyncedCode() then
  local mapX, mapZ = Game.mapSizeX, Game.mapSizeZ
  local gameOver, winningAlly = false, -1
  local MAX_TOKENS = 15.0
  local metalSpots = {}
  local isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
  local lastRecordedAct = 0
  local cachedWreckGrid = {0,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,0}
  local lastWreckScanFrame = -999
  local terrainGrid = {}
  local terrainScanned = false
  local teams = {}
  local matchStarted = false

  local function getTeamCtx(tID)
    if not teams[tID] then
      teams[tID] = {
        id = tID, apmTokens = 5.0,
        homeX = mapX * 0.2, homeZ = mapZ * 0.2,
        enemyX = mapX * 0.8, enemyZ = mapZ * 0.8,
        unitDefMap = {}, builderPos = {}, blockedSpots = {}, pendingMexSpots = {},
        lastDamageFrame = -999, lastCombatAct = -1, lastCombatFrame = -999,
        lastCellAttackFrame = {}, lastTargetCell = 0,
        wastedAct = 0, active = (tID == 0), enemyAirSeen = false
      }
    end
    return teams[tID]
  end

  local function scanTerrainGrid(sampleDefID)
    local cellW, cellH = mapX * 0.25, mapZ * 0.25
    for idx = 1, 16 do
      local row = math.floor((idx - 1) / 4)
      local col = (idx - 1) % 4
      local cx = (col + 0.5) * cellW
      local cz = (row + 0.5) * cellH
      local passCount = 0
      local bestX, bestZ, bestCenterD = cx, cz, math.huge
      for sr = -1, 1 do
        for sc = -1, 1 do
          local sx = math.max(64, math.min(mapX - 64, cx + sc * (cellW * 0.28)))
          local sz = math.max(64, math.min(mapZ - 64, cz + sr * (cellH * 0.28)))
          local sy = Spring.GetGroundHeight(sx, sz) or 0
          local _, ny, _ = Spring.GetGroundNormal(sx, sz)
          local slope = 1.0 - (ny or 1.0)
          if sy >= -18 and slope <= 0.55 then
            passCount = passCount + 1
            local dCenter = (sx - cx)^2 + (sz - cz)^2
            if dCenter < bestCenterD then
              bestCenterD, bestX, bestZ = dCenter, sx, sz
            end
          end
        end
      end
      terrainGrid[idx] = {
        passability = passCount / 9.0,
        valid = (passCount >= 1),
        snapX = bestX,
        snapZ = bestZ,
      }
    end
    terrainScanned = true
  end

  local function resolveDefs(ctx)
    local side = select(5, Spring.GetTeamInfo(ctx.id)) or "armada"
    local prefix = (side:lower():find("cortex")) and "cor" or "arm"
    local isArm = (prefix == "arm")
    local names = {
      mex = prefix .. "mex", solar = prefix .. "solar", advsolar = prefix .. "advsol", wind = prefix .. "win",
      nano = prefix .. "nanotc", llt = prefix .. "llt", hlt = prefix .. "hlt",
      radar = prefix .. "rad",
      converter = prefix .. "makr", converter_t2 = prefix .. "mmkr",
      lab1 = prefix .. "lab", lab2 = prefix .. "alab",
      airlab = prefix .. "ap", t2_mex = prefix .. "moho",
      fusion = prefix .. "fus", con1 = prefix .. "ck", con2 = prefix .. "ack",
      assist_bot = isArm and "armfark" or "corfast",
      scout   = isArm and "armflea" or "corak",
      raider  = isArm and "armpw"   or "corak",
      riot    = isArm and "armham"  or "corthud",
      assault = isArm and "armwar"  or "corstorm",
      skirm   = isArm and "armrock" or "corstorm",
      aa      = isArm and "armjeth" or "corcrash",
      rez     = isArm and "armrectr" or "cornecro",
      t2_brawler = isArm and "armzeus"  or "corcan",
      t2_skirm   = isArm and "armfido"  or "cormort",
      t2_sniper  = isArm and "armsnipe" or "corhrk",
      air_scout   = isArm and "armpeep"  or "corfink",
      air_fighter = isArm and "armfig"   or "corveng",
      air_bomber  = isArm and "armthund" or "corshad"
    }
    for k, uName in pairs(names) do
      if UnitDefNames[uName] then ctx.unitDefMap[k] = UnitDefNames[uName].id end
    end
    if not ctx.unitDefMap.mex then
      for id, def in pairs(UnitDefs) do
        if (def.extractsMetal or 0) > 0 and (def.techLevel or 1) == 1 and def.name:find(prefix) then
          ctx.unitDefMap.mex = id
          break
        end
      end
    end
   if not ctx.unitDefMap.advsolar then
      for id, def in pairs(UnitDefs) do
        if def.isBuilding and (def.energyMake or 0) >= 70 and (def.techLevel or 1) == 1 and def.name:find(prefix) then
          ctx.unitDefMap.advsolar = id
          break
        end
      end
    end    
  end
  local function getUnitBucket(def)
    if not def then return "raider" end
    if (def.techLevel or 1) >= 2 then return "t2" end
    if (def.maxWeaponRange or 0) >= 440 then return "skirm" end
    if (def.speed or 0) >= 85 then return "raider" end
    return "riot"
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
      local mSizeX, mSizeZ = math.floor(mapX / sq), math.floor(mapZ / sq)
      for mx = 0, mSizeX - 1 do
        for mz = 0, mSizeZ - 1 do
          local wx, wz = mx * sq + (sq * 0.5), mz * sq + (sq * 0.5)
          local val = Spring.GetMetalAmount(mx, mz) or 0
          local ext = (Spring.GetMetalExtraction and Spring.GetMetalExtraction(wx, wz)) or 0
          if val > 0 or ext > 0 then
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
          if xmin and xmax and xmax > xmin then
            refX, refZ = (xmin + xmax) * 0.5, (zmin + zmax) * 0.5
          end
        end
        local near = {}
        for _, s in ipairs(metalSpots) do
          local gH = Spring.GetGroundHeight(s.x, s.z) or 0
          if gH >= -18 then
            near[#near + 1] = {x = s.x, z = s.z, d = (s.x - refX)^2 + (s.z - refZ)^2}
          end
        end
        table.sort(near, function(a, b) return a.d < b.d end)
        if #near >= 2 and (unplaced or near[ 1 ].d < 700^2) then
          local pairDistSq = (near[ 1 ].x - near[ 2 ].x)^2 + (near[ 1 ].z - near[ 2 ].z)^2
          if pairDistSq <= 550^2 then
            local sx = (near[ 1 ].x + near[ 2 ].x) * 0.5
            local sz = (near[ 1 ].z + near[ 2 ].z) * 0.5
            if (sx - near[ 1 ].x)^2 + (sz - near[ 1 ].z)^2 < 85^2 then
              local dx, dz = -(near[ 2 ].z - near[ 1 ].z), (near[ 2 ].x - near[ 1 ].x)
              local len = math.max(math.sqrt(dx*dx + dz*dz), 1)
              sx, sz = sx + (dx / len) * 90, sz + (dz / len) * 90
            end
            sx = math.max(96, math.min(mapX - 96, sx))
            sz = math.max(96, math.min(mapZ - 96, sz))
            local sy = Spring.GetGroundHeight(sx, sz) or 0
            if sy >= -15 and (not Spring.TestMoveOrder or Spring.TestMoveOrder(defID, sx, sy, sz)) then
              Spring.SetUnitPosition(uID, sx, sz)
              x, z = sx, sz
            end
          end
        end
        ctx.homeX, ctx.homeZ = x, z
        ctx.enemyX, ctx.enemyZ = mapX - x, mapZ - z
        for _, uAll in ipairs(Spring.GetAllUnits()) do
          local uTeam = Spring.GetUnitTeam(uAll)
          if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
            local ex, _, ez = Spring.GetUnitPosition(uAll)
            if ex and ez then
              ctx.enemyX, ctx.enemyZ = ex, ez
              break
            end
          end
        end
        break
      end
    end
  end

  local function isVanguardTeam(tID)
    local luaAI = tostring(Spring.GetTeamLuaAI(tID) or ""):lower()
    if luaAI:find("vanguard_rl") then return false end
    if luaAI:find("vanguard") or luaAI:find("bar%-rl") then return true end
    if Spring.GetAIInfo then
      local info = {Spring.GetAIInfo(tID)}
      for _, val in ipairs(info) do
        local s = tostring(val or ""):lower()
        if s:find("vanguard_rl") then return false end
      end
      for _, val in ipairs(info) do
        if tostring(val or ""):lower():find("vanguard") then
          return true
        end
      end
    end
    return false
  end

  function gadget:Initialize()
    isRecordMode = select(4, Spring.GetTeamInfo(0)) or false
    scanMetalSpots()

    local modOpts = Spring.GetModOptions and Spring.GetModOptions() or {}
    local isSelfPlay = (tostring(modOpts.rl_selfplay or "0") == "1")
    local isRLMod = (tostring(Game.modName or ""):find("BAR RL") ~= nil)
    local gaiaID = Spring.GetGaiaTeamID and Spring.GetGaiaTeamID() or -1
    local hasVanguard = false
    for _, tID in ipairs(Spring.GetTeamList()) do
      if tID ~= gaiaID and isVanguardTeam(tID) then hasVanguard = true end
    end
    for _, tID in ipairs(Spring.GetTeamList()) do
      if tID ~= gaiaID then
        local ctx = getTeamCtx(tID)
        if isVanguardTeam(tID) then
          ctx.active = true
          ctx.isLuaAI = true
        elseif (isRLMod or tID == 0) and not hasVanguard and (tID == 0 or (tID == 1 and isSelfPlay)) then
          ctx.active = true
          ctx.isLuaAI = false
        else
          ctx.active = false
          ctx.isLuaAI = false
        end
        resolveDefs(ctx)
        initTeamSpawn(ctx)
      end
    end
  end

  function gadget:GameStart()
    matchStarted = true
    scanMetalSpots()

    local modOpts = Spring.GetModOptions and Spring.GetModOptions() or {}
    local isSelfPlay = (tostring(modOpts.rl_selfplay or "0") == "1")
    local isRLMod = (tostring(Game.modName or ""):find("BAR RL") ~= nil)
    local gaiaID = Spring.GetGaiaTeamID and Spring.GetGaiaTeamID() or -1
    local hasVanguard = false
    for _, tID in ipairs(Spring.GetTeamList()) do
      if tID ~= gaiaID and isVanguardTeam(tID) then hasVanguard = true end
    end
    for _, tID in ipairs(Spring.GetTeamList()) do
      if tID ~= gaiaID then
        local ctx = getTeamCtx(tID)
        if isVanguardTeam(tID) then
          ctx.active = true
          ctx.isLuaAI = true
        elseif (isRLMod or tID == 0) and not hasVanguard and (tID == 0 or (tID == 1 and isSelfPlay)) then
          ctx.active = true
          ctx.isLuaAI = false
        else
          ctx.active = false
          ctx.isLuaAI = false
        end
        resolveDefs(ctx)
        if not terrainScanned and ctx.unitDefMap.raider then
          scanTerrainGrid(ctx.unitDefMap.raider)
        end
        initTeamSpawn(ctx)
        ctx.spawned = true
      end
    end
    if not terrainScanned then scanTerrainGrid(nil) end
  end

  function gadget:UnitDamaged(unitID, unitDefID, unitTeam, damage, paralyzer, weaponDefID, projectileID, attackerID, attackerDefID, attackerTeam)
    local ctx = teams[unitTeam]
    if ctx and ctx.active then
      local nowF = Spring.GetGameFrame()
      ctx.unitDamagedFrame = ctx.unitDamagedFrame or {}
      ctx.unitDamagedFrame[unitID] = nowF
      local def = UnitDefs[unitDefID or -1]
      if def and (def.isBuilding or def.isBuilder) then ctx.lastDamageFrame = nowF end
    end
    if attackerTeam and unitTeam and attackerTeam ~= unitTeam and not Spring.AreTeamsAllied(attackerTeam, unitTeam) and not paralyzer and (damage or 0) > 0 then
      local aCtx = teams[attackerTeam]
      if aCtx and aCtx.active then
        aCtx.totalDmgDealt = (aCtx.totalDmgDealt or 0) + damage
      end
    end
  end


  function gadget:GameOver(winningAllyTeams)
    gameOver = true
    for k, v in pairs(winningAllyTeams or {}) do
      winningAlly = (type(v) == "number") and v or k
      break
    end
  end

  function gadget:UnitFromFactory(unitID, unitDefID, unitTeam, factID, factDefID)
    local ctx = teams[unitTeam]
    if ctx and ctx.active and factID then
      local fx, _, fz = Spring.GetUnitPosition(factID)
      if fx and fz then
        local dx, _, dz = Spring.GetUnitDirection(factID)
        if not dx or (dx == 0 and dz == 0) then
          dx, dz = (mapX * 0.5) - fx, (mapZ * 0.5) - fz
        end        local len = math.max(math.sqrt(dx*dx + dz*dz), 1)
        local ex = math.max(64, math.min(mapX - 64, fx + (dx / len) * 180))
        local ez = math.max(64, math.min(mapZ - 64, fz + (dz / len) * 180))
        ctx.exitingFactoryUntil = ctx.exitingFactoryUntil or {}
        ctx.exitingFactoryUntil[unitID] = Spring.GetGameFrame() + 90
        Spring.GiveOrderToUnit(unitID, CMD.MOVE, {ex, Spring.GetGroundHeight(ex, ez), ez}, {})
      end
    end
  end

  local function getFactoryQueueLen(facID, filterDefID)
    if not facID then return 999 end
    local bq = Spring.GetFullBuildQueue and Spring.GetFullBuildQueue(facID)
    if not bq then return 0 end
    local total = 0
    for _, entry in ipairs(bq) do
      for uDefID, count in pairs(entry) do
        if not filterDefID or uDefID == filterDefID then
          total = total + count
        end
      end
    end
    return total
  end


  local function findUnfinishedBlueprint(ctx, filterDefID)
    local bestID, bestPri = nil, 999
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local _, _, _, _, prog = Spring.GetUnitHealth(uID)
      if prog and prog < 1.0 then
        local dID = Spring.GetUnitDefID(uID)
        if not filterDefID or dID == filterDefID then
          local pri = (dID == ctx.unitDefMap.lab2 and 1)
            or (dID == ctx.unitDefMap.fusion and 2)
            or (dID == ctx.unitDefMap.lab1 and 3)
            or (dID == ctx.unitDefMap.nano and 4) or 5
          if pri < bestPri then bestPri, bestID = pri, uID end
        end
      end
    end
    return bestID
  end

  local function rallyBuildersToAssist(ctx, targetID, maxRange)
    if not targetID then return false end
    local tx, _, tz = Spring.GetUnitPosition(targetID)
    if not tx then return false end
    local tDef = Spring.GetUnitDefID(targetID)
    local isMajor = (tDef == ctx.unitDefMap.lab1 or tDef == ctx.unitDefMap.lab2 or tDef == ctx.unitDefMap.fusion or tDef == ctx.unitDefMap.nano)
    maxRange = maxRange or 700
    local assisted = false
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      if def and def.isBuilder and not def.isFactory and not def.canResurrect and dID ~= ctx.unitDefMap.assist_bot then
        local isBusyBuilding = Spring.GetUnitIsBuilding(uID)
        local ux, _, uz = Spring.GetUnitPosition(uID)
        if not isBusyBuilding and ux and ((ux - tx)^2 + (uz - tz)^2) <= maxRange^2 then
          local q = Spring.GetUnitCommands(uID, 1)
          local firstCmd = q and q[ 1 ] and q[ 1 ].id
          local firstParam = q and q[ 1 ] and q[ 1 ].params and q[ 1 ].params[ 1 ]
          local headingToMex = (firstCmd == -ctx.unitDefMap.mex)
          if (isMajor or not headingToMex) and not (firstCmd == CMD.REPAIR and firstParam == targetID) then
            Spring.GiveOrderToUnit(uID, CMD.REPAIR, {targetID}, {"alt"})
            assisted = true
          end
        end
      end
    end
    return assisted
  end

  local function lockCon(ctx, uID)
    if not uID then return end
    local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
    if def and not (def.customParams and def.customParams.iscommander) then
      ctx.conLockedUntil = ctx.conLockedUntil or {}
          ctx.conLockedUntil[uID] = Spring.GetGameFrame() + 180
    end
  end


  local function findBuilder(ctx, preferT2, maxQueue, preferCom)
    maxQueue = maxQueue or 2
    local bestUnit, bestQ = nil, 999
    local nowF = Spring.GetGameFrame()
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      local exiting = ctx.exitingFactoryUntil and (ctx.exitingFactoryUntil[uID] or 0) > nowF
      local isCom = def and def.customParams and def.customParams.iscommander
      local locked = (not isCom) and ctx.conLockedUntil and (ctx.conLockedUntil[uID] or 0) > nowF
      if not exiting and not locked and dID ~= ctx.unitDefMap.assist_bot and def and def.isBuilder and not def.isFactory and not def.isBuilding and def.canMove and not def.canResurrect then
        local isCom = def.customParams and def.customParams.iscommander
        if not (preferT2 and (def.techLevel or 1) < 2) then
          local q = Spring.GetUnitCommands(uID, 5)
          local qLen = (q and #q) or 0
          if qLen == 1 and q[1] and (q[1].id == CMD.GUARD or q[1].id == CMD.REPAIR) then qLen = 0 end
          if Spring.GetUnitIsBuilding(uID) then qLen = qLen + 1 end
          local bias = preferCom and (isCom and 0.0 or 0.6) or (isCom and 0.5 or 0.0)
          local score = qLen + bias
          if qLen < maxQueue and score < bestQ then bestQ, bestUnit = score, uID end
        end
      end
    end
    return bestUnit, (bestQ >= 1.0)
  end

  local function findNonComBuilder(ctx, maxQueue, allowBaseCon)
    maxQueue = maxQueue or 3
    local bestUnit, bestScore, bestQ = nil, math.huge, 999
    local nowF = Spring.GetGameFrame()
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      local exiting = ctx.exitingFactoryUntil and (ctx.exitingFactoryUntil[uID] or 0) > nowF
      local locked = ctx.conLockedUntil and (ctx.conLockedUntil[uID] or 0) > nowF
      if not exiting and not locked and dID ~= ctx.unitDefMap.assist_bot and (allowBaseCon ~= false or uID ~= ctx.baseConID) and def and def.isBuilder and not def.isFactory and not def.isBuilding and def.canMove and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
        local q = Spring.GetUnitCommands(uID, 5)
        local qLen = (q and #q) or 0
        if qLen == 1 and q[1] and (q[1].id == CMD.GUARD or q[1].id == CMD.REPAIR) then qLen = 0 end
        if Spring.GetUnitIsBuilding(uID) then qLen = qLen + 1 end
        if qLen < maxQueue then
          local ux, _, uz = Spring.GetUnitPosition(uID)
          local dHome = ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2) or 1e12
          local leashBonus = (ctx.baseConID == uID) and -1e11 or 0
          local score = qLen * 1e12 + dHome + leashBonus
          if score < bestScore then
            bestScore, bestUnit, bestQ = score, uID, qLen
          end
        end
      end
    end
    return bestUnit, (bestQ >= 1)
  end


  local function findFactory(ctx, tier)
    local targetDef = (tier == 2 and ctx.unitDefMap.lab2)
      or (tier == "air" and ctx.unitDefMap.airlab)
      or ctx.unitDefMap.lab1
    if not targetDef then return nil end
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(uID) == targetDef then return uID end
    end
    return nil
  end

  local function isBlockingFactoryExit(ctx, px, pz, buildDefID)
    for _, tier in ipairs({1, 2}) do
      local fID = findFactory(ctx, tier)
      if fID then
        local fx, _, fz = Spring.GetUnitPosition(fID)
        if fx and fz then
          local dx, _, dz = Spring.GetUnitDirection(fID)
          if not dx or (dx == 0 and dz == 0) then
            dx, dz = (mapX * 0.5) - fx, (mapZ * 0.5) - fz
          end
          local len = math.max(math.sqrt(dx*dx + dz*dz), 1)
          local ux, uz = dx / len, dz / len
          local proj = (px - fx) * ux + (pz - fz) * uz
          local perp = math.abs((px - fx) * (-uz) + (pz - fz) * ux)
          if proj > -40 and proj < 440 and perp < 210 then return true end
          if buildDefID ~= ctx.unitDefMap.nano and (px - fx)^2 + (pz - fz)^2 < 250^2 then
            return true
          end
        end
      end
    end
    return false
  end

  local function findBuilderQueueingDef(ctx, buildDefID, maxRange)
    if not buildDefID then return nil end
    maxRange = maxRange or 750
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      if def and def.isBuilder and not def.isFactory and not def.isBuilding and def.canMove and not def.canResurrect then
        local ux, _, uz = Spring.GetUnitPosition(uID)
        if ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2) <= maxRange^2 then
          for _, cmd in ipairs(Spring.GetUnitCommands(uID, 5) or {}) do
            if cmd.id == -buildDefID then return uID end
          end
        end
      end
    end
    return nil
  end


  local function getPathDistance(builder, tx, tz, maxPathDist, startX, startZ)
    local bx, by, bz = Spring.GetUnitPosition(builder)
    if startX and startZ then
      bx, bz = startX, startZ
      by = Spring.GetGroundHeight(bx, bz) or by or 0
    end
    if not bx then return 0 end
    local straight = math.sqrt((tx - bx)^2 + (tz - bz)^2)
    if not Spring.RequestPath then return straight end
    local defID = Spring.GetUnitDefID(builder)
    local moveID = defID and UnitDefs[defID] and UnitDefs[defID].moveDef and UnitDefs[defID].moveDef.id
    if not moveID then return straight end
    local ty = Spring.GetGroundHeight(tx, tz) or 0
    local path = Spring.RequestPath(moveID, bx, by, bz, tx, ty, tz, 48)
    if not path or not path.GetPathWayPoints then return straight end
    local pts = path:GetPathWayPoints()
    if not pts or #pts < 2 then return straight end
    local lastPt = pts[#pts]
    if lastPt and ((lastPt[1] - tx)^2 + (lastPt[3] - tz)^2) > 160^2 then
      return math.huge
    end
    local total = 0
    for i = 2, #pts do
      local dx = pts[i][1] - pts[i - 1][1]
      local dz = pts[i][3] - pts[i - 1][3]
      total = total + math.sqrt(dx * dx + dz * dz)
      if maxPathDist and total > maxPathDist then return math.huge end
    end
    return total
  end

  local function isPathReachableWithin(builder, tx, tz, maxPathDist, startX, startZ)
    return getPathDistance(builder, tx, tz, maxPathDist, startX, startZ) <= maxPathDist
  end

  local function getBuilderAnchorPos(ctx, builder)
    local q = Spring.GetUnitCommands(builder, 10)
    if q and #q > 0 then
      for i = #q, 1, -1 do
        local cmd = q[i]
        if cmd and cmd.params then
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

  local function hasBuildingClearance(ctx, buildDefID, px, pz, padElmos)
    local bDef = UnitDefs[buildDefID or -1]
    if not bDef then return true end
    local halfX = ((bDef.xsize or 4) * 4) + (padElmos or 68)
    local halfZ = ((bDef.zsize or 4) * 4) + (padElmos or 68)
    local scanR = math.max(halfX, halfZ) + 128
    for _, uID in ipairs(Spring.GetUnitsInCylinder(px, pz, scanR, ctx.id)) do
      local uDef = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      if uDef and uDef.isBuilding then
        local ux, _, uz = Spring.GetUnitPosition(uID)
        if ux and uz then
          local uHalfX = (uDef.xsize or 4) * 4
          local uHalfZ = (uDef.zsize or 4) * 4
          if math.abs(px - ux) < (halfX + uHalfX) and math.abs(pz - uz) < (halfZ + uHalfZ) then
            return false
          end
        end
      end
    end
    return true
  end

  local function canBuilderReachBuildSite(builder, buildDefID, px, pz)
    local bDef = UnitDefs[Spring.GetUnitDefID(builder) or -1]
    local buildRange = (bDef and bDef.buildDistance) or 140
    local ux, _, uz = Spring.GetUnitPosition(builder)
    if ux and ((px - ux)^2 + (pz - uz)^2) <= (buildRange * 0.90)^2 then
      return true
    end
    local pathD = getPathDistance(builder, px, pz, 1200)
    return pathD < math.huge
  end

  local function buildNearHome(ctx, buildDefID, preferT2, maxQueue, preferCom)
    if not buildDefID then return false end
    local existingBP = findUnfinishedBlueprint(ctx, buildDefID)
    if existingBP and rallyBuildersToAssist(ctx, existingBP, 750) then
      return true
    end
    if findBuilderQueueingDef(ctx, buildDefID, 750) then
      return false
    end
    local builder, isBusy
    if buildDefID == ctx.unitDefMap.advsolar then
      builder, isBusy = findNonComBuilder(ctx, maxQueue or 4)
    else
      builder, isBusy = findBuilder(ctx, preferT2, maxQueue or 2, preferCom)
    end
    if not builder then return false end
    local eCur, eStor = Spring.GetTeamResources(ctx.id, "energy")
    local isEnergy = (buildDefID == ctx.unitDefMap.wind or buildDefID == ctx.unitDefMap.solar or buildDefID == ctx.unitDefMap.advsolar or buildDefID == ctx.unitDefMap.fusion)
    local urgentE = isEnergy and ((eCur / math.max(eStor, 1)) < 0.25)
    local opts = (buildDefID == ctx.unitDefMap.advsolar) and (isBusy and {"shift"} or {}) or (urgentE and {"alt"} or (isBusy and {"shift"} or {}))
    local uxNow, _, uzNow = Spring.GetUnitPosition(builder)
    local bDefObj = UnitDefs[Spring.GetUnitDefID(builder) or -1]
    local isComBuilder = bDefObj and bDefObj.customParams and bDefObj.customParams.iscommander
    local bx, bz = getBuilderAnchorPos(ctx, builder)
    if isComBuilder or (not preferCom and (ctx.baseConID == builder or buildDefID == ctx.unitDefMap.advsolar)) then
      bx, bz = ctx.homeX, ctx.homeZ
    end
    local minClearSq = isComBuilder and 132^2 or 72^2
    local maxR = isComBuilder and 480 or ((ctx.baseConID == builder) and 520 or 900)
    local step = 32
    local candidates = {}
    for dx = -maxR, maxR, step do
      for dz = -maxR, maxR, step do
        local dSq = dx * dx + dz * dz
        if dSq >= minClearSq and dSq <= maxR^2 then
          candidates[#candidates + 1] = {tx = bx + dx, tz = bz + dz, d = dSq}
        end
      end
    end
    table.sort(candidates, function(a, b) return a.d < b.d end)
    for _, c in ipairs(candidates) do
      local tx = math.max(64, math.min(mapX - 64, c.tx))
      local tz = math.max(64, math.min(mapZ - 64, c.tz))
      local px, py, pz = Spring.Pos2BuildPos(buildDefID, tx, 0, tz)
      if px and not isBlockingFactoryExit(ctx, px, pz, buildDefID) then
        local tooCloseNow = uxNow and ((px - uxNow)^2 + (pz - uzNow)^2 < minClearSq)
        local onMex = false
        for _, s in ipairs(metalSpots) do
          if (s.x - px)^2 + (s.z - pz)^2 < 95^2 then onMex = true break end
        end
        local pad = (buildDefID == ctx.unitDefMap.nano) and 48 or 72
        if not tooCloseNow and not onMex and hasBuildingClearance(ctx, buildDefID, px, pz, pad) and Spring.TestBuildOrder(buildDefID, px, py, pz, 0) > 0 and canBuilderReachBuildSite(builder, buildDefID, px, pz) then
          Spring.GiveOrderToUnit(builder, -buildDefID, {px, py, pz, 0}, opts)
          lockCon(ctx, builder)
          return true
        end
      end
    end
    return false
  end

  local function getCompletedNanos(ctx)
    local nanos = {}
    if not ctx.unitDefMap.nano then return nanos end
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(uID) == ctx.unitDefMap.nano then
        local _, _, _, _, prog = Spring.GetUnitHealth(uID)
        if not prog or prog >= 1.0 then
          nanos[#nanos + 1] = uID
        end
      end
    end
    return nanos
  end

  local function placeNearNano(ctx, buildDefID, opts)
    if not buildDefID then return false end
    local nanos = getCompletedNanos(ctx)
    if #nanos == 0 then return false end
    local builder, isBusy = findNonComBuilder(ctx, 4)
    if not builder then return false end
    local useOpts = opts or (isBusy and {"shift"} or {})
    for _, nID in ipairs(nanos) do
      local nx, _, nz = Spring.GetUnitPosition(nID)
      if nx and nz then
        local spots = {}
        for dx = -440, 440, 48 do
          for dz = -440, 440, 48 do
            local dSq = dx * dx + dz * dz
            if dSq >= 96^2 and dSq <= 440^2 then
              spots[#spots + 1] = {tx = nx + dx, tz = nz + dz, d = dSq}
            end
          end
        end
        table.sort(spots, function(a, b) return a.d < b.d end)
        for _, sp in ipairs(spots) do
          local tx = math.max(64, math.min(mapX - 64, sp.tx))
          local tz = math.max(64, math.min(mapZ - 64, sp.tz))
          local px, py, pz = Spring.Pos2BuildPos(buildDefID, tx, 0, tz)
          if px and not isBlockingFactoryExit(ctx, px, pz, buildDefID) and hasBuildingClearance(ctx, buildDefID, px, pz, 48) and Spring.TestBuildOrder(buildDefID, px, py, pz, 0) > 0 and canBuilderReachBuildSite(builder, buildDefID, px, pz) then
            Spring.GiveOrderToUnit(builder, -buildDefID, {px, py, pz, 0}, useOpts)
            lockCon(ctx, builder)
            return true
          end
        end
      end
    end
    return false
  end

  local function isBuilderThreatened(ctx, bx, bz, radius)
    for _, uID in ipairs(Spring.GetUnitsInCylinder(bx, bz, radius or 360)) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
        local los = Spring.GetUnitLosState(uID, ctx.id)
        if los and los.los then
          local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
          if def and def.weapons and #def.weapons > 0 then
            return true
          end
        end
      end
    end
    return false
  end


  local function isMexSpotThreatened(ctx, sx, sz)
    for _, uID in ipairs(Spring.GetUnitsInCylinder(sx, sz, 420)) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
        local los = Spring.GetUnitLosState(uID, ctx.id)
        if los and (los.los or los.radar) then
          return true
        end
      end
    end
    return false
  end

   local function findBestMexSpot(ctx, builder, useMoho)
    if #metalSpots == 0 then scanMetalSpots() end
    local mexDef = (useMoho and ctx.unitDefMap.t2_mex) or ctx.unitDefMap.mex
    if not mexDef or not builder then return nil end
    local bDef = UnitDefs[Spring.GetUnitDefID(builder) or -1]
    local isCom = bDef and bDef.customParams and bDef.customParams.iscommander
    local isBaseCon = (ctx.baseConID == builder)
    local canFloat = bDef and (bDef.moveDef and (bDef.moveDef.depth or 0) > 40)
    local bx, bz = getBuilderAnchorPos(ctx, builder)
    local nowFrame = Spring.GetGameFrame()
    local shortlist = {}
    for idx, spot in ipairs(metalSpots) do
      if (ctx.pendingMexSpots[idx] or 0) <= nowFrame then
        local gH = Spring.GetGroundHeight(spot.x, spot.z) or 0
        local dHomeSq = (spot.x - ctx.homeX)^2 + (spot.z - ctx.homeZ)^2
        if (canFloat or gH >= -18) and not (isCom and dHomeSq > 360^2) and not (isBaseCon and dHomeSq > 450^2) and not isMexSpotThreatened(ctx, spot.x, spot.z) then
          local px, py, pz = Spring.Pos2BuildPos(mexDef, spot.x, 0, spot.z)
          local occupied, hasT1Mex = false, false
          for _, u in ipairs(Spring.GetUnitsInCylinder(spot.x, spot.z, 64, ctx.id)) do
            local uDef = Spring.GetUnitDefID(u)
            if uDef == ctx.unitDefMap.t2_mex then
              occupied = true
              break
            elseif uDef == ctx.unitDefMap.mex then
              if useMoho then
                hasT1Mex = true
                local mx0, my0, mz0 = Spring.GetUnitPosition(u)
                if mx0 and mz0 then px, py, pz = mx0, my0, mz0 end
              else
                occupied = true
                break
              end
            end
          end
          if px and not occupied and (hasT1Mex or Spring.TestBuildOrder(mexDef, px, py, pz, 0) > 0 or ((px - bx)^2 + (pz - bz)^2 < 160^2)) then
            local straightD = math.sqrt((px - bx)^2 + (pz - bz)^2)
            local homeD = math.sqrt(dHomeSq)
            shortlist[#shortlist + 1] = {px = px, py = py, pz = pz, idx = idx, pre = straightD * 0.85 + homeD * 0.15, homeD = homeD, hasT1Mex = hasT1Mex}
          end
        end
      end
    end
    table.sort(shortlist, function(a, b) return a.pre < b.pre end)
    local bestX, bestY, bestZ, bestIdx, bestScore = nil, nil, nil, nil, math.huge
    local maxLimit = isCom and 480 or (isBaseCon and 580 or nil)
    for i = 1, math.min(#shortlist, 12) do
      local c = shortlist[i]
      local pathD = getPathDistance(builder, c.px, c.pz, maxLimit, bx, bz)
      if pathD >= math.huge and c.hasT1Mex then
        pathD = c.homeD
      end
      if pathD < math.huge then
        local score = pathD * 0.85 + c.homeD * 0.15
        if score < bestScore then
          bestScore, bestX, bestY, bestZ, bestIdx = score, c.px, c.py, c.pz, c.idx
        end
      end
    end
    return bestX, bestY, bestZ, bestIdx
  end



  local function buildNearestMex(ctx)
    local t2Builder, t2Busy = findBuilder(ctx, true, 3)
    local builder, isBusy = t2Builder, t2Busy
    local useMoho = false
    if t2Builder and ctx.unitDefMap.t2_mex then
      useMoho = true
    else
      builder, isBusy = findBuilder(ctx, false, 3)
    end
    local mexToBuild = useMoho and ctx.unitDefMap.t2_mex or ctx.unitDefMap.mex
    local bestX, bestY, bestZ, bestIdx = findBestMexSpot(ctx, builder, useMoho)
    if bestX and mexToBuild then
      local opts = isBusy and {"shift"} or {}
      ctx.pendingMexSpots[bestIdx] = Spring.GetGameFrame() + 1350
      Spring.GiveOrderToUnit(builder, -mexToBuild, {bestX, bestY, bestZ, 0}, opts)
      lockCon(ctx, builder)
      return true
    end
    return false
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

  local function getSquadUnits(ctx, mode)
    local army = getCombatUnits(ctx)
    if #army == 0 then return army end
    local nowFrame = Spring.GetGameFrame()
    ctx.unitRole = ctx.unitRole or {}

    local free, fallback = {}, {}
    for _, uID in ipairs(army) do
      local rec = ctx.unitRole[uID]
      local q = Spring.GetUnitCommands(uID, 1)
      local activeRole = (rec and rec.untilFrame > nowFrame and q and #q > 0) and rec.role or nil
      if not activeRole then ctx.unitRole[uID] = nil end

      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      local spd = (def and def.speed) or 60
      local rng = (def and def.maxWeaponRange) or 250
      local ux, _, uz = Spring.GetUnitPosition(uID)
      local dHome = ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2) or 0
      local isFlank = (mode == "left" or mode == "right")
      local score = isFlank and (-spd * 10 + dHome * 1e-6) or (dHome * 1e-6 - rng * 0.5)

      if not activeRole or activeRole == mode then
        free[#free + 1] = {id = uID, score = score}
      else
        fallback[#fallback + 1] = {id = uID, score = score}
      end
    end

    table.sort(free, function(a, b) return a.score < b.score end)
    local frac = (mode == "center") and 0.50 or 0.25
    local take = math.max(2, math.floor(#army * frac))
    if #army <= 3 then take = #army end

    local squad = {}
    for i = 1, math.min(take, #free) do
      local item = table.remove(free, 1)
      if item then
        squad[#squad + 1] = item.id
        ctx.unitRole[item.id] = {role = mode, untilFrame = nowFrame + 750}
      end
    end
    if #squad == 0 and #army <= 5 and #fallback > 0 then
      table.sort(fallback, function(a, b) return a.score < b.score end)
      local item = table.remove(fallback, 1)
      if item then
        squad[#squad + 1] = item.id
        ctx.unitRole[item.id] = {role = mode, untilFrame = nowFrame + 750}
      end
    end
    return squad
  end


  local function stageAndOrderSquad(ctx, squad, cmdID, tx, tz, arcWidth)
    if #squad == 0 then return false end
    local nowFrame = Spring.GetGameFrame()
    if (ctx.stagingUntil or 0) > nowFrame then return true end

    local cx, cz, leadX, leadZ, bestEnemyD = 0, 0, ctx.homeX, ctx.homeZ, math.huge
    for _, uID in ipairs(squad) do
      local ux, _, uz = Spring.GetUnitPosition(uID)
      ux, uz = ux or ctx.homeX, uz or ctx.homeZ
      cx, cz = cx + ux, cz + uz
      local dEn = (ux - tx)^2 + (uz - tz)^2
      if dEn < bestEnemyD then bestEnemyD, leadX, leadZ = dEn, ux, uz end
    end
    cx, cz = cx / #squad, cz / #squad

    local maxSpreadSq = 0
    for _, uID in ipairs(squad) do
      local ux, _, uz = Spring.GetUnitPosition(uID)
      if ux and uz then
        local dSq = (ux - cx)^2 + (uz - cz)^2
        if dSq > maxSpreadSq then maxSpreadSq = dSq end
      end
    end

    local canStage = (nowFrame - (ctx.lastStageFrame or -999)) >= 360
    local needStage = (canStage and #squad >= 4 and maxSpreadSq > 340^2)
    if needStage then
      ctx.lastStageFrame = nowFrame
      ctx.stagingUntil = nowFrame + 120
    end

    local dx, dz = tx - leadX, tz - leadZ
    local dist = math.max(math.sqrt(dx*dx + dz*dz), 1)
    local fx, fz = dx / dist, dz / dist
    local px, pz = -fz, fx
    arcWidth = arcWidth or math.min(360, 90 + #squad * 18)

    for i, uID in ipairs(squad) do
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      local wRange = (def and def.maxWeaponRange) or 260
      local t = (#squad == 1) and 0 or (((i - 1) / (#squad - 1)) - 0.5) * 2.0
      if needStage then
        local sx = math.max(80, math.min(mapX - 80, leadX + px * (t * 80)))
        local sz = math.max(80, math.min(mapZ - 80, leadZ + pz * (t * 80)))
        Spring.GiveOrderToUnit(uID, CMD.FIGHT, {sx, Spring.GetGroundHeight(sx, sz), sz}, {})
      else
        local curveBack = (t * t) * 60 + math.max(0, wRange - 240) * 0.70
        local wx = math.max(80, math.min(mapX - 80, tx + px * (t * arcWidth) - fx * curveBack))
        local wz = math.max(80, math.min(mapZ - 80, tz + pz * (t * arcWidth) - fz * curveBack))
        Spring.GiveOrderToUnit(uID, cmdID, {wx, Spring.GetGroundHeight(wx, wz), wz}, {})
      end
    end
    return true
  end



  local function findSpottedEnemyLab(ctx)
    local bestX, bestZ, bestD = nil, nil, math.huge
    for _, uID in ipairs(Spring.GetAllUnits()) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
        local los = Spring.GetUnitLosState(uID, ctx.id)
        if los and (los.los or los.radar) then
          local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
          if def and def.isFactory then
            local ex, _, ez = Spring.GetUnitPosition(uID)
            if ex and ez then
              local d = (ex - ctx.homeX)^2 + (ez - ctx.homeZ)^2
              if d < bestD then bestD, bestX, bestZ = d, ex, ez end
            end
          end
        end
      end
    end
    return bestX, bestZ
  end

  local function getWorldCellIdx(ctx, normCellIdx)
    local flip = (ctx.homeX > mapX * 0.5)
    return flip and (17 - normCellIdx) or normCellIdx
  end

  local function snapWalkablePos(defID, wx, wz)
    wx = math.max(80, math.min(mapX - 80, wx))
    wz = math.max(80, math.min(mapZ - 80, wz))
    local wy = Spring.GetGroundHeight(wx, wz) or 0
    if not defID or not Spring.TestMoveOrder or (wy >= -18 and Spring.TestMoveOrder(defID, wx, wy, wz)) then
      return wx, wz
    end
    for r = 64, 320, 64 do
      for ang = 0, math.pi * 1.75, math.pi * 0.25 do
        local cx = math.max(80, math.min(mapX - 80, wx + math.cos(ang) * r))
        local cz = math.max(80, math.min(mapZ - 80, wz + math.sin(ang) * r))
        local cy = Spring.GetGroundHeight(cx, cz) or 0
        if cy >= -18 and Spring.TestMoveOrder(defID, cx, cy, cz) then
          return cx, cz
        end
      end
    end
    return wx, wz
  end

  local function canUnitReachPoint(uID, tx, tz)
    if not Spring.RequestPath then return true end
    local defID = Spring.GetUnitDefID(uID)
    local moveID = defID and UnitDefs[defID] and UnitDefs[defID].moveDef and UnitDefs[defID].moveDef.id
    if not moveID then return true end
    local ux, uy, uz = Spring.GetUnitPosition(uID)
    if not ux then return true end
    local ty = Spring.GetGroundHeight(tx, tz) or 0
    local path = Spring.RequestPath(moveID, ux, uy, uz, tx, ty, tz, 64)
    if not path or not path.GetPathWayPoints then return true end
    local pts = path:GetPathWayPoints()
    if not pts or #pts == 0 then return false end
    local last = pts[#pts]
    local endDistSq = (last[1] - tx)^2 + (last[3] - tz)^2
    return endDistSq <= 420^2
  end

  local function hasEnemyTurretNear(ctx, cx, cz, radius)
    for _, uID in ipairs(Spring.GetUnitsInCylinder(cx, cz, radius)) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
        local los = Spring.GetUnitLosState(uID, ctx.id)
        if los and (los.los or los.radar) then
          local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
          local isTurret = def and def.isBuilding and def.weapons and #def.weapons > 0
          local isEnemyCom = def and def.customParams and def.customParams.iscommander
          if isTurret or isEnemyCom then
            local tx, _, tz = Spring.GetUnitPosition(uID)
            return true, tx, tz, uID, (isEnemyCom == true)
          end
        end
      end
    end
    return false, nil, nil, nil, false
  end

  local function findClosestEnemyNearHome(ctx, radius)
    local nearX, nearZ, bestD = nil, nil, math.huge
    for _, uID in ipairs(Spring.GetUnitsInCylinder(ctx.homeX, ctx.homeZ, radius)) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
        local los = Spring.GetUnitLosState(uID, ctx.id)
        if los and (los.los or los.radar) then
          local ex, _, ez = Spring.GetUnitPosition(uID)
          if ex and ez then
            local d = (ex - ctx.homeX)^2 + (ez - ctx.homeZ)^2
            if d < bestD then bestD, nearX, nearZ = d, ex, ez end
          end
        end
      end
    end
    return nearX, nearZ
  end

  local function orderGridAttack(ctx, normCellIdx, sizeTier)
    if not terrainScanned then scanTerrainGrid(ctx.unitDefMap.raider) end
    local wIdx = getWorldCellIdx(ctx, normCellIdx)
    local cell = terrainGrid[wIdx]
    if not cell or not cell.valid then return false end

    local allArmy = getCombatUnits(ctx)
    if #allArmy == 0 then return false end
    local nowFrame = Spring.GetGameFrame()
    ctx.unitRole = ctx.unitRole or {}

    local tx, tz = cell.snapX, cell.snapZ
    if normCellIdx == 16 then
      local labX, labZ = findSpottedEnemyLab(ctx)
      if labX and labZ then tx, tz = labX, labZ end
    end

    local tier = tonumber(sizeTier) or 2
    local targetCount = (tier == 0 and 2)
      or (tier == 1 and 4)
      or (tier == 2 and 8)
      or (tier == 3 and math.max(4, math.ceil(#allArmy * 0.50)))
      or #allArmy

    local candidates = {}
    for _, uID in ipairs(allArmy) do
      local uDefID = Spring.GetUnitDefID(uID)
      local isDedicatedRaider = (uDefID == ctx.unitDefMap.raider and normCellIdx ~= 16)
      local rec = ctx.unitRole[uID]
      local q = Spring.GetUnitCommands(uID, 1)
      local activeRole = (rec and rec.untilFrame > nowFrame and q and #q > 0) and rec.role or nil
      local committedBasePush = (activeRole == "cell_16" and normCellIdx ~= 16)
      if not isDedicatedRaider and activeRole ~= "defend" and not committedBasePush then
        local ux, _, uz = Spring.GetUnitPosition(uID)
        if ux and uz then
          local dTarget = (ux - tx)^2 + (uz - tz)^2
          local isIdle = (not q or #q == 0)
          local sameCell = (activeRole == ("cell_" .. normCellIdx))
          local canReassign = isIdle or not activeRole or (tier == 4 and normCellIdx == 16) or (dTarget <= 1200^2)
          if canReassign and not sameCell then
            candidates[#candidates + 1] = {id = uID, d = dTarget, ux = ux, uz = uz}
          end
        end
      end
    end
    if #candidates == 0 then return false end

    table.sort(candidates, function(a, b) return a.d < b.d end)
    local roleDur = (normCellIdx == 16 and tier >= 3) and 750 or 300
    local squad, reachByMove = {}, {}
    for _, c in ipairs(candidates) do
      if #squad >= targetCount then break end
      local cDef = UnitDefs[Spring.GetUnitDefID(c.id) or -1]
      local isFlyer = cDef and cDef.canFly
      local mID = (not isFlyer) and cDef and cDef.moveDef and cDef.moveDef.id or "fly"
      local okReach = reachByMove[mID]
      if okReach == nil then
        okReach = isFlyer or canUnitReachPoint(c.id, tx, tz)
        reachByMove[mID] = okReach
      end
      if okReach then
        squad[#squad + 1] = c.id
        ctx.unitRole[c.id] = {role = "cell_" .. normCellIdx, untilFrame = nowFrame + roleDur}
      end
    end
    if #squad == 0 then return false end

    ctx.lastTargetCell = normCellIdx
    ctx.lastCellAttackFrame[normCellIdx] = nowFrame

    local leadX, leadZ, bestD = squad[1] and select(1, Spring.GetUnitPosition(squad[1])) or ctx.homeX, squad[1] and select(3, Spring.GetUnitPosition(squad[1])) or ctx.homeZ, math.huge
    for _, uID in ipairs(squad) do
      local ux, _, uz = Spring.GetUnitPosition(uID)
      if ux and uz then
        local d = (ux - tx)^2 + (uz - tz)^2
        if d < bestD then bestD, leadX, leadZ = d, ux, uz end
      end
    end

    local dx, dz = tx - leadX, tz - leadZ
    local dist = math.max(math.sqrt(dx * dx + dz * dz), 1)
    local fx, fz = dx / dist, dz / dist
    local px, pz = -fz, fx
    local maxArc = math.min(mapX, mapZ) * 0.22
    local arcWidth = math.min(maxArc, 140 + #squad * 26)

    local cellTargets = {}
    for _, eID in ipairs(Spring.GetUnitsInCylinder(tx, tz, 1150)) do
      local eTeam = Spring.GetUnitTeam(eID)
      if eTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, eTeam) then
        local los = Spring.GetUnitLosState(eID, ctx.id)
        local eDef = UnitDefs[Spring.GetUnitDefID(eID) or -1]
        local knownBuilding = (los and los.prevLos and eDef and eDef.isBuilding)
        if los and (los.los or los.radar or knownBuilding) then
          local ex, _, ez = Spring.GetUnitPosition(eID)
          if ex and ez then
            local pri = (eDef and (eDef.isBuilder or eDef.canResurrect) and not eDef.isFactory and 1)
              or (eDef and (eDef.isFactory or (eDef.extractsMetal or 0) > 0) and 2)
              or (eDef and eDef.isBuilding and 3) or 4
            cellTargets[#cellTargets + 1] = {id = eID, x = ex, z = ez, pri = pri, d = (ex - leadX)^2 + (ez - leadZ)^2}
          end
        end
      end
    end
    table.sort(cellTargets, function(a, b)
      if a.pri ~= b.pri then return a.pri < b.pri end
      return a.d < b.d
    end)

    local sweepR = math.min(mapX, mapZ) * 0.11
    for i, uID in ipairs(squad) do
      local defID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[defID or -1]
      local wRange = (def and def.maxWeaponRange) or 260
      local t = (#squad == 1) and 0 or (((i - 1) / (#squad - 1)) - 0.5) * 2.0
      local curveBack = (t * t) * 55 + math.max(0, wRange - 240) * 0.70
      local rawX = tx + px * (t * arcWidth) - fx * curveBack
      local rawZ = tz + pz * (t * arcWidth) - fz * curveBack
      local wx, wz = snapWalkablePos(defID, rawX, rawZ)
      if #cellTargets > 0 then
        local priTgt = cellTargets[((i - 1) % math.min(#cellTargets, 3)) + 1]
        Spring.GiveOrderToUnit(uID, CMD.FIGHT, {priTgt.x, Spring.GetGroundHeight(priTgt.x, priTgt.z), priTgt.z}, {})
        Spring.GiveOrderToUnit(uID, CMD.PATROL, {wx, Spring.GetGroundHeight(wx, wz), wz}, {"shift"})
      else
        local sx1, sz1 = snapWalkablePos(defID, tx + px * sweepR, tz + pz * sweepR)
        local sx2, sz2 = snapWalkablePos(defID, tx - px * sweepR, tz - pz * sweepR)
        Spring.GiveOrderToUnit(uID, CMD.FIGHT, {wx, Spring.GetGroundHeight(wx, wz), wz}, {})
        Spring.GiveOrderToUnit(uID, CMD.PATROL, {sx1, Spring.GetGroundHeight(sx1, sz1), sz1}, {"shift"})
        Spring.GiveOrderToUnit(uID, CMD.PATROL, {sx2, Spring.GetGroundHeight(sx2, sz2), sz2}, {"shift"})
      end
    end
    return true
  end

  local function patrolEnemyExpansions(ctx)
    if #metalSpots == 0 then scanMetalSpots() end
    if #metalSpots == 0 then return end
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      if Spring.GetUnitDefID(uID) == ctx.unitDefMap.scout then
        local q = Spring.GetUnitCommands(uID, 1)
        if not q or #q == 0 then
          local enemySpots = {}
          for _, s in ipairs(metalSpots) do
            if ((s.x - ctx.enemyX)^2 + (s.z - ctx.enemyZ)^2) < ((s.x - ctx.homeX)^2 + (s.z - ctx.homeZ)^2) * 1.4 then
              enemySpots[#enemySpots + 1] = s
            end
          end
          if #enemySpots > 0 then
            local s1 = enemySpots[math.random(#enemySpots)]
            local s2 = enemySpots[math.random(#enemySpots)]
            Spring.GiveOrderToUnit(uID, CMD.PATROL, {s1.x, Spring.GetGroundHeight(s1.x, s1.z), s1.z}, {})
            Spring.GiveOrderToUnit(uID, CMD.PATROL, {s2.x, Spring.GetGroundHeight(s2.x, s2.z), s2.z}, {"shift"})
          end
        end
      end
    end
  end

  local function hasQueuedBuilding(ctx, bDefID)
    if not bDefID then return false end
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      if def and def.isBuilder and not def.isFactory then
        for _, cmd in ipairs(Spring.GetUnitCommands(uID, 12) or {}) do
          if cmd.id == -bDefID then return true end
        end
      end
    end
    return false
  end

  local function orderRezAndReclaim(ctx, onlyIdle)
    local nowFrame = Spring.GetGameFrame()
    local rezUnits = {}
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
      local fleeing = ctx.fleeingUntil and (ctx.fleeingUntil[uID] or 0) > nowFrame
      if def and def.canResurrect and not fleeing then
        local isWelding = Spring.GetUnitIsBuilding(uID)
        local q = Spring.GetUnitCommands(uID, 1)
        local fCmd = q and q[ 1 ] and q[ 1 ].id
        local fPar = q and q[ 1 ] and q[ 1 ].params and q[ 1 ].params[ 1 ]
        local finishingRepair = false
        if fCmd == CMD.REPAIR and fPar and Spring.ValidUnitID(fPar) then
          local hp, maxHp = Spring.GetUnitHealth(fPar)
          if hp and maxHp and hp < maxHp then finishingRepair = true end
        end
        local vx, _, vz = Spring.GetUnitVelocity(uID)
        local isMoving = vx and ((vx*vx + vz*vz) > 1.0)
        if not isWelding and not finishingRepair and (not onlyIdle or not isMoving) then
          rezUnits[#rezUnits + 1] = uID
        end
      end
    end
    if #rezUnits == 0 then return false end

    local rx, _, rz = Spring.GetUnitPosition(rezUnits[ 1 ])
    rx, rz = rx or ctx.homeX, rz or ctx.homeZ

    local friendlyWreckMetal = 0
    local bestFX, bestFZ, bestFD = nil, nil, math.huge
    local bestBX, bestBZ, bestBD = nil, nil, math.huge
    local bestMX, bestMZ, bestMD = nil, nil, math.huge
    local bestEX, bestEZ, bestED = nil, nil, math.huge

    for _, fID in ipairs(Spring.GetAllFeatures()) do
      local mRem, _, eRem = Spring.GetFeatureResources(fID)
      local fx, _, fz = Spring.GetFeaturePosition(fID)
      if fx and fz then
        local dHome = (fx - ctx.homeX)^2 + (fz - ctx.homeZ)^2
        local dEnemy = (fx - ctx.enemyX)^2 + (fz - ctx.enemyZ)^2
        local dRez = (fx - rx)^2 + (fz - rz)^2
        if mRem and mRem > 15 then
          if dHome <= dEnemy then
            friendlyWreckMetal = friendlyWreckMetal + mRem
            if dRez < bestFD then bestFD, bestFX, bestFZ = dRez, fx, fz end
          end
          local fDef = FeatureDefs[Spring.GetFeatureDefID(fID) or -1]
          local fName = fDef and (fDef.name or ""):lower() or ""
          local isBldgWreck = (fDef and (fDef.footprintX or 1) >= 3) or fName:find("mex") or fName:find("solar") or fName:find("llt") or fName:find("lab") or fName:find("nano") or fName:find("fus")
          if isBldgWreck and dRez < bestBD then
            bestBD, bestBX, bestBZ = dRez, fx, fz
          elseif dRez < bestMD then
            bestMD, bestMX, bestMZ = dRez, fx, fz
          end
        elseif eRem and eRem > 20 and dRez < bestED then
          bestED, bestEX, bestEZ = dRez, fx, fz
        end
      end
    end

    local mCur, mStor, mPull, mInc = Spring.GetTeamResources(ctx.id, "metal")
    local metalStalling = ((mCur / math.max(mStor, 1)) < 0.20) and (mInc < mPull)

    if (metalStalling or friendlyWreckMetal > 500) and (bestFX or bestBX or bestMX) then
      local rxTgt = bestFX or bestBX or bestMX
      local rzTgt = bestFZ or bestBZ or bestMZ
      local ty = Spring.GetGroundHeight(rxTgt, rzTgt)
      for _, uID in ipairs(rezUnits) do
        Spring.GiveOrderToUnit(uID, CMD.RECLAIM, {rxTgt, ty, rzTgt, 260}, {})
      end
      return true
    end

    local nearHurt, lowestRatio = nil, 0.99
    for _, aID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local aDefID = Spring.GetUnitDefID(aID)
      if aDefID ~= ctx.unitDefMap.scout and aDefID ~= ctx.unitDefMap.raider then
        local hp, maxHp = Spring.GetUnitHealth(aID)
        if hp and maxHp and maxHp > 0 and (hp / maxHp) < lowestRatio then
          local ax, _, az = Spring.GetUnitPosition(aID)
          if ax and ((ax - rx)^2 + (az - rz)^2) <= 650^2 then
            lowestRatio, nearHurt = (hp / maxHp), aID
          end
        end
      end
    end
    if nearHurt then
      for _, uID in ipairs(rezUnits) do Spring.GiveOrderToUnit(uID, CMD.REPAIR, {nearHurt}, {}) end
      return true
    end

    local tx, tz = bestBX or bestMX or bestEX, bestBZ or bestMZ or bestEZ
    local canRez = (bestBX ~= nil or bestMX ~= nil)
    if tx then
      local ty = Spring.GetGroundHeight(tx, tz)
      for _, uID in ipairs(rezUnits) do
        if canRez then
          Spring.GiveOrderToUnit(uID, CMD.RESURRECT, {tx, ty, tz, 180}, {})
          Spring.GiveOrderToUnit(uID, CMD.RECLAIM, {tx, ty, tz, 180}, {"shift"})
        else
          Spring.GiveOrderToUnit(uID, CMD.RECLAIM, {tx, ty, tz, 180}, {})
        end
      end
      return true
    end
    return false
  end



  local function checkEnemyAir(ctx)
    if ctx.enemyAirSeen then return true end
    for _, uID in ipairs(Spring.GetAllUnits()) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
        local los = Spring.GetUnitLosState(uID, ctx.id)
        if los and los.los then
          local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
          if def and def.canFly and (def.maxWeaponRange or 0) > 0 then
            ctx.enemyAirSeen = true
            return true
          end
        end
      end
    end
    return false
  end



  local function computeActionMask(ctx)
    local mask = {}
    for i = 1, 39 do mask[i] = 0 end
    mask[1] = 1 -- Action 0: Wait / Hold always legal
    if ctx.apmTokens < 1.0 then return mask end

    local uMap = ctx.unitDefMap
    local nowFrame = Spring.GetGameFrame()
    local mCur, mStor, mPull, mInc = Spring.GetTeamResources(ctx.id, "metal")
    local eCur, eStor, ePull, eInc = Spring.GetTeamResources(ctx.id, "energy")
    local mRatio, eRatio = mCur / math.max(mStor, 1), eCur / math.max(eStor, 1)

    local f1, f2, fAir = findFactory(ctx, 1), findFactory(ctx, 2), findFactory(ctx, "air")
    local bMex2 = uMap.t2_mex and findBuilder(ctx, true, 3)
    local bMex = findBuilder(ctx, false, 3)
    if (bMex2 and findBestMexSpot(ctx, bMex2, true)) or (bMex and findBestMexSpot(ctx, bMex, false)) then
      mask[2] = 1 -- Act 1: Build Mex (T1 or T2 Moho upgrade)
    end
    local advSolarCnt = 0
    if uMap.advsolar then
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        if Spring.GetUnitDefID(uID) == uMap.advsolar then advSolarCnt = advSolarCnt + 1 end
      end
      if hasQueuedBuilding(ctx, uMap.advsolar) then advSolarCnt = advSolarCnt + 1 end
    end
    local starterEnergyCnt = 0
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      if dID == uMap.wind or dID == uMap.solar or dID == uMap.advsolar then
        starterEnergyCnt = starterEnergyCnt + 1
      end
    end
    local isWindMap = ((Game.windMax or 0) > 12 and uMap.wind ~= nil)
    local preLabMaxEnergy = isWindMap and 5 or 2
    local useAdvSolar = ((eInc or 0) >= 200.0 and uMap.advsolar ~= nil)
    local advSolarCapped = useAdvSolar and (advSolarCnt >= 4) and (not f2) and (not fAir)
    local preLabEnergyCapped = (not f1) and (starterEnergyCnt >= preLabMaxEnergy)
    local needEnergy = (not advSolarCapped) and (not preLabEnergyCapped) and ((not f1)
      or ((eInc or 0) < 500.0 and (eRatio < 0.75 or eInc < ePull + 45) and not (mRatio < 0.15 and eRatio > 0.35))
      or ((eInc or 0) >= 500.0 and (eRatio < 0.55 or eInc < ePull + 20)))
    if needEnergy and ((useAdvSolar and findNonComBuilder(ctx, 4)) or (not useAdvSolar and findBuilder(ctx, false, 2, true))) then
      mask[ 3 ] = 1 -- Act 2: Build Wind (max 5 pre-lab) / Solar (max 2 pre-lab) / Adv Solar (max 4 until T2/Air Lab)
    end
    local canBuildNano = (mRatio > 0.55 and mInc > mPull + 3.0 and eRatio > 0.40 and uMap.nano and findNonComBuilder(ctx, 3))
    local useT2Conv = ((eInc or 0) >= 350.0 and uMap.converter_t2 and findBuilder(ctx, true, 3))
    local canBuildConv = (f1 ~= nil and (eRatio > 0.65 and eInc > ePull + 25) and (useT2Conv or (uMap.converter and findBuilder(ctx, false, 3, true))))
    if canBuildNano or canBuildConv then
      mask[ 4 ] = 1 -- Act 3: Nano (only with positive metal surplus) / Converter
    end

    local hasStarterMex, hasStarterEnergy = false, false
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      if dID == uMap.mex then hasStarterMex = true end
      if dID == uMap.wind or dID == uMap.solar then hasStarterEnergy = true end
      if def and def.isBuilder and not def.isFactory then
        for _, cmd in ipairs(Spring.GetUnitCommands(uID, 10) or {}) do
          if cmd.id == -uMap.mex then hasStarterMex = true end
          if cmd.id == -uMap.wind or cmd.id == -uMap.solar then hasStarterEnergy = true end
        end
      end
    end
    if not f1 and not hasQueuedBuilding(ctx, uMap.lab1) and hasStarterMex and hasStarterEnergy and findBuilder(ctx, false, 3, true) then
      mask[ 5 ] = 1 -- Act 4: Build T1 Bot Lab after at least 1 Mex and 1 Wind/Solar
    end

    if f1 and not f2 and not hasQueuedBuilding(ctx, uMap.lab2) and mInc >= 16.0 and (eInc or 0) >= 380.0 and #getCompletedNanos(ctx) > 0 and findNonComBuilder(ctx, 4) then
      mask[6] = 1 -- Act 5: T2 Bot Lab within Nano range
    end
    if uMap.fusion and mInc >= 18.0 and (eInc or 0) >= 420.0 and findBuilder(ctx, true, 2) then mask[7] = 1 end -- Act 6: Fusion Reactor

    local f1Open = f1 and (getFactoryQueueLen(f1) < 3)
    local heavyT1Ready = (mInc >= 15.0)
    if f1Open then
      if uMap.raider then mask[8] = 1 end -- Act 7: Pawn / Welder
      if uMap.scout then mask[32] = 1 end -- Act 31: Tick Scout
      if heavyT1Ready then
        if uMap.skirm then mask[9] = 1 end -- Act 8: Rocketeer / Hound
        if uMap.riot then mask[10] = 1 end -- Act 9: Centurion / Sniper
        if uMap.assault then mask[33] = 1 end -- Act 32: Mace (Assault)
        if uMap.aa and checkEnemyAir(ctx) then mask[34] = 1 end -- Act 33: AA only after enemy air seen
      end
    end


    if not terrainScanned then scanTerrainGrid(uMap.raider) end
    if f1 and uMap.radar and not hasQueuedBuilding(ctx, uMap.radar) and mInc >= 5.0 and (eInc or 0) >= 80.0 then
      local radCnt = 0
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        if Spring.GetUnitDefID(uID) == uMap.radar then radCnt = radCnt + 1 end
      end
      local hasRadarBuilder = (radCnt == 0 and findBuilder(ctx, false, 3, true)) or (radCnt >= 1 and findNonComBuilder(ctx, 3, true))
      if radCnt < 3 and hasRadarBuilder then
        mask[11] = 1 -- Act 10: Build Radar Tower (1 home + 2 forward flanks)
      end
    end
    local army = getCombatUnits(ctx)
    if #army > 0 then
      local flip = (ctx.homeX > mapX * 0.5)
      local cellHasInterest = {[2] = true, [5] = true, [6] = true, [16] = true}
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        local dID = Spring.GetUnitDefID(uID)
        if dID == uMap.mex or dID == uMap.t2_mex or dID == uMap.con1 or dID == uMap.con2 or dID == uMap.rez then
          local ux, _, uz = Spring.GetUnitPosition(uID)
          if ux and uz then
            local nx, nz = flip and (1 - ux / mapX) or (ux / mapX), flip and (1 - uz / mapZ) or (uz / mapZ)
            local cIdx = math.min(3, math.max(0, math.floor(nz * 4))) * 4 + math.min(3, math.max(0, math.floor(nx * 4))) + 1
            cellHasInterest[cIdx] = true
          end
        end
      end
      for _, uID in ipairs(Spring.GetAllUnits()) do
        local uTeam = Spring.GetUnitTeam(uID)
        if uTeam ~= ctx.id and not Spring.AreTeamsAllied(ctx.id, uTeam) then
          local los = Spring.GetUnitLosState(uID, ctx.id)
          local eDef = UnitDefs[Spring.GetUnitDefID(uID) or -1]
          local knownBuilding = (los and los.prevLos and eDef and eDef.isBuilding)
          if los and (los.los or los.radar or knownBuilding) then
            local ex, _, ez = Spring.GetUnitPosition(uID)
            if ex and ez then
              local nx, nz = flip and (1 - ex / mapX) or (ex / mapX), flip and (1 - ez / mapZ) or (ez / mapZ)
              local er = math.min(3, math.max(0, math.floor(nz * 4)))
              local ec = math.min(3, math.max(0, math.floor(nx * 4)))
              local cIdx = er * 4 + ec + 1
              cellHasInterest[cIdx] = true
              if er > 0 then cellHasInterest[(er - 1) * 4 + ec + 1] = true end
              if er < 3 then cellHasInterest[(er + 1) * 4 + ec + 1] = true end
              if ec > 0 then cellHasInterest[er * 4 + (ec - 1) + 1] = true end
              if ec < 3 then cellHasInterest[er * 4 + (ec + 1) + 1] = true end
            end
          end
        end
      end
      for i = 1, 16 do
        if (cachedWreckGrid[i] or 0) > 120 then cellHasInterest[i] = true end
      end

      for cellIdx = 1, 16 do
        local wIdx = getWorldCellIdx(ctx, cellIdx)
        local cell = terrainGrid[wIdx]
        local lastCellF = (ctx.lastCellAttackFrame and ctx.lastCellAttackFrame[cellIdx]) or -999
        if cell and cell.valid and cellHasInterest[cellIdx] and (nowFrame - lastCellF) >= 75 then
          mask[11 + cellIdx] = 1 -- Acts 11..26: Grid Cell 1..16 Attack/Block/Defend
        end
      end
      if not (ctx.lastCombatAct == 27 and (nowFrame - ctx.lastCombatFrame) < 75) then
        for _, uID in ipairs(army) do
          local hp, maxHp = Spring.GetUnitHealth(uID)
          local ux, _, uz = Spring.GetUnitPosition(uID)
          local farFromHome = ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2 > 650^2)
          if farFromHome and hp and maxHp and (hp / maxHp) < 0.50 then mask[28] = 1 break end -- Act 27: Retreat wounded units outside home
        end
      end
    end

    local t1Cons, t2Cons, rezCnt, hasUnprotectedMex = 0, 0, 0, false
    for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[dID or -1]
      if dID == uMap.con1 then t1Cons = t1Cons + 1
      elseif dID == uMap.con2 then t2Cons = t2Cons + 1
      elseif dID == uMap.rez then rezCnt = rezCnt + 1
      elseif dID == uMap.mex and not hasUnprotectedMex and uMap.llt then
        local mx, _, mz = Spring.GetUnitPosition(uID)
        local nearLLT = false
        for _, nID in ipairs(Spring.GetUnitsInCylinder(mx, mz, 360, ctx.id)) do
          if Spring.GetUnitDefID(nID) == uMap.llt then nearLLT = true break end
        end
        if not nearLLT then hasUnprotectedMex = true end
      end
      if def and def.customParams and def.customParams.iscommander then
        local hp, maxHp = Spring.GetUnitHealth(uID)
        if hp and maxHp and (hp / maxHp) < 0.75 then mask[29] = 1 end -- Act 28: Com Retreat
      end
    end

    local homeTurrets = 0
    for _, uID in ipairs(Spring.GetUnitsInCylinder(ctx.homeX, ctx.homeZ, 650, ctx.id)) do
      local dID = Spring.GetUnitDefID(uID)
      if dID == uMap.llt or dID == uMap.hlt then homeTurrets = homeTurrets + 1 end
    end
    local needHomeDef = (homeTurrets < 3) and (mInc >= 8.0 or ((nowFrame - ctx.lastDamageFrame) <= 180))
    if (hasUnprotectedMex or needHomeDef) and findNonComBuilder(ctx, 3) then mask[30] = 1 end -- Act 29: Mex LLT / Base Perimeter Defense
    local qCon1 = f1 and getFactoryQueueLen(f1, uMap.con1) or 0
    local qCon2 = f2 and getFactoryQueueLen(f2, uMap.con2) or 0
    local qRez  = f1 and getFactoryQueueLen(f1, uMap.rez) or 0
    local totalCons = t1Cons + t2Cons + qCon1 + qCon2
    local reqMetalForNextCon = totalCons * 6.0

    local f2Idle = f2 and (not Spring.GetUnitIsBuilding(f2)) and (getFactoryQueueLen(f2) == 0)
    if (f2Idle and uMap.con2 and (ctx.t2BundlesQueued or 0) < 1 and (t2Cons + qCon2) == 0 and mInc >= reqMetalForNextCon)
      or (f1Open and uMap.con1 and qCon1 == 0 and totalCons < 4 and mInc >= reqMetalForNextCon) then
      mask[31] = 1 -- Act 30: Constructor (1x T2 Con + 2x Butler bundle once, or T1 Con)
    end
    if f1Open and uMap.rez and qRez == 0 and (rezCnt + qRez) < 2 and mInc >= 8.0 and eCur >= 200 then
      mask[35] = 1 -- Act 34: Rez-bot
    end

    local t2BundlePending = f2 and ((ctx.t2BundlesQueued or 0) >= 1) and (Spring.GetUnitIsBuilding(f2) ~= nil or getFactoryQueueLen(f2) > 0) and (t2Cons == 0)
    if f2 and not t2BundlePending and getFactoryQueueLen(f2) < 3 then mask[36] = 1 end -- Act 35: T2 Mix (waits for T2 Con + 2 Butlers bundle)
    if rezCnt >= 1 then mask[37] = 1 end -- Act 36: Rez/Reclaim

    local fAir = findFactory(ctx, "air")
    if f1 and not fAir and uMap.airlab and not hasQueuedBuilding(ctx, uMap.airlab) and mInc >= 14.0 and (eInc or 0) >= 320.0 and #getCompletedNanos(ctx) > 0 and findNonComBuilder(ctx, 4) then
      mask[38] = 1 -- Act 37: Build Aircraft Plant within Nano range
    end
    if fAir and getFactoryQueueLen(fAir) < 3 and (uMap.air_fighter or uMap.air_bomber) then
      mask[39] = 1 -- Act 38: Build Air Mix (Scout / Fighter / Bomber)
    end
    return mask
  end

  local function placeCompactNano(ctx, builder, opts)
    local nanoDef = ctx.unitDefMap.nano
    if not nanoDef or not builder then return false end
    local f1 = findFactory(ctx, 1)
    local cx, cz = ctx.homeX, ctx.homeZ
    if f1 then cx, _, cz = Spring.GetUnitPosition(f1) end
    local spots = {}
    for dx = -380, 380, 48 do
      for dz = -380, 380, 48 do
        local dSq = dx * dx + dz * dz
        if dSq >= 80^2 and dSq <= 380^2 then
          spots[#spots + 1] = {tx = cx + dx, tz = cz + dz, d = dSq}
        end
      end
    end
    table.sort(spots, function(a, b) return a.d < b.d end)
    for _, sp in ipairs(spots) do
      local tx = math.max(64, math.min(mapX - 64, sp.tx))
      local tz = math.max(64, math.min(mapZ - 64, sp.tz))
      local px, py, pz = Spring.Pos2BuildPos(nanoDef, tx, 0, tz)
      if px and not isBlockingFactoryExit(ctx, px, pz, nanoDef) and hasBuildingClearance(ctx, nanoDef, px, pz, 48) and Spring.TestBuildOrder(nanoDef, px, py, pz, 0) > 0 and canBuilderReachBuildSite(builder, nanoDef, px, pz) then
        Spring.GiveOrderToUnit(builder, -nanoDef, {px, py, pz, 0}, opts or {})
        lockCon(ctx, builder)
        return true
      end
    end
    return false
  end


  local function executeAction(ctx, act, sizeTier)
    act = tonumber(act) or 0
    sizeTier = tonumber(sizeTier) or 2
    local nowFrame = Spring.GetGameFrame()
    local uMap = ctx.unitDefMap
    if act == 0 then return true
    elseif act == 1 then return buildNearestMex(ctx)
    elseif act == 2 then
      local eCur, eStor, _, eInc = Spring.GetTeamResources(ctx.id, "energy")
      if (eCur / math.max(eStor, 1)) < 0.25 then
        for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
          if def and def.customParams and def.customParams.iscommander then
            local bTgt = Spring.GetUnitIsBuilding(uID)
            local bDef = bTgt and UnitDefs[Spring.GetUnitDefID(bTgt) or -1]
            local buildingEnergy = bDef and ((bDef.energyMake or 0) > 0 or (bDef.windGenerator or 0) > 0)
            if not buildingEnergy then
              Spring.GiveOrderToUnit(uID, CMD.STOP, {}, {})
            end
          end
        end
      end
      if (eInc or 0) >= 200.0 and uMap.advsolar then
        local advCnt = 0
        for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          if Spring.GetUnitDefID(uID) == uMap.advsolar then advCnt = advCnt + 1 end
        end
        if advCnt >= 4 and not findFactory(ctx, 2) and not findFactory(ctx, "air") then
          return false
        end
        if findNonComBuilder(ctx, 4) then
          return buildNearHome(ctx, uMap.advsolar, false, 4, false)
        end
        return false
      end
      return buildNearHome(ctx, ((Game.windMax or 0) > 12 and uMap.wind) or uMap.solar, false, 2, true)

    elseif act == 3 then
      local mCur, mStor, mPull, mInc = Spring.GetTeamResources(ctx.id, "metal")
      local eCur, eStor, ePull, eInc = Spring.GetTeamResources(ctx.id, "energy")
      if findFactory(ctx, 1) and (eCur / math.max(eStor, 1) > 0.65 and eInc > ePull + 25) then
        if (eInc or 0) >= 350.0 and uMap.converter_t2 and findBuilder(ctx, true, 3) then
          return buildNearHome(ctx, uMap.converter_t2, true, 3)
        elseif uMap.converter then
          return buildNearHome(ctx, uMap.converter, false, 3, true)
        end
      elseif (mCur / math.max(mStor, 1) > 0.55 and mInc > mPull + 3.0) and uMap.nano then
        local existingNano = findUnfinishedBlueprint(ctx, uMap.nano)
        if existingNano and rallyBuildersToAssist(ctx, existingNano, 650) then return true end
        local builder, isBusy = findNonComBuilder(ctx, 3)
        if not builder then return false end
        return placeCompactNano(ctx, builder, isBusy and {"shift"} or {})
      end
      return false
    elseif act == 4 then
      if not findFactory(ctx, 1) and not hasQueuedBuilding(ctx, uMap.lab1) then
        return buildNearHome(ctx, uMap.lab1, false, 2, true)
      end
      return false
    elseif act == 5 then
      if findFactory(ctx, 1) and not findFactory(ctx, 2) and not hasQueuedBuilding(ctx, uMap.lab2) then
        return placeNearNano(ctx, uMap.lab2)
      end
      return false
    elseif act == 6 then
      return uMap.fusion and buildNearHome(ctx, uMap.fusion, true) or false
    elseif act >= 7 and act <= 9 then
      local f1 = findFactory(ctx, 1)
      local uDef = (act == 7 and uMap.raider) or (act == 8 and uMap.skirm) or uMap.riot
      if f1 and uDef and getFactoryQueueLen(f1) < 3 then
        Spring.GiveOrderToUnit(f1, -uDef, {}, {})
        return true
      end
      return false
        elseif act == 10 then
      if not uMap.radar or hasQueuedBuilding(ctx, uMap.radar) then return false end
      local existingRads = {}
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        if Spring.GetUnitDefID(uID) == uMap.radar then
          local rx, _, rz = Spring.GetUnitPosition(uID)
          if rx and rz then existingRads[#existingRads + 1] = {x = rx, z = rz} end
        end
      end
      if #existingRads >= 3 then return false end

      if #existingRads == 0 then
        return buildNearHome(ctx, uMap.radar, false, 3, true)
      end

      local builder, isBusy = findNonComBuilder(ctx, 3, false)
      if not builder then builder, isBusy = findNonComBuilder(ctx, 3, true) end
      if not builder then return false end

      local dx, dz = (mapX * 0.5) - ctx.homeX, (mapZ * 0.5) - ctx.homeZ
      local len = math.max(math.sqrt(dx * dx + dz * dz), 1)
      local fx, fz = dx / len, dz / len
      local px0, pz0 = -fz, fx
      local flankSign = (#existingRads == 1) and -1 or 1
      local fwdDist = math.min(len * 0.72, 1350)
      local sideDist = math.min(math.min(mapX, mapZ) * 0.24, 1150) * flankSign
      local anchorX = ctx.homeX + fx * fwdDist + px0 * sideDist
      local anchorZ = ctx.homeZ + fz * fwdDist + pz0 * sideDist

      local bestPx, bestPy, bestPz, bestH = nil, nil, nil, -1e9
      for offX = -420, 420, 84 do
        for offZ = -420, 420, 84 do
          local tx = math.max(96, math.min(mapX - 96, anchorX + offX))
          local tz = math.max(96, math.min(mapZ - 96, anchorZ + offZ))
          local px, py, pz = Spring.Pos2BuildPos(uMap.radar, tx, 0, tz)
          if px and not isBlockingFactoryExit(ctx, px, pz, uMap.radar) and not isMexSpotThreatened(ctx, px, pz) then
            local farEnough = true
            for _, er in ipairs(existingRads) do
              if (px - er.x)^2 + (pz - er.z)^2 < 1800^2 then farEnough = false break end
            end
            if farEnough and Spring.TestBuildOrder(uMap.radar, px, py, pz, 0) > 0 then
              local gH = Spring.GetGroundHeight(px, pz) or 0
              if gH > bestH then
                bestH, bestPx, bestPy, bestPz = gH, px, py, pz
              end
            end
          end
        end
      end
      if bestPx then
        Spring.GiveOrderToUnit(builder, -uMap.radar, {bestPx, bestPy, bestPz, 0}, isBusy and {"shift"} or {})
        lockCon(ctx, builder)
        return true
      end
      return false
    elseif act >= 11 and act <= 26 then
      if orderGridAttack(ctx, act - 10, sizeTier) then ctx.lastCombatAct, ctx.lastCombatFrame = act, nowFrame return true end
      return false
    elseif act == 27 then
      local hy = Spring.GetGroundHeight(ctx.homeX, ctx.homeZ)
      local retreated = false
      for _, uID in ipairs(getCombatUnits(ctx)) do
        local hp, maxHp = Spring.GetUnitHealth(uID)
        local ux, _, uz = Spring.GetUnitPosition(uID)
        if ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2 > 650^2) and hp and maxHp and (hp / maxHp) < 0.50 then
          Spring.GiveOrderToUnit(uID, CMD.MOVE, {ctx.homeX, hy, ctx.homeZ}, {})
          retreated = true
        end
      end
      if retreated then ctx.lastCombatAct, ctx.lastCombatFrame = act, nowFrame end
      return retreated
    elseif act == 28 then
      local hy = Spring.GetGroundHeight(ctx.homeX, ctx.homeZ)
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
        if def and def.customParams and def.customParams.iscommander then
          local hp, maxHp = Spring.GetUnitHealth(uID)
          if hp and maxHp and (hp / maxHp) < 0.75 then
            Spring.GiveOrderToUnit(uID, CMD.MOVE, {ctx.homeX, hy, ctx.homeZ}, {})
            return true
          end
        end
      end
      return false
    elseif act == 29 and uMap.llt then
      for _, mID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        if Spring.GetUnitDefID(mID) == uMap.mex then
          local mx, _, mz = Spring.GetUnitPosition(mID)
          local hasLLT = false
          for _, nID in ipairs(Spring.GetUnitsInCylinder(mx, mz, 360, ctx.id)) do
            if Spring.GetUnitDefID(nID) == uMap.llt then hasLLT = true break end
          end
          if not hasLLT then
            local inBase = ((mx - ctx.homeX)^2 + (mz - ctx.homeZ)^2) <= 520^2
            local builder, isBusy = inBase and findBuilder(ctx, false, 3) or findNonComBuilder(ctx, 3, inBase)
            if builder and (inBase or builder ~= ctx.baseConID) then
              for ang = 0, math.pi * 1.75, math.pi * 0.25 do
                local px, py, pz = Spring.Pos2BuildPos(uMap.llt, mx + math.cos(ang) * 90, 0, mz + math.sin(ang) * 90)
                if px and Spring.TestBuildOrder(uMap.llt, px, py, pz, 0) > 0 then
                  Spring.GiveOrderToUnit(builder, -uMap.llt, {px, py, pz, 0}, isBusy and {"shift"} or {})
                  lockCon(ctx, builder)
                  return true
                end
              end
            end
          end
        end
      end
      local mCur, _, _, mInc = Spring.GetTeamResources(ctx.id, "metal")
      local eCur, _, _, eInc = Spring.GetTeamResources(ctx.id, "energy")
      local turDef = (uMap.hlt and mInc >= 12.0 and (eInc or 0) >= 240.0) and uMap.hlt or uMap.llt
      local builder, isBusy = findNonComBuilder(ctx, 3, true)
      if builder and turDef then
        local dx, dz = ctx.enemyX - ctx.homeX, ctx.enemyZ - ctx.homeZ
        local dLen = math.max(math.sqrt(dx*dx + dz*dz), 1)
        local fx, fz = dx / dLen, dz / dLen
        local px0, pz0 = -fz, fx
        for _, dist in ipairs({360, 440, 280}) do
          for _, sideOff in ipairs({0, -180, 180, -320, 320}) do
            local tx = math.max(80, math.min(mapX - 80, ctx.homeX + fx * dist + px0 * sideOff))
            local tz = math.max(80, math.min(mapZ - 80, ctx.homeZ + fz * dist + pz0 * sideOff))
            local px, py, pz = Spring.Pos2BuildPos(turDef, tx, 0, tz)
            if px and not isBlockingFactoryExit(ctx, px, pz, turDef) and Spring.TestBuildOrder(turDef, px, py, pz, 0) > 0 then
              Spring.GiveOrderToUnit(builder, -turDef, {px, py, pz, 0}, isBusy and {"shift"} or {})
              lockCon(ctx, builder)
              return true
            end
          end
        end
      end
      return false
    elseif act == 30 then
      local t1Cons, t2Cons = 0, 0
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        local dID = Spring.GetUnitDefID(uID)
        if dID == uMap.con1 then t1Cons = t1Cons + 1 elseif dID == uMap.con2 then t2Cons = t2Cons + 1 end
      end
      local f2, f1 = findFactory(ctx, 2), findFactory(ctx, 1)
      local qCon1 = f1 and getFactoryQueueLen(f1, uMap.con1) or 0
      local qCon2 = f2 and getFactoryQueueLen(f2, uMap.con2) or 0
      local totalCons = t1Cons + t2Cons + qCon1 + qCon2
      if f2 and uMap.con2 and (ctx.t2BundlesQueued or 0) < 1 and (t2Cons + qCon2) == 0 and not Spring.GetUnitIsBuilding(f2) and getFactoryQueueLen(f2) == 0 then
        ctx.t2BundlesQueued = 1
        Spring.GiveOrderToUnit(f2, -uMap.con2, {}, {})
        if uMap.assist_bot then
          Spring.GiveOrderToUnit(f2, -uMap.assist_bot, {}, {"shift"})
          Spring.GiveOrderToUnit(f2, -uMap.assist_bot, {}, {"shift"})
        end
        return true
      elseif f1 and uMap.con1 and qCon1 == 0 and totalCons < 4 and getFactoryQueueLen(f1) < 3 then
        Spring.GiveOrderToUnit(f1, -uMap.con1, {}, (t1Cons < 2) and {"alt"} or {})
        return true
      end
      return false
    elseif act >= 31 and act <= 34 then
      local f1 = findFactory(ctx, 1)
      local uDef = (act == 31 and uMap.scout) or (act == 32 and uMap.assault) or (act == 33 and uMap.aa) or uMap.rez
      if f1 and uDef and getFactoryQueueLen(f1) < 3 then
        if act == 34 then
          local rezCnt = 0
          for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
            if Spring.GetUnitDefID(uID) == uMap.rez then rezCnt = rezCnt + 1 end
          end
          if rezCnt >= 2 then return false end
        end
        Spring.GiveOrderToUnit(f1, -uDef, {}, {})
        return true
      end
      return false
    elseif act == 35 then
      local f2 = findFactory(ctx, 2)
      local hasT2Con = false
      for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
        if Spring.GetUnitDefID(uID) == uMap.con2 then hasT2Con = true break end
      end
      local bundleStillBuilding = ((ctx.t2BundlesQueued or 0) >= 1) and (not hasT2Con) and (Spring.GetUnitIsBuilding(f2) ~= nil or getFactoryQueueLen(f2) > 0)
      if f2 and not bundleStillBuilding and getFactoryQueueLen(f2) < 3 then
        local choices = {}
        if uMap.t2_brawler then choices[#choices + 1] = uMap.t2_brawler end
        if uMap.t2_skirm then choices[#choices + 1] = uMap.t2_skirm end
        if uMap.t2_sniper then choices[#choices + 1] = uMap.t2_sniper end
        if #choices > 0 then
          local pick = choices[math.random(1, #choices)]
          Spring.GiveOrderToUnit(f2, -pick, {}, {})
          return true
        end
      end
      return false
    elseif act == 36 then
      return orderRezAndReclaim(ctx, false)
    elseif act == 37 then
      if findFactory(ctx, 1) and not findFactory(ctx, "air") and uMap.airlab and not hasQueuedBuilding(ctx, uMap.airlab) then
        return placeNearNano(ctx, uMap.airlab)
      end
      return false
    elseif act == 38 then
      local fAir = findFactory(ctx, "air")
      if fAir and getFactoryQueueLen(fAir) < 3 then
        local airScouts, fighters, bombers = 0, 0, 0
        for _, uID in ipairs(Spring.GetTeamUnits(ctx.id)) do
          local dID = Spring.GetUnitDefID(uID)
          if dID == uMap.air_scout then airScouts = airScouts + 1
          elseif dID == uMap.air_fighter then fighters = fighters + 1
          elseif dID == uMap.air_bomber then bombers = bombers + 1 end
        end
        local qFighters = uMap.air_fighter and getFactoryQueueLen(fAir, uMap.air_fighter) or 0
        local qBombers  = uMap.air_bomber and getFactoryQueueLen(fAir, uMap.air_bomber) or 0
        local totF, totB = fighters + qFighters, bombers + qBombers
        local pick = nil
        if airScouts < 1 and uMap.air_scout then
          pick = uMap.air_scout
        elseif uMap.air_fighter and (totF < 2 or totF <= totB) then
          pick = uMap.air_fighter
        else
          pick = uMap.air_bomber or uMap.air_fighter
        end
        if pick then
          Spring.GiveOrderToUnit(fAir, -pick, {}, {})
          return true
        end
      end
      return false
    end
    return false
  end
  local function buildStatePayload(ctx, frame)
    local tID, uMap = ctx.id, ctx.unitDefMap
    local mCur, mStor, mPull, mInc = Spring.GetTeamResources(tID, "metal")
    local eCur, eStor, ePull, eInc = Spring.GetTeamResources(tID, "energy")
    local comHp, armyMetal, defMetal, bldgMetal, buildPower, fac1, fac2, enemyMetal, idleCons, conCount = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    local pendingLab, pendingMex, pendingEcon = 0, 0, 0
    if not terrainScanned then scanTerrainGrid(uMap.raider) end
    local flip = (ctx.homeX > mapX * 0.5)
    local grid = {}
    for i = 1, 16 do
      local wIdx = flip and (17 - i) or i
      local pass = (terrainGrid[wIdx] and terrainGrid[wIdx].passability) or 1.0
      grid[i] = {ally = 0, enemy = 0, wreck = 0, static_def = 0, passability = pass}
    end
    local allyRoles, enemyRoles = {raider = 0, riot = 0, skirm = 0, t2 = 0}, {raider = 0, riot = 0, skirm = 0, t2 = 0}
    local minThreatDist = 1.42

    local function cellIdx(nx, nz)
      return math.min(3, math.max(0, math.floor(nz * 4))) * 4 + math.min(3, math.max(0, math.floor(nx * 4))) + 1
    end

    for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
      local x, _, z = Spring.GetUnitPosition(uID)
      local hp, maxHp = Spring.GetUnitHealth(uID)
      local defID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[defID or -1]
      if x and z and def then
        local nx, nz = flip and (1 - x / mapX) or (x / mapX), flip and (1 - z / mapZ) or (z / mapZ)
        if (def.customParams and def.customParams.iscommander) then comHp = hp / math.max(maxHp, 1) end
        if (def.buildSpeed or 0) > 0 then buildPower = buildPower + def.buildSpeed end
        if def.isBuilder and not def.isFactory then
          for _, cmd in ipairs(Spring.GetUnitCommands(uID, 10) or {}) do
            if cmd.id < 0 then
              local bID = -cmd.id
              if bID == uMap.lab1 or bID == uMap.lab2 then pendingLab = 1
              elseif bID == uMap.mex then pendingMex = pendingMex + 1
              elseif bID == uMap.wind or bID == uMap.solar or bID == uMap.nano or bID == uMap.converter or bID == uMap.fusion then
                pendingEcon = pendingEcon + 1
              end
            end
          end
        end
        if def.isBuilder and not def.isFactory and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
          conCount = conCount + 1
          local q = Spring.GetUnitCommands(uID, 1)
          local firstId = q and q[1] and q[1].id
          local isWorking = (firstId == CMD.GUARD or firstId == CMD.REPAIR) or Spring.GetUnitIsBuilding(uID)
          if (not q or #q == 0) and not isWorking then idleCons = idleCons + 1 end
        end
        if defID == uMap.lab1 then fac1 = fac1 + 1 end
        if defID == uMap.lab2 then fac2 = fac2 + 1 end
        if def.isBuilding then
          bldgMetal = bldgMetal + (def.metalCost or 0)
          if #def.weapons > 0 then defMetal = defMetal + (def.metalCost or 0) end
        elseif not def.isBuilding and not def.isBuilder and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
          local cost = def.metalCost or 0
          armyMetal = armyMetal + cost
          local idx = cellIdx(nx, nz)
          grid[idx].ally = grid[idx].ally + cost
          local b = getUnitBucket(def)
          allyRoles[b] = allyRoles[b] + cost
        end
      end
    end
    for _, uID in ipairs(Spring.GetAllUnits()) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= tID and not Spring.AreTeamsAllied(tID, uTeam) then
        local los = Spring.GetUnitLosState(uID, tID)
        local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
        local knownBuilding = (los and los.prevLos and def and def.isBuilding)
        if los and (los.los or los.radar or knownBuilding) then
          local x, _, z = Spring.GetUnitPosition(uID)
          local nx, nz = flip and (1 - x / mapX) or (x / mapX), flip and (1 - z / mapZ) or (z / mapZ)
          local cost = (def and def.metalCost) or 150
          enemyMetal = enemyMetal + cost
          local idx = cellIdx(nx, nz)
          grid[idx].enemy = grid[idx].enemy + cost
          if def and def.isBuilding and def.weapons and #def.weapons > 0 then
            grid[idx].static_def = grid[idx].static_def + cost
          end
          local dHome = math.sqrt((nx - 0.2)^2 + (nz - 0.2)^2)
          if dHome < minThreatDist then minThreatDist = dHome end
          if los.los and def and not def.isBuilding then
            local b = getUnitBucket(def)
            enemyRoles[b] = enemyRoles[b] + cost
          end
        end
      end
    end

    if (frame - lastWreckScanFrame) >= 60 then
      lastWreckScanFrame = frame
      for i = 1, 16 do cachedWreckGrid[i] = 0 end
      for _, fID in ipairs(Spring.GetAllFeatures()) do
        local mRem = Spring.GetFeatureResources(fID)
        if mRem and mRem > 15 then
          local fx, _, fz = Spring.GetFeaturePosition(fID)
          if fx and fz then
            local idx = cellIdx(flip and (1 - fx / mapX) or (fx / mapX), flip and (1 - fz / mapZ) or (fz / mapZ))
            cachedWreckGrid[idx] = cachedWreckGrid[idx] + mRem
          end
        end
      end
    end
    for i = 1, 16 do grid[i].wreck = cachedWreckGrid[i] end

    local curWasted = ctx.wastedAct
    ctx.wastedAct = 0
    local myAlly = select(6, Spring.GetTeamInfo(tID))
    local didWin = (gameOver and winningAlly == myAlly)
    local gaiaID = Spring.GetGaiaTeamID and Spring.GetGaiaTeamID() or -1
    local dtSec = 12.0 / 30.0
    ctx.totalMProd = (ctx.totalMProd or 0) + (mInc or 0) * dtSec
    ctx.totalEProd = (ctx.totalEProd or 0) + (eInc or 0) * dtSec

    local enMProd, enEProd, enMIncCur, enEIncCur = 0, 0, 0, 0
    for _, otherID in ipairs(Spring.GetTeamList()) do
      if otherID ~= tID and otherID ~= gaiaID and not Spring.AreTeamsAllied(tID, otherID) then
        local oCtx = getTeamCtx(otherID)
        local _, _, _, omInc = Spring.GetTeamResources(otherID, "metal")
        local _, _, _, oeInc = Spring.GetTeamResources(otherID, "energy")
        enMIncCur = enMIncCur + (omInc or 0)
        enEIncCur = enEIncCur + (oeInc or 0)
        if not oCtx.active then
          oCtx.totalMProd = (oCtx.totalMProd or 0) + (omInc or 0) * dtSec
          oCtx.totalEProd = (oCtx.totalEProd or 0) + (oeInc or 0) * dtSec
        end
        enMProd = enMProd + (oCtx.totalMProd or 0)
        enEProd = enEProd + (oCtx.totalEProd or 0)
      end
    end

    local finalStats = {
      my_m_prod = ctx.totalMProd,
      en_m_prod = enMProd,
      my_e_prod = ctx.totalEProd,
      en_e_prod = enEProd,
      my_dmg_dealt = 0,
      my_dmg_recv = 0,
    }
    if (gameOver or frame == 36000 or frame >= 81000) and Spring.GetTeamStatsHistory then
      local myHist = Spring.GetTeamStatsHistory(tID)
      local myLast = (type(myHist) == "table") and myHist[#myHist]
      if type(myLast) == "table" then
        finalStats.my_dmg_dealt = myLast.damageDealt or 0
        finalStats.my_dmg_recv = myLast.damageReceived or 0
      end
    end


    if #metalSpots == 0 then scanMetalSpots() end
    local uncappedHomeMexes = 0
    for _, s in ipairs(metalSpots) do
      local gH = Spring.GetGroundHeight(s.x, s.z) or 0
      local dHome = (s.x - ctx.homeX)^2 + (s.z - ctx.homeZ)^2
      local dEnemy = (s.x - ctx.enemyX)^2 + (s.z - ctx.enemyZ)^2
      if gH >= -18 and dHome <= dEnemy then
        local capped = false
        for _, u in ipairs(Spring.GetUnitsInCylinder(s.x, s.z, 64, tID)) do
          local uDef = Spring.GetUnitDefID(u)
          if uDef == uMap.mex or uDef == uMap.t2_mex then
            capped = true
            break
          end
        end
        if not capped then
          uncappedHomeMexes = uncappedHomeMexes + 1
        end
      end
    end

    return Json.encode({

      frame = frame, game_over = gameOver, won = didWin,
      action_mask = computeActionMask(ctx),
      econ = {
        m_ratio = mCur / math.max(mStor, 1), e_ratio = eCur / math.max(eStor, 1),
        m_inc = mInc, m_pull = mPull, e_inc = eInc, e_pull = ePull,
        wind_min = Game.windMin or 0, wind_max = Game.windMax or 0,
        com_hp = comHp, build_power = buildPower, fac1 = fac1, fac2 = fac2,
        army_metal = armyMetal, def_metal = defMetal, bldg_metal = bldgMetal, enemy_metal = enemyMetal,
        idle_cons = idleCons, con_count = conCount, under_attack = ((frame - ctx.lastDamageFrame) <= 90) and 1 or 0,
        apm_ratio = ctx.apmTokens / MAX_TOKENS, min_threat = minThreatDist,
        pending_lab = pendingLab, pending_mex = pendingMex, pending_econ = pendingEcon,
        last_target_cell = (ctx.lastTargetCell or 0) / 16.0,
        en_m_inc = enMIncCur, en_e_inc = enEIncCur,
        uncapped_home_mexes = uncappedHomeMexes,
        dmg_dealt = ctx.totalDmgDealt or 0,
        wasted_act = curWasted
      },
      final_stats = finalStats, grid = grid, ally_roles = allyRoles, enemy_roles = enemyRoles
    })
  end

  local vanguardWeights = nil
  local function loadVanguardWeights()
    if vanguardWeights ~= nil then return vanguardWeights ~= false end
    local ok, tbl = pcall(VFS.Include, "LuaRules/Configs/vanguard_weights.lua")
    if ok and type(tbl) == "table" and tbl.w1 and tbl.w2 and tbl.w3 then
      vanguardWeights = tbl
      Spring.Echo("[Vanguard] Loaded pure-Lua neural network weights successfully.")
      return true
    end
    Spring.Echo("[Vanguard] ERROR loading weights: " .. tostring(tbl))
    vanguardWeights = false
    return false
  end

  local function encodeObsLua(ctx, frame)
    local tID, uMap = ctx.id, ctx.unitDefMap
    local mCur, mStor, mPull, mInc = Spring.GetTeamResources(tID, "metal")
    local eCur, eStor, ePull, eInc = Spring.GetTeamResources(tID, "energy")
    local comHp, armyMetal, defMetal, bldgMetal, buildPower, fac1, fac2, enemyMetal, idleCons, conCount = 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    local pendingLab, pendingMex, pendingEcon = 0, 0, 0
    if not terrainScanned then scanTerrainGrid(uMap.raider) end
    local flip = (ctx.homeX > mapX * 0.5)
    local grid = {}
    for i = 1, 16 do
      local wIdx = flip and (17 - i) or i
      local pass = (terrainGrid[wIdx] and terrainGrid[wIdx].passability) or 1.0
      grid[i] = {ally = 0, enemy = 0, wreck = 0, static_def = 0, passability = pass}
    end
    local allyRoles, enemyRoles = {raider = 0, riot = 0, skirm = 0, t2 = 0}, {raider = 0, riot = 0, skirm = 0, t2 = 0}
    local minThreatDist = 1.42

    local function cellIdx(nx, nz)
      return math.min(3, math.max(0, math.floor(nz * 4))) * 4 + math.min(3, math.max(0, math.floor(nx * 4))) + 1
    end

    for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
      local x, _, z = Spring.GetUnitPosition(uID)
      local hp, maxHp = Spring.GetUnitHealth(uID)
      local defID = Spring.GetUnitDefID(uID)
      local def = UnitDefs[defID or -1]
      if x and z and def then
        local nx, nz = flip and (1 - x / mapX) or (x / mapX), flip and (1 - z / mapZ) or (z / mapZ)
        if (def.customParams and def.customParams.iscommander) then comHp = hp / math.max(maxHp, 1) end
        if (def.buildSpeed or 0) > 0 then buildPower = buildPower + def.buildSpeed end
        if def.isBuilder and not def.isFactory then
          for _, cmd in ipairs(Spring.GetUnitCommands(uID, 10) or {}) do
            if cmd.id < 0 then
              local bID = -cmd.id
              if bID == uMap.lab1 or bID == uMap.lab2 then pendingLab = 1
              elseif bID == uMap.mex then pendingMex = pendingMex + 1
              elseif bID == uMap.wind or bID == uMap.solar or bID == uMap.nano or bID == uMap.converter or bID == uMap.fusion then
                pendingEcon = pendingEcon + 1
              end
            end
          end
        end
        if def.isBuilder and not def.isFactory and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
          conCount = conCount + 1
          local q = Spring.GetUnitCommands(uID, 1)
          local firstId = q and q[1] and q[1].id
          local isWorking = (firstId == CMD.GUARD or firstId == CMD.REPAIR) or Spring.GetUnitIsBuilding(uID)
          if (not q or #q == 0) and not isWorking then idleCons = idleCons + 1 end
        end
        if defID == uMap.lab1 then fac1 = fac1 + 1 end
        if defID == uMap.lab2 then fac2 = fac2 + 1 end
        if def.isBuilding then
          bldgMetal = bldgMetal + (def.metalCost or 0)
          if #def.weapons > 0 then defMetal = defMetal + (def.metalCost or 0) end
        elseif not def.isBuilding and not def.isBuilder and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
          local cost = def.metalCost or 0
          armyMetal = armyMetal + cost
          local idx = cellIdx(nx, nz)
          grid[idx].ally = grid[idx].ally + cost
          local b = getUnitBucket(def)
          allyRoles[b] = allyRoles[b] + cost
        end
      end
    end
    for _, uID in ipairs(Spring.GetAllUnits()) do
      local uTeam = Spring.GetUnitTeam(uID)
      if uTeam ~= tID and not Spring.AreTeamsAllied(tID, uTeam) then
        local los = Spring.GetUnitLosState(uID, tID)
        local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
        local knownBuilding = (los and los.prevLos and def and def.isBuilding)
        if los and (los.los or los.radar or knownBuilding) then
          local x, _, z = Spring.GetUnitPosition(uID)
          if x and z then
            local nx, nz = flip and (1 - x / mapX) or (x / mapX), flip and (1 - z / mapZ) or (z / mapZ)
            local cost = (def and def.metalCost) or 150
            enemyMetal = enemyMetal + cost
            local idx = cellIdx(nx, nz)
            grid[idx].enemy = grid[idx].enemy + cost
            if def and def.isBuilding and def.weapons and #def.weapons > 0 then
              grid[idx].static_def = grid[idx].static_def + cost
            end
            local dHome = math.sqrt((nx - 0.2)^2 + (nz - 0.2)^2)
            if dHome < minThreatDist then minThreatDist = dHome end
            if los.los and def and not def.isBuilding then
              local b = getUnitBucket(def)
              enemyRoles[b] = enemyRoles[b] + cost
            end
          end
        end
      end
    end
    if (frame - lastWreckScanFrame) >= 60 then
      lastWreckScanFrame = frame
      for i = 1, 16 do cachedWreckGrid[i] = 0 end
      for _, fID in ipairs(Spring.GetAllFeatures()) do
        local mRem = Spring.GetFeatureResources(fID)
        if mRem and mRem > 15 then
          local fx, _, fz = Spring.GetFeaturePosition(fID)
          if fx and fz then
            local idx = cellIdx(flip and (1 - fx / mapX) or (fx / mapX), flip and (1 - fz / mapZ) or (fz / mapZ))
            cachedWreckGrid[idx] = cachedWreckGrid[idx] + mRem
          end
        end
      end
    end
    for i = 1, 16 do grid[i].wreck = cachedWreckGrid[i] end

    local apmRatio = ctx.apmTokens / MAX_TOKENS
    local threatNorm = math.min(minThreatDist / 1.42, 1.0)
    local obs = {
      math.sqrt(math.max(0.0, math.min(1.0, mCur / math.max(mStor, 1)))),
      math.sqrt(math.max(0.0, math.min(1.0, eCur / math.max(eStor, 1)))),
      math.tanh((mInc or 0) / 50.0), math.tanh((mPull or 0) / 50.0),
      math.tanh((eInc or 0) / 500.0), math.tanh((ePull or 0) / 500.0),
      (Game.windMin or 0) / 25.0, (Game.windMax or 0) / 25.0,
      comHp, math.tanh(buildPower / 500.0),
      math.min(fac1 / 3.0, 1.0), math.min(fac2 / 2.0, 1.0),
      math.tanh(armyMetal / 3000.0), math.tanh(enemyMetal / 3000.0),
      math.min(idleCons / 5.0, 1.0), ((frame - ctx.lastDamageFrame) <= 90) and 1.0 or 0.0,
      apmRatio, threatNorm,
      (ctx.lastTargetCell or 0) / 16.0, 0.0,
      pendingLab, math.min(pendingMex / 3.0, 1.0),
      math.min(pendingEcon / 5.0, 1.0),
    }
    for i = 1, 16 do
      obs[#obs + 1] = math.tanh(grid[i].ally / 1500.0)
      obs[#obs + 1] = math.tanh(grid[i].enemy / 1500.0)
      obs[#obs + 1] = math.tanh(grid[i].wreck / 800.0)
      obs[#obs + 1] = math.tanh(grid[i].static_def / 600.0)
      obs[#obs + 1] = grid[i].passability
    end
    local aTot = math.max(allyRoles.raider + allyRoles.riot + allyRoles.skirm + allyRoles.t2, 1.0)
    local eTot = math.max(enemyRoles.raider + enemyRoles.riot + enemyRoles.skirm + enemyRoles.t2, 1.0)
    obs[#obs + 1] = allyRoles.raider / aTot
    obs[#obs + 1] = allyRoles.riot / aTot
    obs[#obs + 1] = allyRoles.skirm / aTot
    obs[#obs + 1] = allyRoles.t2 / aTot
    obs[#obs + 1] = enemyRoles.raider / eTot
    obs[#obs + 1] = enemyRoles.riot / eTot
    obs[#obs + 1] = enemyRoles.skirm / eTot
    obs[#obs + 1] = enemyRoles.t2 / eTot
    return obs
  end

  local function predictVanguardAction(ctx, frame)
    if not loadVanguardWeights() then return 0 end
    local W = vanguardWeights
    local obs = encodeObsLua(ctx, frame)
    local mask = computeActionMask(ctx)
    local h1, h2 = {}, {}
    for i = 1, 256 do
      local sum = W.b1[i]
      local row = W.w1[i]
      for j = 1, 111 do sum = sum + row[j] * obs[j] end
      h1[i] = math.tanh(sum)
    end
    for i = 1, 256 do
      local sum = W.b2[i]
      local row = W.w2[i]
      for j = 1, 256 do sum = sum + row[j] * h1[j] end
      h2[i] = math.tanh(sum)
    end
    local logits, maxLogit = {}, -1e18
    for i = 1, 39 do
      if mask[i] == 1 then
        local sum = W.b3[i]
        local row = W.w3[i]
        for j = 1, 256 do sum = sum + row[j] * h2[j] end
        logits[i] = sum
        if sum > maxLogit then maxLogit = sum end
      end
    end
    local temp = 0.85
    local weights, totalW = {}, 0.0
    for i, lg in pairs(logits) do
      local w = math.exp((lg - maxLogit) / temp)
      if w >= 0.05 then
        weights[i] = w
        totalW = totalW + w
      end
    end
    if totalW <= 0.0 then return 0, 2 end
    local chosenAct = 0
    local r = math.random() * totalW
    local cum = 0.0
    for i, w in pairs(weights) do
      cum = cum + w
      if r <= cum then chosenAct = i - 1 break end
    end
    local chosenTier = 2
    if #W.w3 >= 44 then
      local tLogits, maxT = {}, -1e18
      for k = 1, 5 do
        local rowIdx = 39 + k
        local sum = W.b3[rowIdx]
        local row = W.w3[rowIdx]
        for j = 1, 256 do sum = sum + row[j] * h2[j] end
        tLogits[k] = sum
        if sum > maxT then maxT = sum end
      end
      local tWeights, totTW = {}, 0.0
      for k = 1, 5 do
        local tw = math.exp((tLogits[k] - maxT) / temp)
        tWeights[k] = tw
        totTW = totTW + tw
      end
      if totTW > 0.0 then
        local tr = math.random() * totTW
        local tcum = 0.0
        for k = 1, 5 do
          tcum = tcum + tWeights[k]
          if tr <= tcum then chosenTier = k - 1 break end
        end
      end
    end
    return chosenAct, chosenTier
  end

  function gadget:GameFrame(frame)
    if not matchStarted then return end
    if frame == 30 and #metalSpots == 0 then scanMetalSpots() end
    if frame % 60 == 0 then
      for tID, ctx in pairs(teams) do
        local ctx = teams[tID]
        if ctx and ctx.active then
          if ctx.unitDefMap.nano then
            local f1 = findFactory(ctx, 1)
            local f2 = findFactory(ctx, 2)
            for _, nID in ipairs(Spring.GetTeamUnits(tID)) do
              if Spring.GetUnitDefID(nID) == ctx.unitDefMap.nano then
                local q = Spring.GetUnitCommands(nID, 1)
                local fCmd = q and q[1] and q[1].id
                if fCmd == CMD.WAIT then
                  Spring.GiveOrderToUnit(nID, CMD.WAIT, {}, {})
                  q = Spring.GetUnitCommands(nID, 1)
                  fCmd = q and q[1] and q[1].id
                end
                if (not q or #q == 0) and not Spring.GetUnitIsBuilding(nID) then
                  local nx, _, nz = Spring.GetUnitPosition(nID)
                  local guardTarget = f2 or f1
                  if guardTarget then
                    Spring.GiveOrderToUnit(nID, CMD.GUARD, {guardTarget}, {})
                  elseif nx and nz then
                    Spring.GiveOrderToUnit(nID, CMD.PATROL, {nx + 32, Spring.GetGroundHeight(nx + 32, nz), nz}, {})
                  end
                end
              end
            end
          end
          if ctx.baseConID and not Spring.ValidUnitID(ctx.baseConID) then
            ctx.baseConID = nil
          end
          local nonComCons = {}
          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
            if def and def.isBuilder and not def.isFactory and not def.canResurrect and not (def.customParams and def.customParams.iscommander) then
              local ux, _, uz = Spring.GetUnitPosition(uID)
              local dHome = ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2) or 1e12
              nonComCons[#nonComCons + 1] = {id = uID, d = dHome}
            end
          end
          table.sort(nonComCons, function(a, b) return a.d < b.d end)
          if #nonComCons >= 3 then
            local hasInBase = false
            if ctx.baseConID and Spring.ValidUnitID(ctx.baseConID) then
              local bx, _, bz = Spring.GetUnitPosition(ctx.baseConID)
              if bx and ((bx - ctx.homeX)^2 + (bz - ctx.homeZ)^2) <= 650^2 then
                hasInBase = true
              end
            end
            if not hasInBase then
              ctx.baseConID = nonComCons[1].id
            end
          end
          if ctx.baseConID and Spring.ValidUnitID(ctx.baseConID) then
            local bx, _, bz = Spring.GetUnitPosition(ctx.baseConID)
            if bx and ((bx - ctx.homeX)^2 + (bz - ctx.homeZ)^2) > 520^2 then
              local hy = Spring.GetGroundHeight(ctx.homeX, ctx.homeZ)
              Spring.GiveOrderToUnit(ctx.baseConID, CMD.MOVE, {ctx.homeX, hy, ctx.homeZ}, {})
            end
          end
          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
            if def and def.customParams and def.customParams.iscommander then
              local cx, _, cz = Spring.GetUnitPosition(uID)
              if cx and ((cx - ctx.homeX)^2 + (cz - ctx.homeZ)^2) > 550^2 then
                local hy = Spring.GetGroundHeight(ctx.homeX, ctx.homeZ)
                Spring.GiveOrderToUnit(uID, CMD.MOVE, {ctx.homeX, hy, ctx.homeZ}, {})
              end
              break
            end
          end
          ctx.stuckCount = ctx.stuckCount or {}
          ctx.fleeingUntil = ctx.fleeingUntil or {}
          ctx.unitDamagedFrame = ctx.unitDamagedFrame or {}
          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
            local isConOrRez = def and ((def.isBuilder and not def.isFactory) or def.canResurrect)
            if isConOrRez then
              local x, _, z = Spring.GetUnitPosition(uID)
              local q = Spring.GetUnitCommands(uID, 1)
              local isCom = def.customParams and def.customParams.iscommander
              local tookRecentDmg = ((frame - (ctx.unitDamagedFrame[uID] or -999)) <= 150)
              if x and not isCom and (isBuilderThreatened(ctx, x, z, def.canResurrect and 480 or 360) or tookRecentDmg) then
                ctx.fleeingUntil[uID] = frame + 150
                ctx.stuckCount[uID] = 0
                for idx, s in ipairs(metalSpots) do
                  if (s.x - x)^2 + (s.z - z)^2 < 700^2 then
                    ctx.pendingMexSpots[idx] = nil
                    ctx.blockedSpots[idx] = nil
                  end
                end
                local firstCmd = q and q[ 1 ] and q[ 1 ].id
                if firstCmd ~= CMD.MOVE then
                  local hy = Spring.GetGroundHeight(ctx.homeX, ctx.homeZ)
                  Spring.GiveOrderToUnit(uID, CMD.MOVE, {ctx.homeX, hy, ctx.homeZ}, {})
                end
              elseif x and not isCom and ctx.fleeingUntil[uID] and frame >= ctx.fleeingUntil[uID] then
                ctx.fleeingUntil[uID] = nil
                ctx.stuckCount[uID] = 0
                for idx, s in ipairs(metalSpots) do
                  if (s.x - x)^2 + (s.z - z)^2 < 700^2 then
                    ctx.pendingMexSpots[idx] = nil
                    ctx.blockedSpots[idx] = nil
                  end
                end
                local firstCmd = q and q[ 1 ] and q[ 1 ].id
                if firstCmd == CMD.MOVE then
                  Spring.GiveOrderToUnit(uID, CMD.STOP, {}, {})
                end
              elseif def.isBuilder and x and q and #q > 0 and not Spring.GetUnitIsBuilding(uID) then
                local prev = ctx.builderPos[uID]
                if prev and ((x - prev.x)^2 + (z - prev.z)^2 < 12^2) then
                  ctx.stuckCount[uID] = (ctx.stuckCount[uID] or 0) + 1
                  if ctx.stuckCount[uID] >= 2 then
                    Spring.GiveOrderToUnit(uID, CMD.STOP, {}, {})
                    ctx.stuckCount[uID] = 0
                  end
                else
                  ctx.stuckCount[uID] = 0
                end
                ctx.builderPos[uID] = {x = x, z = z}
              else
                ctx.builderPos[uID] = nil
                ctx.stuckCount[uID] = 0
              end
            end
          end

          local CMD_PRIORITY = 34571
          local mCur, mStor, mPull, mInc = Spring.GetTeamResources(tID, "metal")
          local eCur, eStor, ePull, eInc = Spring.GetTeamResources(tID, "energy")
          local mRatio, eRatio = mCur / math.max(mStor, 1), eCur / math.max(eStor, 1)
          local mStallOverflowE = (mRatio < 0.15 and mInc < mPull) and (eRatio > 0.65 and eInc > ePull)

          ctx.bpStartFrame = ctx.bpStartFrame or {}
          local slowBPs = {}
          local hasUnfinishedMex = false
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
                if tx then
                  slowBPs[#slowBPs + 1] = {id = uID, x = tx, z = tz, major = isMajor, pri = isMajor and 1 or 2}
                end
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
              local fCmd = q and q[ 1 ] and q[ 1 ].id
              local doingMex = (targetDef == ctx.unitDefMap.mex) or (fCmd == -ctx.unitDefMap.mex)
              local desiredPri = 1
              if mStallOverflowE and hasUnfinishedMex then
                desiredPri = doingMex and 2 or 0
              end
              Spring.GiveOrderToUnit(uID, CMD_PRIORITY, {desiredPri}, {})
            end
          end


          local f1 = findFactory(ctx, 1)
          local eStalling = (eRatio < 0.30) or (eCur < 120 and eInc < ePull)
          local anyMajorBP = (slowBPs[ 1 ] and slowBPs[ 1 ].major)

          if eStalling then
            local comBuildingE = false
            for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
              local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
              if def and def.isBuilder and not def.isFactory then
                local isCom = def.customParams and def.customParams.iscommander
                local q = Spring.GetUnitCommands(uID, 1)
                local fCmd = q and q[ 1 ] and q[ 1 ].id
                local bTgt = Spring.GetUnitIsBuilding(uID)
                local bDef = bTgt and UnitDefs[Spring.GetUnitDefID(bTgt) or -1]
                local weldingE = bDef and ((bDef.energyMake or 0) > 0 or (bDef.windGenerator or 0) > 0)
                local queuedE = (fCmd == -ctx.unitDefMap.wind or fCmd == -ctx.unitDefMap.solar or fCmd == -ctx.unitDefMap.fusion)
                if isCom and (weldingE or queuedE) then
                  comBuildingE = true
                elseif (fCmd == CMD.GUARD) or (isCom and not weldingE and not queuedE) then
                  Spring.GiveOrderToUnit(uID, CMD.STOP, {}, {})
                end
              end
            end
            if not comBuildingE then
              if (eInc or 0) >= 200.0 and ctx.unitDefMap.advsolar and findNonComBuilder(ctx, 4) then
                buildNearHome(ctx, ctx.unitDefMap.advsolar, false, 4, false)
              else
                buildNearHome(ctx, ((Game.windMax or 0) > 12 and ctx.unitDefMap.wind) or ctx.unitDefMap.solar, false, 2, true)
              end
            end
          else
            
            for _, bID in ipairs(Spring.GetTeamUnits(tID)) do
              local def = UnitDefs[Spring.GetUnitDefID(bID) or -1]
              local exiting = ctx.exitingFactoryUntil and (ctx.exitingFactoryUntil[bID] or 0) > frame
              if not exiting and def and def.isBuilder and not def.isFactory and not def.isBuilding and def.canMove and not def.canResurrect and not Spring.GetUnitIsBuilding(bID) then
                local isCom = def.customParams and def.customParams.iscommander
                local ux, _, uz = Spring.GetUnitPosition(bID)
                local q = Spring.GetUnitCommands(bID, 1)
                local fCmd = q and q[ 1 ] and q[ 1 ].id
                local fPar = q and q[ 1 ] and q[ 1 ].params and q[ 1 ].params[ 1 ]
                local headingToMex = (fCmd == -ctx.unitDefMap.mex)
                local bestBP, bestD = nil, 650^2
                local isBaseCon = (ctx.baseConID == bID)
                for _, bp in ipairs(slowBPs) do
                  local outOfLeash = ((bp.x - ctx.homeX)^2 + (bp.z - ctx.homeZ)^2) > (isBaseCon and 520^2 or 750^2)
                  if (bp.major or not headingToMex) and not ((isCom or isBaseCon) and not bp.major and outOfLeash) then
                    local d = (ux - bp.x)^2 + (uz - bp.z)^2
                    if d < bestD then bestD, bestBP = d, bp end
                  end
                end
                if bestBP and not (fCmd == CMD.REPAIR and fPar == bestBP.id) then
                  Spring.GiveOrderToUnit(bID, CMD.REPAIR, {bestBP.id}, {"alt"})
                end
              end
            end


            local comBuildingMex = false
            if frame >= 3600 and ctx.unitDefMap.mex then
              for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
                local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
                if def and def.customParams and def.customParams.iscommander then
                  local q = Spring.GetUnitCommands(uID, 2)
                  local hasMexCmd = false
                  for _, cmd in ipairs(q or {}) do
                    if cmd.id == -ctx.unitDefMap.mex then hasMexCmd = true break end
                  end
                  local bTgt = Spring.GetUnitIsBuilding(uID)
                  local weldingMex = bTgt and (Spring.GetUnitDefID(bTgt) == ctx.unitDefMap.mex)
                  if hasMexCmd or weldingMex then
                    comBuildingMex = true
                  else
                    local mx, my, mz, mIdx = findBestMexSpot(ctx, uID, false)
                    if mx then
                      ctx.pendingMexSpots[mIdx] = frame + 1350
                      Spring.GiveOrderToUnit(uID, -ctx.unitDefMap.mex, {mx, my, mz, 0}, {})
                      comBuildingMex = true
                    end
                  end
                  break
                end
              end
            end

            local f1Building = f1 and Spring.GetUnitIsBuilding(f1)
            local f1Def = f1Building and Spring.GetUnitDefID(f1Building)
            local isMakingCon = (eRatio >= 0.35) and (f1Def == ctx.unitDefMap.con1 or f1Def == ctx.unitDefMap.con2)
            if not comBuildingMex and f1 and (isMakingCon or (eRatio > 0.65 and eInc > ePull)) then
              for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
                local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
                if def and def.customParams and def.customParams.iscommander then
                  local q = Spring.GetUnitCommands(uID, 1)
                  local fCmd = q and q[ 1 ] and q[ 1 ].id
                  local fPar = q and q[ 1 ] and q[ 1 ].params and q[ 1 ].params[ 1 ]
                  local helpingBP = anyMajorBP and (fCmd == CMD.REPAIR)
                  if not helpingBP then
                    if isMakingCon and not Spring.GetUnitIsBuilding(uID) and not (fCmd == CMD.GUARD and fPar == f1) then
                      Spring.GiveOrderToUnit(uID, CMD.GUARD, {f1}, {"alt"})
                    elseif (not q or #q == 0) and not Spring.GetUnitIsBuilding(uID) then
                      Spring.GiveOrderToUnit(uID, CMD.GUARD, {f1}, {})
                    end
                  end
                end
              end
            end
          end
          if mInc > 12.0 and mInc > mPull + 4.0 and mRatio > 0.65 and eRatio > 0.50 and ctx.unitDefMap.nano and not findUnfinishedBlueprint(ctx, ctx.unitDefMap.nano) then
            local nanoCnt = 0
            for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
              if Spring.GetUnitDefID(uID) == ctx.unitDefMap.nano then
                nanoCnt = nanoCnt + 1
              end
            end
            local nearCon = findNonComBuilder(ctx, 3)
            if nanoCnt < 3 and nearCon then
              placeCompactNano(ctx, nearCon, {"shift"})
            end
          end
          for _, uID in ipairs(getCombatUnits(ctx)) do
            local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
            if def and not def.canFly then
              local ux, _, uz = Spring.GetUnitPosition(uID)
              local q = Spring.GetUnitCommands(uID, 1)
              local fCmd = q and q[ 1 ] and q[ 1 ].id
              local spd = def.speed or 0
              local wRng = def.maxWeaponRange or 260
              if ux and uz and spd >= 85 and fCmd ~= CMD.MOVE then
                local nearTurret, tx, tz, turretID, isEnemyCom = hasEnemyTurretNear(ctx, ux, uz, 540)
                local tooCloseToCom = isEnemyCom and tx and tz and (((ux - tx)^2 + (uz - tz)^2) <= 410^2)
                if nearTurret and tx and tz and (not isEnemyCom or tooCloseToCom) then
                  local squadRaiders = {}
                  for _, aID in ipairs(Spring.GetUnitsInCylinder(ux, uz, 460, tID)) do
                    local aDef = UnitDefs[Spring.GetUnitDefID(aID) or -1]
                    if aDef and not aDef.isBuilding and not aDef.isBuilder and not aDef.canFly and (aDef.speed or 0) >= 85 then
                      squadRaiders[#squadRaiders + 1] = aID
                    end
                  end
                  if not isEnemyCom and #squadRaiders >= 10 and turretID then
                    for _, rID in ipairs(squadRaiders) do
                      local rq = Spring.GetUnitCommands(rID, 1)
                      local rCmd = rq and rq[1] and rq[1].id
                      local rPar = rq and rq[1] and rq[1].params and rq[1].params[1]
                      if not (rCmd == CMD.ATTACK and rPar == turretID) then
                        Spring.GiveOrderToUnit(rID, CMD.ATTACK, {turretID}, {})
                      end
                    end
                  else
                    local awayX, awayZ = ux - tx, uz - tz
                    local aLen = math.max(math.sqrt(awayX*awayX + awayZ*awayZ), 1)
                    local sideSign = ((uID % 2 == 0) and 1 or -1)
                    local sideX, sideZ = (-awayZ / aLen) * sideSign, (awayX / aLen) * sideSign
                    local bx = math.max(80, math.min(mapX - 80, tx + (awayX / aLen) * 620 + sideX * 360))
                    local bz = math.max(80, math.min(mapZ - 80, tz + (awayZ / aLen) * 620 + sideZ * 360))
                    Spring.GiveOrderToUnit(uID, CMD.MOVE, {bx, Spring.GetGroundHeight(bx, bz), bz}, {"alt"})
                  end
                else
                  local rec = ctx.unitRole and ctx.unitRole[uID]
                  local activeRole = (rec and (rec.untilFrame or 0) > frame) and rec.role or nil
                  if activeRole ~= "defend" and activeRole ~= "cell_16" then
                    local visibleRaid = nil
                    for _, eID in ipairs(Spring.GetUnitsInCylinder(ux, uz, 950)) do
                      local eTeam = Spring.GetUnitTeam(eID)
                      if eTeam ~= tID and not Spring.AreTeamsAllied(tID, eTeam) then
                        local los = Spring.GetUnitLosState(eID, tID)
                        local eDef = UnitDefs[Spring.GetUnitDefID(eID) or -1]
                        if los and los.los and eDef and (eDef.isBuilding or eDef.isBuilder) and not eDef.isFactory then
                          local ex, _, ez = Spring.GetUnitPosition(eID)
                          if ex and ez and not hasEnemyTurretNear(ctx, ex, ez, 520) then
                            local pri = ((eDef.extractsMetal or 0) > 0 and 1) or (eDef.isBuilder and 2) or 3
                            local dSq = (ex - ux)^2 + (ez - uz)^2
                            if not visibleRaid or pri < visibleRaid.pri or (pri == visibleRaid.pri and dSq < visibleRaid.d) then
                              visibleRaid = {id = eID, pri = pri, d = dSq}
                            end
                          end
                        end
                      end
                    end
                    if visibleRaid then
                      local rPar = q and q[1] and q[1].params and q[1].params[1]
                      if not (fCmd == CMD.ATTACK and rPar == visibleRaid.id) then
                        Spring.GiveOrderToUnit(uID, CMD.ATTACK, {visibleRaid.id}, {})
                      end
                    elseif (not q or #q == 0) and Spring.GetUnitDefID(uID) == ctx.unitDefMap.raider then
                      if #metalSpots == 0 then scanMetalSpots() end
                      local raidSpots = {}
                      for _, s in ipairs(metalSpots) do
                        local gH = Spring.GetGroundHeight(s.x, s.z) or 0
                        local dHome = (s.x - ctx.homeX)^2 + (s.z - ctx.homeZ)^2
                        local dEnemy = (s.x - ctx.enemyX)^2 + (s.z - ctx.enemyZ)^2
                        if gH >= -18 and dEnemy <= dHome * 1.45 and not hasEnemyTurretNear(ctx, s.x, s.z, 540) then
                          local hasFriendlyMex = false
                          for _, fID in ipairs(Spring.GetUnitsInCylinder(s.x, s.z, 72, tID)) do
                            local fDef = UnitDefs[Spring.GetUnitDefID(fID) or -1]
                            if fDef and (fDef.extractsMetal or 0) > 0 then hasFriendlyMex = true break end
                          end
                          if not hasFriendlyMex then
                            raidSpots[#raidSpots + 1] = {x = s.x, z = s.z, d = (s.x - ux)^2 + (s.z - uz)^2}
                          end
                        end
                      end
                      if #raidSpots > 0 then
                        table.sort(raidSpots, function(a, b) return a.d < b.d end)
                        local s1 = raidSpots[math.random(1, math.min(#raidSpots, 4))]
                        local s2 = raidSpots[math.random(1, #raidSpots)]
                        local s3 = raidSpots[math.random(1, #raidSpots)]
                        Spring.GiveOrderToUnit(uID, CMD.FIGHT, {s1.x, Spring.GetGroundHeight(s1.x, s1.z), s1.z}, {})
                        Spring.GiveOrderToUnit(uID, CMD.FIGHT, {s2.x, Spring.GetGroundHeight(s2.x, s2.z), s2.z}, {"shift"})
                        Spring.GiveOrderToUnit(uID, CMD.FIGHT, {s3.x, Spring.GetGroundHeight(s3.x, s3.z), s3.z}, {"shift"})
                      end
                    end
                  end
                end
              elseif ux and uz and spd < 85 and wRng >= 260 then
                local rec = ctx.unitRole and ctx.unitRole[uID]
                local pushingEnemyBase = rec and rec.role == "cell_16" and (rec.untilFrame or 0) > frame
                if not pushingEnemyBase then
                local closeTx, closeTz, closeDSq = nil, nil, (wRng * 0.78)^2
                for _, eID in ipairs(Spring.GetUnitsInCylinder(ux, uz, wRng * 1.05)) do
                  local eTeam = Spring.GetUnitTeam(eID)
                  if eTeam ~= tID and not Spring.AreTeamsAllied(tID, eTeam) then
                    local los = Spring.GetUnitLosState(eID, tID)
                    if los and (los.los or los.radar) then
                      local eDef = UnitDefs[Spring.GetUnitDefID(eID) or -1]
                      local isThreat = eDef and ((eDef.isBuilding and eDef.weapons and #eDef.weapons > 0) or (not eDef.isBuilding and (eDef.maxWeaponRange or 0) > 0))
                      if isThreat then
                        local ex, _, ez = Spring.GetUnitPosition(eID)
                        if ex and ez then
                          local dSq = (ex - ux)^2 + (ez - uz)^2
                          if dSq < closeDSq then
                            closeDSq, closeTx, closeTz = dSq, ex, ez
                          end
                        end
                      end
                    end
                  end
                end
                if closeTx and closeTz then
                  local awayX, awayZ = ux - closeTx, uz - closeTz
                  local aLen = math.max(math.sqrt(awayX*awayX + awayZ*awayZ), 1)
                  local desiredDist = wRng * 0.94
                  local kx = math.max(80, math.min(mapX - 80, closeTx + (awayX / aLen) * desiredDist))
                  local kz = math.max(80, math.min(mapZ - 80, closeTz + (awayZ / aLen) * desiredDist))
                  Spring.GiveOrderToUnit(uID, CMD.MOVE, {kx, Spring.GetGroundHeight(kx, kz), kz}, {})
                  Spring.GiveOrderToUnit(uID, CMD.FIGHT, {closeTx, Spring.GetGroundHeight(closeTx, closeTz), closeTz}, {"shift"})
                end
                end
              end
            end
          end

          local idleFighters, idleBombers = {}, {}
          local stageX = ctx.homeX + (ctx.enemyX - ctx.homeX) * 0.18
          local stageZ = ctx.homeZ + (ctx.enemyZ - ctx.homeZ) * 0.18
          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local dID = Spring.GetUnitDefID(uID)
            local q = Spring.GetUnitCommands(uID, 1)
            local fCmd = q and q[1] and q[1].id
            local idleAir = (not q or #q == 0) or (fCmd == CMD.PATROL)
            if dID == ctx.unitDefMap.air_scout and (not q or #q == 0) then
              local wp1x, wp1z = ctx.enemyX, ctx.enemyZ
              local wp2x, wp2z = mapX - ctx.homeX, ctx.homeZ
              local wp3x, wp3z = ctx.homeX, mapZ - ctx.homeZ
              Spring.GiveOrderToUnit(uID, CMD.PATROL, {wp1x, Spring.GetGroundHeight(wp1x, wp1z), wp1z}, {})
              Spring.GiveOrderToUnit(uID, CMD.PATROL, {wp2x, Spring.GetGroundHeight(wp2x, wp2z), wp2z}, {"shift"})
              Spring.GiveOrderToUnit(uID, CMD.PATROL, {wp3x, Spring.GetGroundHeight(wp3x, wp3z), wp3z}, {"shift"})
            elseif dID == ctx.unitDefMap.air_fighter and idleAir then
              idleFighters[#idleFighters + 1] = uID
            elseif dID == ctx.unitDefMap.air_bomber and idleAir then
              idleBombers[#idleBombers + 1] = uID
            end
          end

          if (#idleFighters + #idleBombers) >= 4 or (#idleBombers >= 2 and #idleFighters >= 1) then
            local bestTarget, bestX, bestZ, bestPri = nil, nil, nil, 999
            for _, eID in ipairs(Spring.GetAllUnits()) do
              local eTeam = Spring.GetUnitTeam(eID)
              if eTeam ~= tID and not Spring.AreTeamsAllied(tID, eTeam) then
                local los = Spring.GetUnitLosState(eID, tID)
                if los and (los.los or los.radar) then
                  local eDef = UnitDefs[Spring.GetUnitDefID(eID) or -1]
                  local pri = (eDef and eDef.isFactory and 1)
                    or (eDef and eDef.isBuilding and (eDef.extractsMetal or 0) > 0 and 2)
                    or (eDef and eDef.isBuilding and 3) or 4
                  if pri < bestPri then
                    local ex, _, ez = Spring.GetUnitPosition(eID)
                    if ex and ez then
                      bestPri, bestTarget, bestX, bestZ = pri, eID, ex, ez
                    end
                  end
                end
              end
            end
            local strikeX, strikeZ = bestX or ctx.enemyX, bestZ or ctx.enemyZ
            for _, bID in ipairs(idleBombers) do
              if bestTarget then
                Spring.GiveOrderToUnit(bID, CMD.ATTACK, {bestTarget}, {})
              else
                Spring.GiveOrderToUnit(bID, CMD.FIGHT, {strikeX, Spring.GetGroundHeight(strikeX, strikeZ), strikeZ}, {})
              end
            end
            for _, fID in ipairs(idleFighters) do
              Spring.GiveOrderToUnit(fID, CMD.FIGHT, {strikeX, Spring.GetGroundHeight(strikeX, strikeZ), strikeZ}, {})
            end
          else
            for _, uID in ipairs(idleFighters) do
              local q = Spring.GetUnitCommands(uID, 1)
              if not q or #q == 0 then
                Spring.GiveOrderToUnit(uID, CMD.PATROL, {stageX, Spring.GetGroundHeight(stageX, stageZ), stageZ}, {})
              end
            end
            for _, uID in ipairs(idleBombers) do
              local q = Spring.GetUnitCommands(uID, 1)
              if not q or #q == 0 then
                Spring.GiveOrderToUnit(uID, CMD.PATROL, {stageX, Spring.GetGroundHeight(stageX, stageZ), stageZ}, {})
              end
            end
          end
          if ctx.unitDefMap.assist_bot then
            local t2ConID = nil
            for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
              if Spring.GetUnitDefID(uID) == ctx.unitDefMap.con2 then
                t2ConID = uID
                break
              end
            end
            local guardTgt = t2ConID or findFactory(ctx, 2) or findFactory(ctx, 1)
            if guardTgt then
              for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
                if Spring.GetUnitDefID(uID) == ctx.unitDefMap.assist_bot then
                  local q = Spring.GetUnitCommands(uID, 1)
                  local fCmd = q and q[1] and q[1].id
                  local fPar = q and q[1] and q[1].params and q[1].params[1]
                  if not (fCmd == CMD.GUARD and fPar == guardTgt) then
                    Spring.GiveOrderToUnit(uID, CMD.GUARD, {guardTgt}, {})
                  end
                end
              end
            end
          end

          ctx.idleConFrames = ctx.idleConFrames or {}
          local facTgt = findFactory(ctx, 2) or findFactory(ctx, 1)
          for _, uID in ipairs(Spring.GetTeamUnits(tID)) do
            local dID = Spring.GetUnitDefID(uID)
            local def = UnitDefs[dID or -1]
            if dID ~= ctx.unitDefMap.assist_bot and def and def.isBuilder and not def.isFactory and not def.canResurrect then
              local isCom = def.customParams and def.customParams.iscommander
              local q = Spring.GetUnitCommands(uID, 1)
              local fCmd = q and q[1] and q[1].id
              local isFieldCon = (not isCom) and (uID ~= ctx.baseConID)
              if isFieldCon and fCmd == CMD.GUARD then
                local mx, my, mz, mIdx = findBestMexSpot(ctx, uID, (def.techLevel or 1) >= 2)
                if mx then
                  local mDef = ((def.techLevel or 1) >= 2 and ctx.unitDefMap.t2_mex) or ctx.unitDefMap.mex
                  ctx.pendingMexSpots[mIdx] = frame + 1350
                  Spring.GiveOrderToUnit(uID, -mDef, {mx, my, mz, 0}, {})
                end
              elseif (not q or #q == 0) and not Spring.GetUnitIsBuilding(uID) then
                ctx.idleConFrames[uID] = (ctx.idleConFrames[uID] or 0) + 1
                if ctx.idleConFrames[uID] >= 2 then
                  if isFieldCon then
                    local isT2Con = ((def.techLevel or 1) >= 2)
                    if isT2Con and ctx.unitDefMap.t2_mex then
                      local t1Mexes = {}
                      for _, mID in ipairs(Spring.GetTeamUnits(tID)) do
                        if Spring.GetUnitDefID(mID) == ctx.unitDefMap.mex then
                          local mx, my, mz = Spring.GetUnitPosition(mID)
                          if mx and mz and not isMexSpotThreatened(ctx, mx, mz) then
                            t1Mexes[#t1Mexes + 1] = {x = mx, y = my, z = mz, used = false}
                          end
                        end
                      end
                      if #t1Mexes > 0 then
                        local curX, _, curZ = Spring.GetUnitPosition(uID)
                        curX, curZ = curX or ctx.homeX, curZ or ctx.homeZ
                        local queuedAny = false
                        for step = 1, #t1Mexes do
                          local bestJ, bestD = nil, math.huge
                          for j, m in ipairs(t1Mexes) do
                            if not m.used then
                              local d = (m.x - curX)^2 + (m.z - curZ)^2
                              if d < bestD then bestD, bestJ = d, j end
                            end
                          end
                          if not bestJ then break end
                          local pick = t1Mexes[bestJ]
                          pick.used = true
                          curX, curZ = pick.x, pick.z
                          Spring.GiveOrderToUnit(uID, -ctx.unitDefMap.t2_mex, {pick.x, pick.y, pick.z, 0}, queuedAny and {"shift"} or {})
                          queuedAny = true
                        end
                      end
                    else
                      local mx, my, mz, mIdx = findBestMexSpot(ctx, uID, isT2Con)
                      if mx then
                        local mDef = (isT2Con and ctx.unitDefMap.t2_mex) or ctx.unitDefMap.mex
                        ctx.pendingMexSpots[mIdx] = frame + 1350
                        Spring.GiveOrderToUnit(uID, -mDef, {mx, my, mz, 0}, {})
                      elseif slowBPs[1] then
                        Spring.GiveOrderToUnit(uID, CMD.REPAIR, {slowBPs[1].id}, {})
                      elseif facTgt then
                        Spring.GiveOrderToUnit(uID, CMD.GUARD, {facTgt}, {})
                      end
                    end
                  else
                    local didBaseTask = false
                    if uID == ctx.baseConID then
                      local mCur, mStor, mPull, mInc = Spring.GetTeamResources(tID, "metal")
                      local eCur, eStor, ePull, eInc = Spring.GetTeamResources(tID, "energy")
                      local mRatio, eRatio = mCur / math.max(mStor, 1), eCur / math.max(eStor, 1)
                      local f1, f2, fAir = findFactory(ctx, 1), findFactory(ctx, 2), findFactory(ctx, "air")
                      local baseAdvCnt = 0
                      if ctx.unitDefMap.advsolar then
                        for _, aID in ipairs(Spring.GetTeamUnits(tID)) do
                          if Spring.GetUnitDefID(aID) == ctx.unitDefMap.advsolar then baseAdvCnt = baseAdvCnt + 1 end
                        end
                      end
                      if f1 and not f2 and ctx.unitDefMap.lab2 and not hasQueuedBuilding(ctx, ctx.unitDefMap.lab2) and mInc >= 16.0 and (eInc or 0) >= 380.0 and #getCompletedNanos(ctx) > 0 then
                        didBaseTask = placeNearNano(ctx, ctx.unitDefMap.lab2, {})
                      elseif (eInc or 0) >= 160.0 and ctx.unitDefMap.advsolar and (baseAdvCnt < 4 or f2 or fAir) and (eRatio < 0.80 or (eInc or 0) < (ePull or 0) + 90) then
                        didBaseTask = buildNearHome(ctx, ctx.unitDefMap.advsolar, false, 4, false)
                      elseif mRatio > 0.50 and mInc > mPull + 3.0 and eRatio > 0.40 and ctx.unitDefMap.nano and not findUnfinishedBlueprint(ctx, ctx.unitDefMap.nano) then
                        local nanoCnt = #getCompletedNanos(ctx)
                        if nanoCnt < 4 then
                          didBaseTask = placeCompactNano(ctx, uID, {})
                        end
                      elseif f1 and eRatio > 0.70 and (eInc or 0) > (ePull or 0) + 35 and ctx.unitDefMap.converter then
                        didBaseTask = buildNearHome(ctx, ctx.unitDefMap.converter, false, 3, false)
                      end
                    end
                    if not didBaseTask then
                      local nearBP = nil
                      if slowBPs[1] and ((slowBPs[1].x - ctx.homeX)^2 + (slowBPs[1].z - ctx.homeZ)^2) <= 520^2 then
                        nearBP = slowBPs[1].id
                      end
                      local tgt = nearBP or facTgt
                      if tgt then
                        Spring.GiveOrderToUnit(uID, CMD.GUARD, {tgt}, {})
                      end
                    end
                  end
                  ctx.idleConFrames[uID] = 0
                end
              else
                ctx.idleConFrames[uID] = 0
              end
            end
          end

          local invX, invZ = findClosestEnemyNearHome(ctx, 800)
          if invX and invZ then
            for _, uID in ipairs(getCombatUnits(ctx)) do
              local def = UnitDefs[Spring.GetUnitDefID(uID) or -1]
              if def and not def.canFly then
                local ux, _, uz = Spring.GetUnitPosition(uID)
                if ux and ((ux - ctx.homeX)^2 + (uz - ctx.homeZ)^2) <= 1650^2 then
                  ctx.unitRole = ctx.unitRole or {}
                  ctx.unitRole[uID] = {role = "defend", untilFrame = frame + 300}
                  Spring.GiveOrderToUnit(uID, CMD.FIGHT, {invX, Spring.GetGroundHeight(invX, invZ), invZ}, {})
                end
              end
            end
          else
            for _, mID in ipairs(Spring.GetTeamUnits(tID)) do
              local mDef = UnitDefs[Spring.GetUnitDefID(mID) or -1]
              if mDef and (mDef.extractsMetal or 0) > 0 then
                local mx, _, mz = Spring.GetUnitPosition(mID)
                if mx and mz then
                  local threatX, threatZ = nil, nil
                  for _, eID in ipairs(Spring.GetUnitsInCylinder(mx, mz, 420)) do
                    local eTeam = Spring.GetUnitTeam(eID)
                    if eTeam ~= tID and not Spring.AreTeamsAllied(tID, eTeam) then
                      local los = Spring.GetUnitLosState(eID, tID)
                      if los and (los.los or los.radar) then
                        threatX, _, threatZ = Spring.GetUnitPosition(eID)
                        if threatX then break end
                      end
                    end
                  end
                  if threatX and threatZ then
                    local defenders = {}
                    for _, uID in ipairs(getCombatUnits(ctx)) do
                      local rec = ctx.unitRole and ctx.unitRole[uID]
                      local busyPush = rec and rec.role == "cell_16" and (rec.untilFrame or 0) > frame
                      local busyDef = rec and rec.role == "defend" and (rec.untilFrame or 0) > frame
                      if not busyPush and not busyDef then
                        local ux, _, uz = Spring.GetUnitPosition(uID)
                        if ux and ((ux - mx)^2 + (uz - mz)^2) <= 2400^2 then
                          defenders[#defenders + 1] = {id = uID, d = (ux - mx)^2 + (uz - mz)^2}
                        end
                      end
                    end
                    table.sort(defenders, function(a, b) return a.d < b.d end)
                    for i = 1, math.min(2, #defenders) do
                      local uID = defenders[i].id
                      ctx.unitRole = ctx.unitRole or {}
                      ctx.unitRole[uID] = {role = "defend", untilFrame = frame + 240}
                      Spring.GiveOrderToUnit(uID, CMD.FIGHT, {threatX, Spring.GetGroundHeight(threatX, threatZ), threatZ}, {})
                    end
                    if #defenders > 0 then break end
                  end
                end
              end
            end
          end

          orderRezAndReclaim(ctx, true)
          patrolEnemyExpansions(ctx)
        end
      end
    end
    if frame % 12 ~= 0 then return end
    if collectgarbage then collectgarbage("step", 100) end
    for tID, ctx in pairs(teams) do
      local ctx = teams[tID]
      if ctx and ctx.active then
        ctx.apmTokens = math.min(MAX_TOKENS, ctx.apmTokens + 1.0)
        if ctx.isLuaAI then
          local okPred, actNum, sizeTier = pcall(predictVanguardAction, ctx, frame)
          local ok, didWork = false, false
          if okPred and actNum and actNum > 0 and ctx.apmTokens >= 1.0 then
            ctx.apmTokens = ctx.apmTokens - 1.0
            ok, didWork = pcall(executeAction, ctx, actNum, sizeTier)
          end
          if frame % 60 == 0 then
            local mStr = table.concat(computeActionMask(ctx), "")
          end
        else
          if tID == 0 then Spring.Echo("RL_STATE:" .. buildStatePayload(ctx, frame))
          else Spring.Echo("RL_STATE_1:" .. buildStatePayload(ctx, frame)) end
        end
      end
    end
  end

  function gadget:RecvLuaMsg(msg, playerID)
    if not msg then return end
    local vTeamStr = msg:match("^VANGUARD_TEAM:(%d+)$")
    if vTeamStr then
      local vtID = tonumber(vTeamStr)
      local ctx = vtID and getTeamCtx(vtID)
      if ctx and not ctx.active then
        ctx.active = true
        ctx.isLuaAI = true
        resolveDefs(ctx)
        initTeamSpawn(ctx)
        Spring.Echo("[Vanguard] Activated AI on team " .. vtID)
      end
      return
    end
    local teamStr, actStr, tierStr = msg:match("^RL_ACT:(%d+):(%d+):(%d+)$")
    if not actStr then
      teamStr, actStr = msg:match("^RL_ACT:(%d+):(%d+)$")
      tierStr = "2"
    end
    if not actStr then
      actStr = msg:match("^RL_ACT:(%d+)$")
      teamStr, tierStr = "0", "2"
    end
    if actStr then
      local tID, actNum, sizeTier = tonumber(teamStr) or 0, tonumber(actStr) or 0, tonumber(tierStr) or 2
      local ctx = teams[tID]
      if ctx and ctx.active and actNum > 0 and ctx.apmTokens >= 1.0 then
        ctx.apmTokens = ctx.apmTokens - 1.0
        local ok, didWork = pcall(executeAction, ctx, actNum, sizeTier)
        if not ok or not didWork then ctx.wastedAct = 1 end
      end
    end
  end
else
  local lastActionSeq0, lastActionSeq1 = -1, -1
  function gadget:GameFrame(frame)
    if frame == 1 or frame == 15 then
      local gaiaID = Spring.GetGaiaTeamID and Spring.GetGaiaTeamID() or -1
      for _, tID in ipairs(Spring.GetTeamList()) do
        if tID ~= gaiaID then
          local luaAI = tostring(Spring.GetTeamLuaAI(tID) or ""):lower()
          local isRL = luaAI:find("vanguard_rl") ~= nil
          local isV = (not isRL) and (luaAI:find("vanguard") ~= nil)
          if not isRL and not isV and Spring.GetAIInfo then
            for _, val in ipairs({Spring.GetAIInfo(tID)}) do
              local s = tostring(val or ""):lower()
              if s:find("vanguard_rl") then isV = false break end
              if s:find("vanguard") then isV = true end
            end
          end
          if isV then
            Spring.SendLuaRulesMsg("VANGUARD_TEAM:" .. tID)
          end
        end
      end
    end
    if frame == 30 then
      if tostring(Game.modName or ""):find("BAR RL") then
        local hasVanguard = false
        for _, tID in ipairs({0, 1}) do
          local luaAI = tostring(Spring.GetTeamLuaAI(tID) or ""):lower()
          local ai2 = Spring.GetAIInfo and tostring(select(2, Spring.GetAIInfo(tID)) or ""):lower() or ""
          local ai4 = Spring.GetAIInfo and tostring(select(4, Spring.GetAIInfo(tID)) or ""):lower() or ""
          if luaAI:find("vanguard") or ai2:find("vanguard") or ai4:find("vanguard") then hasVanguard = true end
        end
        if not hasVanguard then
          if Spring.GetViewGeometry and select(1, Spring.GetViewGeometry()) <= 16 then
            Spring.SendCommands("cheat", "setminspeed 20", "setmaxspeed 20", "speed 20")
          else
            Spring.SendCommands("cheat", "setminspeed 0.3", "setmaxspeed 2")
          end
        end
      end
    end
    if frame % 3 ~= 0 then return end
    local rawAct0 = VFS.LoadFile("LuaUI/Config/rl_action.txt", VFS.RAW)
    if rawAct0 then
      local seq, cmd, tier = rawAct0:match("^(%d+):(%d+):(%d+)")
      if not cmd then seq, cmd = rawAct0:match("^(%d+):(%d+)") tier = "2" end
      seq = tonumber(seq)
      if seq and seq > lastActionSeq0 then
        lastActionSeq0 = seq
        if (tonumber(cmd) or 0) > 0 then Spring.SendLuaRulesMsg("RL_ACT:0:" .. tonumber(cmd) .. ":" .. (tonumber(tier) or 2)) end
      end
    end
    local rawAct1 = VFS.LoadFile("LuaUI/Config/rl_action_1.txt", VFS.RAW)
    if rawAct1 then
      local seq, cmd, tier = rawAct1:match("^(%d+):(%d+):(%d+)")
      if not cmd then seq, cmd = rawAct1:match("^(%d+):(%d+)") tier = "2" end
      seq = tonumber(seq)
      if seq and seq > lastActionSeq1 then
        lastActionSeq1 = seq
        if (tonumber(cmd) or 0) > 0 then Spring.SendLuaRulesMsg("RL_ACT:1:" .. tonumber(cmd) .. ":" .. (tonumber(tier) or 2)) end
      end
    end



  end
end
