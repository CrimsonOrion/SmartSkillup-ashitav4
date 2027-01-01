--[[Copyright © 2022, RolandJ
All rights reserved. (BSD 3-Clause, see smartskillup.lua for the full license text.)
Ashita v4 port: Repeats the player's last synthesis with the game's /lastsynth, one result at a time, up to a limit.
The player does the first synth by hand; its outgoing packet tells us the recipe. Skillup rules are from bg-wiki's
Category:Craft page; packet layouts follow Ashita's libs/lin/packets.lua and the xitools addon.]]

local craft = {
	running = false,
	recipe = nil, -- {crystal, ingredients = {[item id] = count}, key, craft_id, cap}; from the last synth started
	done = 0,
	limit = 0,
}

local mm = AshitaCore:GetMemoryManager()
local CRAFTS = {'Woodworking', 'Smithing', 'Goldsmithing', 'Clothcraft', 'Leathercraft', 'Bonecraft', 'Alchemy', 'Cooking'}
local IMAGERY = 235 -- buff id of each craft's synthesis support: 235 + craft id (Leathercraft: 240)
local DELAY = 3 -- secs between being free again after a synth and starting the next
local START_TIMEOUT, START_TRIES = 6, 3 -- secs to wait for a /lastsynth to start, and how often to try
local RESULT_TIMEOUT = 60 -- secs to wait for a started synth's result
local FOOD_WAIT, FOOD_TRIES = 8, 3 -- secs to give a food to be eaten, and how often to try before crafting without it
local CLUSTER = 8 -- item id of each crystal's cluster: crystal id + 8 (Ice Crystal 4097, Ice Cluster 4105); only for ids 4096-4103
local CLUSTER_WAIT, CLUSTER_TRIES = 8, 3 -- secs to give a cluster to open, and how often to try before stopping
local AFTER_ITEM = 6 -- secs after eating or opening a cluster before the game allows a synth (2 was refused: "You must wait longer")
local MAX_REFUSALS = 3 -- stop after this many refused synths in a row
local MAX_BREAKS = 5 -- stop after this many breaks in a row
local MAX_DRY = 30 -- stop after this many synths in a row without a skillup
local SKILLUP_RANGE = 11 -- a recipe can still raise a skill up to this far above the recipe's cap

local state, state_at = 'idle', 0 -- idle > ready > sent > synth > ready...
local tries, breaks, dry, made, hq, broke, gained, waiting, food_at, food_tries, refusals, cluster_at, cluster_tries, item_at
local function set_state(s) state, state_at = s, util.now() end



-------------------------------------------------------------------------------------------------------------------
-- Recipe details
-------------------------------------------------------------------------------------------------------------------
-- The xitools addon ships a recipe list; use it, if installed, to learn a recipe's crafts and caps up front.
local recipe_list
local function recipe_skills(crystal, items)
	if recipe_list == nil then
		local ok, list = pcall(function() return loadfile(AshitaCore:GetInstallPath() .. '\\addons\\xitools\\data\\recipesBySkill.lua')() end)
		recipe_list = {}
		for _, recipes in pairs(ok and type(list) == 'table' and list or {}) do
			for _, r in ipairs(recipes) do
				local ids = {}
				for i, id in ipairs(r.ingredients) do ids[i] = id end
				table.sort(ids)
				recipe_list[r.crystal .. ':' .. table.concat(ids, ',')] = r.skills
			end
		end
	end
	if crystal >= 4238 and crystal <= 4245 then crystal = crystal - 142 end -- HQ crystals use the same recipes
	if crystal >= 6506 and crystal <= 6513 then crystal = crystal - 2410 end
	return recipe_list[crystal .. ':' .. table.concat(items, ',')]
end

local function item_name(id)
	local item = res.item(id)
	return item and item.en or ('item ' .. id)
end

function craft.skill_name()
	return craft.recipe and CRAFTS[craft.recipe.craft_id]
end

-- The main craft's current level and capped (at guild rank) flag
function craft.skill()
	if not craft.skill_name() then return nil end
	local skill = mm:GetPlayer():GetCraftSkill(craft.recipe.craft_id)
	return skill:GetSkill(), skill:IsCapped()
end

function craft.has_support()
	return craft.skill_name() ~= nil and buffactive[IMAGERY + craft.recipe.craft_id] == true
end



-------------------------------------------------------------------------------------------------------------------
-- Start/stop
-------------------------------------------------------------------------------------------------------------------
function craft.stop(reason, color)
	if not craft.running then return end
	craft.running = false
	set_state('idle')
	local gains = {}
	for id, amount in pairs(gained) do gains[#gains+1] = CRAFTS[id] .. ' +' .. string.format('%.1f', amount) end
	logger(color or chat_colors.yellow, '[CRAFT STOPPED] ' .. reason)
	logger(chat_colors.grey, '[CRAFT REPORT] ' .. craft.done .. ' synths: ' .. made .. ' made (' .. hq .. ' HQ), ' .. broke .. ' broken. Skill gained: ' .. (#gains > 0 and table.concat(gains, ', ') or 'none') .. '.')
end

-- What's in the inventory: {[item id] = count}
local function inventory()
	local inv, have = mm:GetInventory(), {}
	for slot = 1, inv:GetContainerCountMax(0) do
		local item = inv:GetContainerItem(0, slot)
		if item ~= nil and item.Id ~= 0 then have[item.Id] = (have[item.Id] or 0) + item.Count end
	end
	return have
end

-- The id of the cluster that gives this crystal, if there's one in the inventory
local function cluster_for(crystal, have)
	if crystal < 4096 or crystal > 4103 or (have[crystal + CLUSTER] or 0) < 1 then return nil end
	return crystal + CLUSTER
end

-- A reason to stop, or nil if another synth makes sense
local function stop_reason()
	local recipe = craft.recipe
	if craft.done >= craft.limit then return 'Reached your limit of ' .. craft.limit .. ' synths.', chat_colors.green end
	if breaks >= MAX_BREAKS then return breaks .. ' breaks in a row. This recipe may be too hard for you right now.' end
	if dry >= MAX_DRY then return 'No skillup in ' .. dry .. ' synths.' end

	local level, capped = craft.skill()
	if capped then return craft.skill_name() .. ' is capped for your guild rank. Take the rank-up test to go further.' end
	if level and recipe.cap and level > recipe.cap + SKILLUP_RANGE then
		return 'This recipe (cap ' .. recipe.cap .. ') can no longer raise ' .. craft.skill_name() .. ' (' .. level .. '). Pick a harder one.'
	end

	local inv, have = mm:GetInventory(), inventory()
	local missing = {}
	if (have[recipe.crystal] or 0) < 1 and not cluster_for(recipe.crystal, have) then missing[1] = item_name(recipe.crystal) end
	for id, count in pairs(recipe.ingredients) do
		if (have[id] or 0) < count + (id == recipe.crystal and 1 or 0) then missing[#missing+1] = item_name(id) end
	end
	if #missing > 0 then return 'Out of: ' .. table.concat(missing, ', ') .. '.' end
	if inv:GetContainerCount(0) >= inv:GetContainerCountMax(0) then return 'Your inventory is full.' end
end

function craft.start(limit)
	if craft.running then return logger(chat_colors.red, '[DENIED] Already crafting. Use "/sms craft stop" first.') end
	if active then return logger(chat_colors.red, '[DENIED] Stop your skillup session before crafting.') end
	if not craft.recipe then return logger(chat_colors.red, '[DENIED] Do one synth by hand first, so there is a recipe to repeat.') end
	craft.limit, craft.done = limit, 0
	tries, breaks, dry, made, hq, broke, gained, waiting = 0, 0, 0, 0, 0, 0, {}, nil
	food_at, food_tries, refusals, cluster_at, cluster_tries, item_at = 0, 0, 0, 0, 0, 0
	local reason = stop_reason()
	if reason then return logger(chat_colors.red, '[DENIED] ' .. reason) end
	craft.running = true
	set_state(state == 'synth' and 'synth' or 'ready') -- a hand-made synth may still be underway
	logger(chat_colors.green, '[CRAFT] Repeating your last synth up to ' .. limit .. ' times' .. (settings.craft_support and ', only with synthesis support' or '') .. '. Food is ' .. (modules.food.active and 'on' or 'off') .. '. "/sms craft stop" to end early.')
end



-------------------------------------------------------------------------------------------------------------------
-- Called every frame
-------------------------------------------------------------------------------------------------------------------
function craft.tick()
	if not craft.running then return end
	local elapsed = util.now() - state_at

	if state == 'ready' then
		-- WAIT UNTIL THE PLAYER IS FREE (the synth animation, menus, moving, zoning...)
		if me.status ~= 'Idle' or next(event_pauses) ~= nil then return set_state('ready') end
		if elapsed < DELAY then return end

		local reason, color = stop_reason()
		if reason then return craft.stop(reason, color) end

		-- WAIT FOR SYNTHESIS SUPPORT, IF REQUIRED
		if settings.craft_support and not craft.has_support() then
			if not waiting then
				waiting = true
				logger(chat_colors.yellow, '[CRAFT WAITING] No synthesis support for ' .. (craft.skill_name() or 'this craft') .. '. Get it from the guild and crafting continues by itself, or use "/sms craft support" to craft without it.')
			end
			return
		end
		waiting = nil

		-- OPEN A CLUSTER IF THE CRYSTALS RAN OUT
		local have = inventory()
		if (have[craft.recipe.crystal] or 0) < 1 then
			if cluster_tries > 0 and util.now() - cluster_at < CLUSTER_WAIT then return end -- still opening
			if cluster_tries >= CLUSTER_TRIES then return craft.stop('Could not open your cluster after ' .. cluster_tries .. ' tries.') end
			local cluster = item_name(cluster_for(craft.recipe.crystal, have))
			cluster_at, cluster_tries = util.now(), cluster_tries + 1
			logger(chat_colors.grey, '[CRAFT] Out of crystals. Opening your "' .. cluster .. '"...')
			return util.input('/item "' .. cluster .. '" <me>')
		elseif cluster_tries > 0 then -- just opened
			cluster_tries, item_at = 0, util.now()
		end
		if util.now() - item_at < AFTER_ITEM then return end

		-- EAT A MACARON IF THE FOOD MODULE IS ON
		if buffactive[statics.buffs.food] then
			if food_tries > 0 then -- just eaten
				food_tries, item_at = 0, util.now()
				return
			end
		elseif food_tries > 0 and util.now() - food_at < FOOD_WAIT then
			return -- still eating
		elseif food_tries < FOOD_TRIES and use_food('craft') then
			food_at, food_tries = util.now(), food_tries + 1
			return
		end

		tries = tries + 1
		set_state('sent')
		util.input('/lastsynth')

	elseif state == 'sent' and elapsed > START_TIMEOUT then
		if tries >= START_TRIES then return craft.stop('The synth would not start after ' .. tries .. ' tries.') end
		set_state('ready')

	elseif state == 'synth' and elapsed > RESULT_TIMEOUT then
		craft.stop('No result from the last synth, so stopping to be safe.')
	end
end



-------------------------------------------------------------------------------------------------------------------
-- Packets
-------------------------------------------------------------------------------------------------------------------
-- Outgoing 0x096: a synth started (by us or by hand)
function craft.on_start(crystal, items)
	table.sort(items)
	local key = crystal .. ':' .. table.concat(items, ',')
	if not craft.recipe or craft.recipe.key ~= key then
		if craft.running then craft.stop('You started a different synth.') end
		local recipe = {crystal = crystal, ingredients = {}, key = key}
		for _, id in ipairs(items) do recipe.ingredients[id] = (recipe.ingredients[id] or 0) + 1 end
		for id, cap in ipairs(recipe_skills(crystal, items) or {}) do -- the craft needing the most skill is the main one
			if cap > 0 and CRAFTS[id] and cap > (recipe.cap or 0) then recipe.craft_id, recipe.cap = id, cap end
		end
		craft.recipe = recipe
	end
	tries = 0
	set_state('synth')
end

-- Incoming 0x06F: the synth's result (0: made, 1-2: broken, anything else: refused or cancelled by the server)
function craft.on_result(result, quality, craft_id)
	if craft.recipe and not craft.recipe.craft_id and CRAFTS[craft_id] then craft.recipe.craft_id = craft_id end
	if not craft.running then return set_state('idle') end
	if result <= 2 then refusals = 0 end
	if result == 0 then
		craft.done, made, breaks, dry = craft.done + 1, made + 1, 0, dry + 1
		if quality > 0 then hq = hq + 1 end
	elseif result == 1 or result == 2 then
		craft.done, broke, breaks, dry = craft.done + 1, broke + 1, breaks + 1, dry + 1
	else
		refusals = refusals + 1 -- often just too soon after another action, so try again
		if refusals >= MAX_REFUSALS then return craft.stop('The game refused the synth ' .. refusals .. ' times in a row. See its messages above.') end
	end
	set_state('ready')
end

-- Incoming 0x029, message 38: a craft skill rose (arrives after the result)
function craft.on_skillup(craft_id, amount)
	if not craft.running or not CRAFTS[craft_id] then return end
	gained[craft_id] = (gained[craft_id] or 0) + amount
	dry = 0
end

return craft
