-- TradeSystemServer
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TextService = game:GetService("TextService")
local DataStoreService = game:GetService("DataStoreService")

local Events = ReplicatedStorage.Remotes.Events
local TradeChatMsg = Events:WaitForChild("TradeChatMsg")
local TradeSettingChanged = Events:WaitForChild("TradeSettingChanged")

local TradeRequest  = Events:WaitForChild("TradeRequest")
local TradeResponse = Events:WaitForChild("TradeResponse")
local TradeOffer    = Events:WaitForChild("TradeOffer")
local TradeConfirm  = Events:WaitForChild("TradeConfirm")
local TradeCancel   = Events:WaitForChild("TradeCancel")
local TradeUpdate   = Events:WaitForChild("TradeUpdate")

local Configuration = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Configuration"))

local activeTrades  = {}   
local pendingReqs   = {}   
local requestCooldowns = {}
local endTrade

-- ── 1 DAY TRADE LOCK DATEN ──────────────────────────────
local TradeTimeStore = DataStoreService:GetDataStore("TradeTimeStore_v2")
local playerJoinTimes = {}
local ONE_DAY = 900

local function loadPlayerJoinData(player)
	local success, joinTime = pcall(function()
		return TradeTimeStore:GetAsync(tostring(player.UserId))
	end)

	if success then
		if not joinTime then
			-- Erster Join jemals -> Zeitstempel speichern
			joinTime = os.time()
			pcall(function()
				TradeTimeStore:SetAsync(tostring(player.UserId), joinTime)
			end)
		end
		playerJoinTimes[player.UserId] = joinTime
	else
		-- Fallback, falls der DataStore zickt
		playerJoinTimes[player.UserId] = os.time()
	end
end

Players.PlayerAdded:Connect(loadPlayerJoinData)
for _, player in ipairs(Players:GetPlayers()) do
	task.spawn(loadPlayerJoinData, player)
end
-- ────────────────────────────────────────────────────────

-- ── TRADE SETTING SPEICHERN ─────────────────────────────
TradeSettingChanged.OnServerEvent:Connect(function(player, state)
	if state == "On" or state == "Friends" or state == "Off" then
		player:SetAttribute("TradeSetting", state)
	end
end)

local function getInventory(player)
	local inv = {}

	-- Blacklist: Namen von Items, die niemals getradet werden dürfen
	local blacklist = {
		["Bat"] = true,
		["Sign"] = true,
		["Invisibility"] = true
	}

	local function addToolsFromFolder(folder)
		if not folder then return end
		for _, tool in pairs(folder:GetChildren()) do
			if tool:IsA("Tool") and not blacklist[tool.Name] then
				local originalName = tool:GetAttribute("OriginalName") or tool.Name
				local mutation = tool:GetAttribute("Mutation") or "Normal"
				local rarity = tool:GetAttribute("Rarity") or "Common"
				local level = tool:GetAttribute("Level") or 1
				local itemId = tool:GetAttribute("ItemId")

				table.insert(inv, {
					Id = itemId,
					Name = originalName, 
					Rarity = rarity, 
					Level = level, 
					Mutation = mutation, 
					ToolInstance = tool
				})
			end
		end
	end

	addToolsFromFolder(player:FindFirstChild("Backpack"))
	addToolsFromFolder(player.Character)
	return inv
end

local function rebuildOffer(inv, offerTools)
	local validTools, ui = {}, {}
	for _, o in ipairs(offerTools) do
		for i, item in ipairs(inv) do
			if (item.Id and o.Id and item.Id == o.Id) or (not item.Id and item.ToolInstance == o.ToolInstance) then
				table.insert(ui, {index = i, item = {Name=item.Name, Rarity=item.Rarity, Level=item.Level, Mutation=item.Mutation}})
				table.insert(validTools, {index = i, ToolInstance = item.ToolInstance, Id = item.Id})
				break
			end
		end
	end
	return validTools, ui
end

