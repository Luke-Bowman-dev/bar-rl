-- Hook Spring.Reload so picking "Vanguard (BAR-RL v5)" in normal Skirmish loads bar_rl.sdd (mutator on Beyond All Reason $VERSION)
if Spring and type(Spring.Reload) == "function" and not Spring._vanguardReloadHooked then
	Spring._vanguardReloadHooked = true
	local origReload = Spring.Reload
	Spring.Reload = function(scriptTxt, ...)
		if type(scriptTxt) == "string" and scriptTxt:lower():find("shortname%s*=%s*vanguard") then
			if VFS and VFS.GetArchiveInfo and VFS.GetArchiveInfo("BAR RL Headless v0.1") then
				scriptTxt = scriptTxt:gsub("([Gg]ametype%s*=%s*)[^;]+;", "%1BAR RL Headless v0.1;", 1)
			end
		end
		return origReload(scriptTxt, ...)
	end
end

local subnameMap = {
	['BARb stable'] = "BARbarian AI",
	['Vanguard stable'] = "Vanguard (BAR-RL v5)",
	['NullAI 0.1'] = "Inactive AI",
	['ScavengersAI'] = "ScavengersDefense AI",
	['RaptorsAI'] = "RaptorsDefense AI",
	['SimpleAI'] = "SimpleAI",
	['SimpleDefenderAI'] = "SimpleDefenderAI",
	['SimpleConstructorAI'] = "SimpleConstructorAI",
}

local function GetAiSimpleName(name)
	return subnameMap[name]
end

local simpleAiOrder = {
	['BARb stable'] = 01,
	['Vanguard stable'] = 02,
	['STAI'] = 03,
	['SimpleAI'] = 11,
	['SimpleDefenderAI'] = 13,
	['SimpleConstructorAI'] = 14,
	['ScavengersAI'] = 31,
	['RaptorsAI'] = 41,
	['NullAI 0.1'] = 51,
}

local aiTooltip = {
	['Vanguard stable'] = "Human-paced ~150 EAPM Reinforcement Learning Bot (Armada & Cortex).",
	['SimpleAI'] = "A simple, easy playing beginner AI (Great for your first game!)",
	['SimpleDefenderAI'] = "An easy AI, mostly defends and doesnt attack much",
	['SimpleConstructorAI'] = "A simple, passive AI, that builds only constructing units and turrets",
	['ScavengersAI'] = "This is a PvE game mode, with an increasing difficulty waves of Scavenger AI controlled units attacking the players. Only add 1 per game.",
	['STAI'] = "A medium to hard difficulty, experimental, non cheating AI.",
	['NullAI 0.1'] = "A game-testing AI. Literally does nothing.",
	['BARb stable'] = "The recommended excellent performance, adjustable difficulty, non-cheating AI. Add as many as you wish!",
	['RaptorsAI'] = "This is a PvE game mode, where hordes of alien creatures attack the players. Only add 1 per game.",
}

return {
	GetAiSimpleName = GetAiSimpleName,
	simpleAiOrder = simpleAiOrder,
	aiTooltip = aiTooltip
}
