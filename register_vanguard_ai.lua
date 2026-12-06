function widget:GetInfo()
  return {
    name      = "Register Vanguard AI",
    desc      = "Adds Vanguard (BAR-RL v5) to the Skirmish AI dropdown list",
    author    = "BAR-RL",
    date      = "2026",
    license   = "MIT",
    layer     = -100,
    enabled   = true,
  }
end

local registered = false

local function tryRegister()
  if registered then return true end
  local chobby = WG and WG.Chobby
  local cfg = chobby and chobby.Configuration
  local gc = cfg and cfg.gameConfig
  if not gc then return false end

  if gc.aiBlacklist then
    gc.aiBlacklist["Vanguard"] = nil
  end
  if gc.simpleAiOrder then
    gc.simpleAiOrder["Vanguard stable"] = 2
  end
  if gc.aiTooltip then
    gc.aiTooltip["Vanguard stable"] = "Human-paced ~150 EAPM Reinforcement Learning Bot (Armada & Cortex)."
  end
  if type(gc.GetAiSimpleName) == "function" then
    local origGet = gc.GetAiSimpleName
    gc.GetAiSimpleName = function(name, ...)
      if name == "Vanguard stable" or name == "Vanguard" then
        return "Vanguard (BAR-RL v5)"
      end
      return origGet(name, ...)
    end
  end

  registered = true
  Spring.Echo("[Vanguard] Registered Vanguard (BAR-RL v5) in Skirmish AI menu.")
  return true
end

function widget:Initialize()
  tryRegister()
end

function widget:Update()
  if not registered then
    tryRegister()
  end
end