local function sendUpdate(pA, pB, trade)
	local invA = getInventory(pA) or {}
	local invB = getInventory(pB) or {}

	local oldOfferCountA = #trade.offerA
	local oldOfferCountB = #trade.offerB

	trade.offerA, trade.offerUI_A = rebuildOffer(invA, trade.offerA)
	trade.offerB, trade.offerUI_B = rebuildOffer(invB, trade.offerB)

	if #trade.offerA < oldOfferCountA or #trade.offerB < oldOfferCountB then
		trade.confirmedA = false
		trade.confirmedB = false
		if trade.countdownTask then
			task.cancel(trade.countdownTask)
			trade.countdownTask = nil
			trade.countdown = nil
		end
	end

	local function cleanInv(inventory)
		local clean = {}
		for i, item in ipairs(inventory) do
			clean[i] = {Name = item.Name, Rarity = item.Rarity, Level = item.Level, Mutation = item.Mutation}
		end
		return clean
	end

	TradeUpdate:FireClient(pA, {
		action="UPDATE", partnerName=pB.Name, partnerId=pB.UserId,
		myInventory=cleanInv(invA),  theirInventory=cleanInv(invB),
		myOffer=trade.offerUI_A, theirOffer=trade.offerUI_B,
		myConfirmed=trade.confirmedA, theirConfirmed=trade.confirmedB,
		countdown=trade.countdown
	})
	TradeUpdate:FireClient(pB, {
		action="UPDATE", partnerName=pA.Name, partnerId=pA.UserId,
		myInventory=cleanInv(invB),  theirInventory=cleanInv(invA),
		myOffer=trade.offerUI_B, theirOffer=trade.offerUI_A,
		myConfirmed=trade.confirmedB, theirConfirmed=trade.confirmedA,
		countdown=trade.countdown
	})
end

local function cleanTradeConns(trade)
	if trade.connections then
		for _, c in ipairs(trade.connections) do
			if c.Connected then c:Disconnect() end
		end
		trade.connections = {}
	end
end

local function executeTrade(trade, pA, pB)
	-- NEU: Sicherheits-Check: Sind die Items noch da und gehören sie dem Spieler?
	local function verifyItems(player, offer)
		local bp = player:FindFirstChild("Backpack")
		local char = player.Character
		for _, e in pairs(offer) do
			if not e.ToolInstance or not e.ToolInstance.Parent then 
				return false 
			end
			-- Das Item MUSS sich im Backpack oder im Charakter (ausgerüstet) befinden
			if e.ToolInstance.Parent ~= bp and e.ToolInstance.Parent ~= char then
				return false
			end
		end
		return true
	end

	-- NEU: Wenn bei einem der Spieler die Items ungültig sind, sofort abbrechen!
	if not verifyItems(pA, trade.offerA) or not verifyItems(pB, trade.offerB) then
		endTrade(trade, "Trade failed: Items are invalid or missing.")
		return
	end

	cleanTradeConns(trade)
	activeTrades[trade.playerAId] = nil
	activeTrades[trade.playerBId] = nil

	local backpackA = pA:FindFirstChild("Backpack")
	local backpackB = pB:FindFirstChild("Backpack")

	if backpackA and backpackB then
		for _, e in pairs(trade.offerA) do
			if e.ToolInstance and e.ToolInstance.Parent then e.ToolInstance.Parent = backpackB end
		end
		for _, e in pairs(trade.offerB) do
			if e.ToolInstance and e.ToolInstance.Parent then e.ToolInstance.Parent = backpackA end
		end
		TradeUpdate:FireClient(pA,{action="COMPLETE"})
		TradeUpdate:FireClient(pB,{action="COMPLETE"})
	else
		TradeUpdate:FireClient(pA,{action="CANCEL",reason="Trade failed: Backpack missing."})
		TradeUpdate:FireClient(pB,{action="CANCEL",reason="Trade failed: Backpack missing."})
	end
end

endTrade = function(trade, reason)
	cleanTradeConns(trade)
	local pA = Players:GetPlayerByUserId(trade.playerAId)
	local pB = Players:GetPlayerByUserId(trade.playerBId)
	activeTrades[trade.playerAId] = nil
	activeTrades[trade.playerBId] = nil
	if trade.countdownTask then task.cancel(trade.countdownTask) end
	if pA then TradeUpdate:FireClient(pA, {action="CANCEL", reason=reason}) end
	if pB then TradeUpdate:FireClient(pB, {action="CANCEL", reason=reason}) end
end

