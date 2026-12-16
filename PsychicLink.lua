-- ------------------------------------------------------------
-- Psychic Link: priests running AutoPIExtended in the same group share state
-- over hidden addon messages so no two of them are given the same PI target.
--
-- One client is the coordinator: newest addon version first (it carries the
-- newest Bloodmallet lists), then highest random roll. It ranks the group, hands
-- each automatic priest a different target, and is the only one that announces.
-- A manual priest (preferred player or manual spec order) keeps their own pick;
-- the coordinator reserves it and labels it "(manual)" in the announcement.
--
-- Blizzard blocks addon messages during encounters, M+ runs and PvP matches, so
-- everyone holds their last assignment then and re-syncs once that lifts.
--
-- Messages (players are GUIDs without the "Player-" prefix):
--   Q;version;roll;mode;target   my state, and please send me yours
--   H;version;roll;mode;target   my state
--   A;priest=target;...          coordinator's assignments (empty = none left)
--   B                            I turned Psychic Link off
-- mode: A = automatic, M = manual, N = doesn't know Power Infusion
-- ------------------------------------------------------------

local PREFIX = "APIE"
local PAIRS_PER_MESSAGE = 7 -- keeps an assignment message under the 255 limit
local CHAT_LIMIT = 240      -- chat messages are capped at 255

-- Enum.SendAddonMessageResult values we react to
local SENT, LOCKDOWN = 0, 11
local RETRY = { [3] = true, [8] = true, [9] = true } -- throttled / general error

local function pack(guid) return ((guid or ""):gsub("^Player%-", "")) end
local function unpackGuid(s) return s ~= "" and "Player-" .. s or "" end

-- True if priest a outranks priest b as coordinator. Every client evaluates this
-- on the same data, so they all agree without negotiating.
local function outranks(a, b)
	local nextA, nextB = a.version:gmatch("%d+"), b.version:gmatch("%d+")
	while true do
		local x, y = nextA(), nextB()
		if not x and not y then break end
		x, y = tonumber(x) or 0, tonumber(y) or 0
		if x ~= y then return x > y end
	end
	if a.roll ~= b.roll then return a.roll > b.roll end
	return a.guid > b.guid
end

function AutoPIExtended:_LinkReset()
	self.link = {
		me = {
			guid = UnitGUID("player"),
			version = C_AddOns.GetAddOnMetadata("AutoPIExtended", "Version") or "0",
			roll = math.random(1, 1000000),
			mode = "A",
			target = "",
		},
		peers = {},    -- [guid] = same fields as me
		assigned = {}, -- [priest guid] = target guid, "" = no target left
	}
end

function AutoPIExtended:_LinkInit()
	self:_LinkReset()
	C_ChatInfo.RegisterAddonMessagePrefix(PREFIX)
	self:RegisterEvent("CHAT_MSG_ADDON")
	self:RegisterEvent("ADDON_RESTRICTION_STATE_CHANGED")
end

-- Linked = enabled and at least one other priest is sharing state with us.
function AutoPIExtended:_IsLinked()
	return self.db.psychic_link and next(self.link.peers) ~= nil
end

function AutoPIExtended:_LinkCoordinator()
	local best = self.link.me
	for _, peer in pairs(self.link.peers) do
		if outranks(peer, best) then best = peer end
	end
	return best
end

function AutoPIExtended:_IsCoordinator()
	return self:_LinkCoordinator() == self.link.me
end

-- Returns unit, name for a group member (or the player).
function AutoPIExtended:_UnitForGuid(guid)
	if guid == self.link.me.guid then return "player", UnitName("player") end
	for unit in self._unit_iter() do
		if UnitExists(unit) and UnitGUID(unit) == guid then
			return unit, (UnitName(unit))
		end
	end
end