local function monitorPlayerInventory(player, trade)
	local function onInventoryChanged(child)
		if not child:IsA("Tool") then return end
		task.delay(1.5, function()
			if not activeTrades[player.UserId] then return end

			-- GEÄNDERT: Wenn der Spieler stirbt, Trade SOFORT abbrechen (verhindert Duping)
			if not player.Character or not player.Character:FindFirstChild("Humanoid") or player.Character.Humanoid.Health <= 0 then
				endTrade(trade, "Trade cancelled: Player died.")
				return
			end

			local pA = Players:GetPlayerByUserId(trade.playerAId)
			local pB = Players:GetPlayerByUserId(trade.playerBId)
			if pA and pB then sendUpdate(pA, pB, trade) end
		end)
	end

	-- NEU: Hilfsfunktion, um die Events an den Charakter und den Tod zu binden
	local function setupCharacter(char)
		table.insert(trade.connections, char.ChildRemoved:Connect(onInventoryChanged))
		table.insert(trade.connections, char.ChildAdded:Connect(onInventoryChanged))

		-- NEU: Event Listener für den Tod des Spielers
		local humanoid = char:WaitForChild("Humanoid", 5)
		if humanoid then
			table.insert(trade.connections, humanoid.Died:Connect(function()
				if activeTrades[player.UserId] then
					endTrade(trade, "Trade cancelled: Player died.")
				end
			end))
		end
	end

	local bp = player:FindFirstChild("Backpack")
	if bp then 
		table.insert(trade.connections, bp.ChildRemoved:Connect(onInventoryChanged))
		table.insert(trade.connections, bp.ChildAdded:Connect(onInventoryChanged))
	end

	if player.Character then 
		setupCharacter(player.Character) -- GEÄNDERT: Nutzt nun die neue Hilfsfunktion
	end

	table.insert(trade.connections, player.CharacterAdded:Connect(function(char)
		-- NEU: Wenn der Charakter während des Trades neu geladen wird, Trade abbrechen
		if activeTrades[player.UserId] then
			endTrade(trade, "Trade cancelled: Character reset.")
			return
		end

		setupCharacter(char) -- GEÄNDERT: Nutzt nun die neue Hilfsfunktion

		task.delay(1.5, function()
			if not activeTrades[player.UserId] then return end
			local pA = Players:GetPlayerByUserId(trade.playerAId)
			local pB = Players:GetPlayerByUserId(trade.playerBId)
			if pA and pB then sendUpdate(pA, pB, trade) end
		end)
	end))
end

-- ── CHAT EVENT ──────────────────────────────────────────
TradeChatMsg.OnServerEvent:Connect(function(player, message)
	if type(message) ~= "string" or message:gsub("%s+", "") == "" then return end
	message = string.sub(message :: string, 1, 150) 

	local trade = activeTrades[player.UserId]
	if not trade then return end

	local pA = Players:GetPlayerByUserId(trade.playerAId)
	local pB = Players:GetPlayerByUserId(trade.playerBId)

	if pA and pB then
		local filteredMessage = message
		local success, err = pcall(function()
			local filterResult = TextService:FilterStringAsync(message, player.UserId)
			filteredMessage = filterResult:GetNonChatStringForBroadcastAsync()
		end)

		if not success then filteredMessage = "###" end

		local msgData = {
			action = "CHAT_MSG",
			senderId = player.UserId,
			message = filteredMessage
		}

		TradeUpdate:FireClient(pA, msgData)
		TradeUpdate:FireClient(pB, msgData)
	end
end)

TradeRequest.OnServerEvent:Connect(function(sender, target)
	if not target or not target:IsA("Player") or target == sender then return end
	if activeTrades[sender.UserId] then return end

	-- ── 1 DAY PLAYTIME CHECK ──
	local now = os.time()
	local senderJoin = playerJoinTimes[sender.UserId] or now
	local targetJoin = playerJoinTimes[target.UserId] or now

	if (now - senderJoin) < ONE_DAY then
		local timeLeft = ONE_DAY - (now - senderJoin)
		-- Wir runden auf (math.ceil), damit bei 30 Sekunden nicht "0m" steht
		local totalMinutes = math.ceil(timeLeft / 60)
		TradeUpdate:FireClient(sender, {action = "ERROR", reason = string.format("You must wait %dm before you can trade!", totalMinutes)})
		return
	end

	if (now - targetJoin) < ONE_DAY then
		TradeUpdate:FireClient(sender, {action = "ERROR", reason = "@" .. target.Name .. " hasn't played long enough to unlock trading."})
		return
	end
	-- ──────────────────────────

	-- ── PRIVACY CHECK ──
	local targetSetting = target:GetAttribute("TradeSetting") or "On"

	if targetSetting == "Off" then
		TradeUpdate:FireClient(sender, {action = "ERROR", reason = "@" .. target.Name .. " has trade requests disabled."})
		return
	elseif targetSetting == "Friends" then
		local success, isFriend = pcall(function()
			return sender:IsFriendsWithAsync(target.UserId)
		end)

		if success and not isFriend then
			TradeUpdate:FireClient(sender, {action = "ERROR", reason = "@" .. target.Name .. " only accepts trades from friends."})
			return
		elseif not success then
			TradeUpdate:FireClient(sender, {action = "ERROR", reason = "Friendship status could not be verified."})
			return
		end
	end
	-- ───────────────────

	if activeTrades[target.UserId] or pendingReqs[target.UserId] then
		TradeUpdate:FireClient(sender, {
			action = "ERROR", 
			reason = "@" .. target.Name .. " is already in a trade."
		})
		return
	end

	local lastReq = requestCooldowns[sender.UserId] or 0
	local elapsed = now - lastReq

	if elapsed < 10 then
		local remaining = 10 - elapsed
		TradeUpdate:FireClient(sender, {
			action = "ERROR", 
			reason = "You already have a pending trade request (" .. remaining .. "s left)"
		})
		return
	end

	requestCooldowns[sender.UserId] = now

	pendingReqs[target.UserId] = sender.UserId
	TradeUpdate:FireClient(target,{action="INCOMING_REQUEST",senderName=sender.Name,senderId=sender.UserId})
	TradeUpdate:FireClient(sender,{action="REQUEST_SENT",targetName=target.Name})

	task.delay(30, function()
		if pendingReqs[target.UserId]==sender.UserId then
			pendingReqs[target.UserId]=nil
			TradeUpdate:FireClient(sender,{action="REQUEST_EXPIRED"})
			if target and target.Parent then TradeUpdate:FireClient(target,{action="REQUEST_EXPIRED"}) end
		end
	end)
end)

TradeResponse.OnServerEvent:Connect(function(target, accepted, senderId)
	if pendingReqs[target.UserId]~=senderId then return end
	pendingReqs[target.UserId]=nil
	local sender = Players:GetPlayerByUserId(senderId)
	if not sender then return end
	if not accepted then
		TradeUpdate:FireClient(sender,{action="REQUEST_DECLINED",targetName=target.Name})
		return
	end

	local trade = {
		playerAId=sender.UserId, playerBId=target.UserId,
		offerA={}, offerB={}, offerUI_A={}, offerUI_B={},
		confirmedA=false, confirmedB=false, countdown=nil, countdownTask=nil,
		connections={} 
	}
	activeTrades[sender.UserId] = trade
	activeTrades[target.UserId] = trade

	monitorPlayerInventory(sender, trade)
	monitorPlayerInventory(target, trade)

	sendUpdate(sender, target, trade)
end)

TradeOffer.OnServerEvent:Connect(function(player, indices)
	local trade = activeTrades[player.UserId]
	if not trade then return end
	if type(indices)~="table" or #indices>5 then return end
	local inv = getInventory(player)
	if not inv then return end

	if trade.countdownTask then
		task.cancel(trade.countdownTask)
		trade.countdownTask = nil
		trade.countdown = nil
	end

	local offerTools, offerUI = {}, {}
	for _, idx in pairs(indices) do
		if type(idx)=="number" and inv[idx] then
			table.insert(offerUI, {index=idx, item={Name = inv[idx].Name, Rarity = inv[idx].Rarity, Level = inv[idx].Level, Mutation = inv[idx].Mutation}})
			table.insert(offerTools, {index=idx, ToolInstance = inv[idx].ToolInstance, Id = inv[idx].Id})
		end
	end

	local pA = Players:GetPlayerByUserId(trade.playerAId)
	local pB = Players:GetPlayerByUserId(trade.playerBId)
	if not pA or not pB then return end

	trade.confirmedA = false
	trade.confirmedB = false
	if player.UserId==trade.playerAId then 
		trade.offerA = offerTools; trade.offerUI_A = offerUI
	else 
		trade.offerB = offerTools; trade.offerUI_B = offerUI
	end
	sendUpdate(pA, pB, trade)
end)

TradeConfirm.OnServerEvent:Connect(function(player, state)
	local trade = activeTrades[player.UserId]
	if not trade then return end
	local pA = Players:GetPlayerByUserId(trade.playerAId)
	local pB = Players:GetPlayerByUserId(trade.playerBId)
	if not pA or not pB then return end

	if player.UserId==trade.playerAId then trade.confirmedA=state else trade.confirmedB=state end

	if trade.confirmedA and trade.confirmedB then
		trade.countdown = 3
		sendUpdate(pA, pB, trade)

		trade.countdownTask = task.spawn(function()
			for i=2, 0, -1 do
				task.wait(1)
				if not activeTrades[player.UserId] or not trade.confirmedA or not trade.confirmedB then return end
				trade.countdown = i
				sendUpdate(pA, pB, trade)
			end
			executeTrade(trade, pA, pB)
		end)
	else
		if trade.countdownTask then
			task.cancel(trade.countdownTask)
			trade.countdownTask = nil
			trade.countdown = nil
		end
		sendUpdate(pA, pB, trade)
	end
end)

TradeCancel.OnServerEvent:Connect(function(player)
	local trade = activeTrades[player.UserId]
	if trade then endTrade(trade, "Trade was cancelled.") end
end)

Players.PlayerRemoving:Connect(function(player)
	local trade = activeTrades[player.UserId]
	if trade then endTrade(trade, player.Name.." left the game.") end

	-- Cleanup
	pendingReqs[player.UserId] = nil
	requestCooldowns[player.UserId] = nil 
	playerJoinTimes[player.UserId] = nil

	for uid, sid in pairs(pendingReqs) do
		if sid==player.UserId then pendingReqs[uid]=nil end
	end
end)

print("[TradeSystem] Server loaded ✓")