-- Every linked priest including us, in a stable order.
function AutoPIExtended:_LinkPriests()
	local priests = { self.link.me }
	for _, peer in pairs(self.link.peers) do priests[#priests + 1] = peer end
	table.sort(priests, function(a, b) return a.guid < b.guid end)
	return priests
end

-- Returns unit, name of a linked priest's current target; nil if they have none.
function AutoPIExtended:_LinkTarget(priest)
	if priest.mode == "M" then return self:_UnitForGuid(priest.target) end
	if priest.mode == "A" then return self:_UnitForGuid(self.link.assigned[priest.guid]) end
end

-- ------------------------------------------------------------
-- Assignment
-- ------------------------------------------------------------

-- Give each automatic priest the best target nobody else has. Manual picks are
-- reserved first. Priests go in GUID order so results don't shuffle between runs.
function AutoPIExtended:_LinkAssign(scores)
	local taken, auto, assigned = {}, {}, {}
	local function add(priest)
		if priest.mode == "M" then
			taken[priest.target] = true
		elseif priest.mode == "A" then
			auto[#auto + 1] = priest.guid
		end
	end
	add(self.link.me)
	for _, peer in pairs(self.link.peers) do add(peer) end
	table.sort(auto)

	local i = 1
	for _, guid in ipairs(auto) do
		while scores[i] and taken[scores[i].guid] do i = i + 1 end
		assigned[guid] = scores[i] and scores[i].guid or ""
		i = i + 1
	end
	return assigned
end

-- Called by rewriteMacro with this client's own pick; returns the name to use.
function AutoPIExtended:_LinkApply(name)
	local link, me = self.link, self.link.me
	local conf = self._piConfidence
	local manual = name and (conf == "preferred"
		or (not self.db.use_bloodmallet_spec_ids and conf ~= "auto-fallback"))

	local mode, target = "A", ""
	if not C_SpellBook.IsSpellKnown(10060) then
		mode = "N"
	elseif manual then
		for unit in self._unit_iter() do
			if UnitExists(unit) and UnitName(unit) == name then
				mode, target = "M", UnitGUID(unit)
				break
			end
		end
	end
	if mode ~= me.mode or target ~= me.target then
		me.mode, me.target = mode, target
		self:_LinkSchedule()
	end

	if not self:_IsLinked() then return name end

	-- While messages are blocked nobody else would hear about a reshuffle, so
	-- changing our own target could collide with theirs: hold what we have.
	local hold = next(link.assigned) and C_ChatInfo.InChatMessagingLockdown()
	if hold then
		link.blocked = true
	elseif self:_IsCoordinator() then
		-- Always the Bloodmallet list: the coordinator's own manual order is theirs
		-- alone. Keep the last assignments while nobody has been inspected yet.
		local scores = self:_ScoreList((self:_ActiveBloodmalletList()))
		if scores[1] then
			link.assigned = self:_LinkAssign(scores)
			self:_LinkSchedule()
			if self:_AnnounceInfo() ~= self._lastAnnouncedTarget and not self._announceTimer then
				self:_ScheduleAnnounce()
			end
		end
	end

	local mine = mode == "A" and link.assigned[me.guid]
	if not mine then return name end
	local unit, assignedName = self:_UnitForGuid(mine)
	if mine ~= "" and not unit then return name end -- target left; new one is coming
	self._piConfidence, self._piDelta, self._piRunnerUp = "link", nil, nil
	return assignedName
end

-- Announcement for the whole group: returns a key that changes when the content
-- does, and the chat lines.
function AutoPIExtended:_LinkAnnounceInfo()
	local parts = {}
	for _, priest in ipairs(self:_LinkPriests()) do
		local _, priestName = self:_UnitForGuid(priest.guid)
		local _, targetName = self:_LinkTarget(priest)
		if priestName and targetName then
			parts[#parts + 1] = priestName .. " → " .. targetName .. (priest.mode == "M" and " (manual)" or "")
		end
	end
	if not parts[1] then return nil end

	local lines = {}
	for _, part in ipairs(parts) do
		local line = lines[#lines]
		if line and #line + #part + 2 <= CHAT_LIMIT then
			lines[#lines] = line .. ", " .. part
		else
			lines[#lines + 1] = "AutoPI Extended: " .. part
		end
	end
	return table.concat(parts, ", "), lines
end

-- ------------------------------------------------------------
-- Messaging
-- ------------------------------------------------------------

-- Batch outgoing state: at most one flush every second or two, jittered so a full
-- raid doesn't answer a Q in the same instant.
function AutoPIExtended:_LinkSchedule()
	if self._linkTimer then return end
	self._linkTimer = C_Timer.NewTimer(1 + math.random(), function()
		self._linkTimer = nil
		self:_LinkFlush()
	end)
end

-- Ask everyone for their state and resend ours.
function AutoPIExtended:_LinkSync()
	self.link.ask = true
	self:_LinkSchedule()
end

-- Returns true if sent. Retries throttled sends; waits out a lockdown.
function AutoPIExtended:_LinkSend(msg, channel)
	local result = select(-1, C_ChatInfo.SendAddonMessage(PREFIX, msg, channel))
	if RETRY[result] then
		self:_LinkSchedule()
	elseif result == LOCKDOWN then
		self.link.blocked = true
	end
	return result == SENT
end

function AutoPIExtended:_LinkFlush()
	local link, me = self.link, self.link.me
	local channel = self:_GroupChannel()
	if not self.db.psychic_link or not channel then return end
	if C_ChatInfo.InChatMessagingLockdown() then
		link.blocked = true -- re-sync in ADDON_RESTRICTION_STATE_CHANGED
		return
	end

	local state = (";%s;%d;%s;%s"):format(me.version, me.roll, me.mode, pack(me.target))
	if link.ask or link.sentState ~= state then
		if not self:_LinkSend((link.ask and "Q" or "H") .. state, channel) then return end
		link.ask, link.sentState = nil, state
	end

	if not self:_IsLinked() or not self:_IsCoordinator() then return end
	local pairs_ = {}
	for priest, target in pairs(link.assigned) do
		pairs_[#pairs_ + 1] = pack(priest) .. "=" .. pack(target)
	end
	table.sort(pairs_)
	local all = table.concat(pairs_, ";")
	if all == "" or all == link.sentAssigned then return end
	for i = 1, #pairs_, PAIRS_PER_MESSAGE do
		local last = math.min(i + PAIRS_PER_MESSAGE - 1, #pairs_)
		if not self:_LinkSend("A;" .. table.concat(pairs_, ";", i, last), channel) then return end
	end
	link.sentAssigned = all
end

function AutoPIExtended:CHAT_MSG_ADDON(_, prefix, text, _, sender)
	if not self.db.psychic_link then return end
	if issecretvalue(prefix) or issecretvalue(text) or issecretvalue(sender) then return end
	if prefix ~= PREFIX then return end
	local link = self.link
	-- Group members resolve as units by name; this also drops anyone not in the group.
	local guid = UnitGUID(Ambiguate(sender, "none"))
	if not guid or guid == link.me.guid then return end

	local kind = text:sub(1, 1)
	if kind == "Q" or kind == "H" then
		local version, roll, mode, target = text:match("^%a;([%d%.]+);(%d+);([AMN]);([^;]*)$")
		if not version then return end
		local old = link.peers[guid]
		local peer = { guid = guid, version = version, roll = tonumber(roll), mode = mode, target = unpackGuid(target) }
		link.peers[guid] = peer
		if kind == "Q" or not old then
			-- They may not know us or the assignments yet
			link.sentState, link.sentAssigned = nil, nil
			self:_LinkSchedule()
		end
		if old and old.version == version and old.roll == peer.roll
			and old.mode == mode and old.target == peer.target then
			return
		end
	elseif kind == "A" then
		if self:_LinkCoordinator().guid ~= guid then return end
		for priest, target in text:gmatch(";([^;=]+)=([^;]*)") do
			link.assigned[unpackGuid(priest)] = unpackGuid(target)
		end
	elseif kind == "B" then
		link.peers[guid] = nil
	else
		return -- newer message type we don't know
	end
	self:rewriteMacro()
end

function AutoPIExtended:ADDON_RESTRICTION_STATE_CHANGED()
	if self.link.blocked and not C_ChatInfo.InChatMessagingLockdown() then
		self.link.blocked = nil
		self:_LinkSync()
		-- An announcement may have been held back too
		self:_ScheduleAnnounce()
	end
end

-- Roster changed: forget priests who left or went offline, and introduce
-- ourselves when the group (channel) is new.
function AutoPIExtended:_LinkRoster()
	local channel = self:_GroupChannel()
	if not channel then
		self:_LinkReset() -- also re-rolls for the next group
		return
	end
	local here = {}
	for unit in self._unit_iter() do
		if UnitExists(unit) and UnitIsConnected(unit) then here[UnitGUID(unit)] = true end
	end
	for guid in pairs(self.link.peers) do
		if not here[guid] then self.link.peers[guid] = nil end
	end
	if channel ~= self.link.channel then
		self.link.channel = channel
		self:_LinkSync()
	end
end

-- Settings checkbox
function AutoPIExtended:_LinkToggled(enabled)
	if enabled then
		self:_LinkSync()
	else
		local channel = self:_GroupChannel()
		if channel and not C_ChatInfo.InChatMessagingLockdown() then
			C_ChatInfo.SendAddonMessage(PREFIX, "B", channel)
		end
		self:_LinkReset()
	end
	self:rewriteMacro()
end

-- One-line status for the HUD, nil when not linked.
function AutoPIExtended:_LinkStatus()
	if not self:_IsLinked() then return nil end
	local boss = self:_LinkCoordinator()
	local _, name = self:_UnitForGuid(boss.guid)
	return "link: " .. (boss == self.link.me and "you lead" or (name or "?") .. " leads")
end

function AutoPIExtended:_LinkDebugLines(add)
	if not self.db.psychic_link then add("Psychic Link: off") return end
	add(("Psychic Link: %s%s"):format(self:_LinkStatus() or "no other priests linked",
		C_ChatInfo.InChatMessagingLockdown() and "  (messages blocked right now)" or ""))
	if not self:_IsLinked() then return end
	for _, priest in ipairs(self:_LinkPriests()) do
		local _, name = self:_UnitForGuid(priest.guid)
		local _, target = self:_LinkTarget(priest)
		add(("  %s  v%s  roll=%d  mode=%s  target=%s"):format(name or "?", priest.version, priest.roll, priest.mode, target or "none"))
	end
end

-- HUD tooltip: every linked priest and their target.
function AutoPIExtended:_LinkTooltip(owner)
	if not self:_IsLinked() then return end
	GameTooltip:SetOwner(owner, "ANCHOR_BOTTOM")
	GameTooltip:SetText("Psychic Link")
	local boss = self:_LinkCoordinator()
	for _, priest in ipairs(self:_LinkPriests()) do
		local _, name = self:_UnitForGuid(priest.guid)
		local unit, target = self:_LinkTarget(priest)
		local right = unit and self:_ClassColored(unit, target)
			or priest.mode == "N" and "|cff888888no Power Infusion|r"
			or "|cff888888no target|r"
		GameTooltip:AddDoubleLine((name or "?") .. (priest == boss and " (leads)" or ""),
			right .. (priest.mode == "M" and " (manual)" or ""), 1, 1, 1, 1, 1, 1)
	end
	GameTooltip:Show()
end
