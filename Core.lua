AutoPIExtended = CreateFrame("Frame")

-- Name of the character macro this addon creates and keeps pointed at the PI
-- target.
AutoPIExtended.MACRO_NAME = "APIE"

function AutoPIExtended:OnEvent(event, ...)
	self[event](self, event, ...)
end
AutoPIExtended:SetScript("OnEvent", AutoPIExtended.OnEvent)
AutoPIExtended:RegisterEvent("ADDON_LOADED")

-- Bloodmallet "Power Infusion" rankings, ordered by absolute DPS gained from PI
-- (the website chart's default "absolute" sort = bloodmallet sorted_data_keys_2),
-- which prioritizes raw raid DPS added and naturally sinks low-DPS tank specs.
-- Specs with no PI sim data (Augmentation, healers) are parked at the end;
-- healers are never selected anyway (isDPS filters to role == DAMAGER).
-- The active list is chosen by content type (see _ActiveBloodmalletList).
--
-- SINGLE TARGET (raids): "Castingpatchwerk", sim'd 2026-12-16 (SimC 6fb04ed).
AutoPIExtended.bloodmallet_spec_ids = {
	265,  -- Affliction Warlock
	259,  -- Assassination Rogue
	254,  -- Marksmanship Hunter
	263,  -- Enhancement Shaman
	103,  -- Feral Druid
	63,   -- Fire Mage
	269,  -- Windwalker Monk
	262,  -- Elemental Shaman
	70,   -- Retribution Paladin
	255,  -- Survival Hunter
	266,  -- Demonology Warlock
	252,  -- Unholy Death Knight
	1480, -- Devourer Demon Hunter
	71,   -- Arms Warrior
	251,  -- Frost Death Knight
	66,   -- Protection Paladin
	260,  -- Outlaw Rogue
	253,  -- Beast Mastery Hunter
	62,   -- Arcane Mage
	72,   -- Fury Warrior
	64,   -- Frost Mage
	267,  -- Destruction Warlock
	258,  -- Shadow Priest
	577,  -- Havoc Demon Hunter
	73,   -- Protection Warrior
	261,  -- Subtlety Rogue
	250,  -- Blood Death Knight
	581,  -- Vengeance Demon Hunter
	268,  -- Brewmaster Monk
	102,  -- Balance Druid (absent from this sim)
	104,  -- Guardian Druid (absent from this sim)
	1467, -- Devastation Evoker (absent from this sim)
	-- No bloodmallet PI data below this point:
	1473, -- Augmentation Evoker (support spec; not in PI sims)
	105,  -- Restoration Druid
	270,  -- Mistweaver Monk
	65,   -- Holy Paladin
	256,  -- Discipline Priest
	257,  -- Holy Priest
	264,  -- Restoration Shaman
	1468, -- Preservation Evoker
}

-- MULTITARGET (M+, dungeons, everything non-raid): "Castingpatchwerk5"
-- (5-target), sim'd 2026-11-25 (SimC c8b1d63). Same parked tail.
AutoPIExtended.bloodmallet_spec_ids_multitarget = {
	266,  -- Demonology Warlock
	63,   -- Fire Mage
	263,  -- Enhancement Shaman
	269,  -- Windwalker Monk
	70,   -- Retribution Paladin
	262,  -- Elemental Shaman
	71,   -- Arms Warrior
	251,  -- Frost Death Knight
	259,  -- Assassination Rogue
	265,  -- Affliction Warlock
	255,  -- Survival Hunter
	72,   -- Fury Warrior
	254,  -- Marksmanship Hunter
	260,  -- Outlaw Rogue
	103,  -- Feral Druid
	267,  -- Destruction Warlock
	258,  -- Shadow Priest
	62,   -- Arcane Mage
	1480, -- Devourer Demon Hunter
	66,   -- Protection Paladin
	252,  -- Unholy Death Knight
	64,   -- Frost Mage
	253,  -- Beast Mastery Hunter
	577,  -- Havoc Demon Hunter
	581,  -- Vengeance Demon Hunter
	250,  -- Blood Death Knight
	73,   -- Protection Warrior
	261,  -- Subtlety Rogue
	268,  -- Brewmaster Monk
	102,  -- Balance Druid (absent from this sim)
	104,  -- Guardian Druid (absent from this sim)
	1467, -- Devastation Evoker (absent from this sim)
	-- No bloodmallet PI data below this point:
	1473, -- Augmentation Evoker (support spec; not in PI sims)
	105,  -- Restoration Druid
	270,  -- Mistweaver Monk
	65,   -- Holy Paladin
	256,  -- Discipline Priest
	257,  -- Holy Priest
	264,  -- Restoration Shaman
	1468, -- Preservation Evoker
}

-- Pick the bloodmallet ranking that matches current content:
-- single-target in a raid instance, multitarget (AoE) everywhere else
-- (M+, dungeons, scenarios, open world).
function AutoPIExtended:_ActiveBloodmalletList()
	local _, instanceType = IsInInstance()
	if instanceType == "raid" then
		return self.bloodmallet_spec_ids, "single-target (raid)"
	end
	return self.bloodmallet_spec_ids_multitarget, "multitarget (M+/other)"
end

-- ------------------------------------------------------------
-- Lightweight group spec tracking (no LibGroupInSpecT required)
-- Uses Inspect APIs with throttling + caching.
-- ------------------------------------------------------------

-- How often to rescan group for missing/stale spec info (seconds)
AutoPIExtended.SCAN_INTERVAL = 4
-- How long we trust a cached spec before refreshing (seconds)
AutoPIExtended.CACHE_TTL = 60
-- How many times we retry inspecting a single unit before giving up on it, and
-- how long we then leave it alone before the rescan is allowed to re-queue it.
-- In large raids (e.g. LFR) some units are CanInspect=true but never return
-- INSPECT_READY (range flicker / server doesn't answer); without a cap they get
-- requeued forever and the queue never drains.
AutoPIExtended.INSPECT_MAX_TRIES = 3
AutoPIExtended.INSPECT_GIVEUP_COOLDOWN = 30
-- Seconds of "no successful inspect arriving" before we announce. This debounce
-- is what makes the announcement fire in big raids: rather than waiting for the
-- queue to be perfectly empty (which a 25-person LFR may never reach due to the
-- stragglers above), we announce once new spec data stops coming in.
AutoPIExtended.ANNOUNCE_DEBOUNCE = 15

-- Auto-K scaling: K = baseline * K_MULTIPLIER, clamped to [K_MIN, K_MAX].
-- Shared so the options label can be generated from these (never drifts).
AutoPIExtended.K_MULTIPLIER = 0.8
AutoPIExtended.K_MIN = 60
-- K_MAX covers baselines up to 400 (Season 2 groups average ~290-335; the old
-- 240 cap started biting at a 300 baseline). Raise it if ilvls outgrow that.
AutoPIExtended.K_MAX = 320

-- Confidence label from the winner's score gap (Δ) to the runner-up.
-- Shared by rewriteMacro (HUD/announce) and the debug report.
function AutoPIExtended:_ConfidenceFor(delta) -- luacheck: ignore 212 (self unused; WoW method convention)
	return (delta >= 0.08 and "HIGH") or (delta >= 0.04 and "MED") or "LOW"
end

function AutoPIExtended:isDPS(specID) -- luacheck: ignore 212 (self unused; WoW method convention)
	local _, _, _, _, role = GetSpecializationInfoByID(specID)
	return role == "DAMAGER"
end

local function unit_iter()
	if IsInRaid() then
		local n = GetNumGroupMembers()
		local i = 0
		return function()
			i = i + 1
			if i <= n then return "raid" .. i end
		end
	elseif IsInGroup() then
		local i = 0
		return function()
			i = i + 1
			if i <= 4 then return "party" .. i end
		end
	else
		return function() return nil end
	end
end
AutoPIExtended._unit_iter = unit_iter -- shared with PsychicLink.lua


-- ------------------------------------------------------------
-- Scoring helpers (spec order + inspect ilvl)
-- ------------------------------------------------------------

function AutoPIExtended:_ComputeAutoBaseline()
	-- Returns baseline, sourceString
	local manual = tonumber(self.db.ilvl_baseline) or 0
	if not self.db.ilvl_auto_baseline then
		self._last_baseline_used = manual
		self._last_baseline_source = "manual"
		return manual, "manual"
	end

	local sum, n = 0, 0
	for _, entry in pairs(self.group_cache or {}) do
		if entry and entry.ilvl and entry.ilvl > 0 and entry.spec and self:isDPS(entry.spec) then
			-- Exclude the priest (player) from target baseline
			if entry.name and not UnitIsUnit(entry.name, "player") then
				sum = sum + entry.ilvl
				n = n + 1
			end
		end
	end

	if n > 0 then
		local avg = sum / n
		self._last_baseline_used = avg
		self._last_baseline_source = "auto(n=" .. n .. ")"
		return avg, self._last_baseline_source
	end

	-- Fallback if nothing inspectable yet
	self._last_baseline_used = manual
	self._last_baseline_source = "manual(fallback)"
	return manual, "manual(fallback)"
end

function AutoPIExtended:_ComputeEffectiveK(baseline)
	local manualK = tonumber(self.db.ilvl_k) or 100
	if manualK == 0 then manualK = 100 end

	if not self.db.ilvl_auto_k then
		self._last_k_used = manualK
		self._last_k_source = "manual"
		return manualK, "manual"
	end

	local b = tonumber(baseline) or 0
	local k = b * self.K_MULTIPLIER
	-- Keep K sane across scaling contexts
	if k < self.K_MIN then k = self.K_MIN end
	if k > self.K_MAX then k = self.K_MAX end
	self._last_k_used = k
	self._last_k_source = ("auto(baseline*%g clamped %d-%d)"):format(self.K_MULTIPLIER, self.K_MIN, self.K_MAX)
	return k, self._last_k_source
end

function AutoPIExtended:_IlvlToTrackLabel(ilvl) -- luacheck: ignore 212 (self unused; WoW method convention)
	local x = tonumber(ilvl) or 0
	-- Midnight Season 2 (12.1) gear upgrade tracks. Each track has 6 ranks;
	-- adjacent tracks overlap at shared item levels (shown as "A / B").
	-- 344 = Voidforged Myth / last two Mythic Venomous Abyss bosses.
	local map = {
		[266] = "Adventurer 1",
		[269] = "Adventurer 2",
		[272] = "Adventurer 3",
		[276] = "Adventurer 4",
		[279] = "Adventurer 5 / Veteran 1",
		[282] = "Adventurer 6 / Veteran 2",
		[285] = "Veteran 3",
		[289] = "Veteran 4",
		[292] = "Veteran 5 / Champion 1",
		[295] = "Veteran 6 / Champion 2",
		[298] = "Champion 3",
		[302] = "Champion 4",
		[305] = "Champion 5 / Hero 1",
		[308] = "Champion 6 / Hero 2",
		[311] = "Hero 3",
		[315] = "Hero 4",
		[318] = "Hero 5 / Myth 1",
		[321] = "Hero 6 / Myth 2",
		[324] = "Myth 3",
		[328] = "Myth 4",
		[331] = "Myth 5",
		[334] = "Myth 6",
		[344] = "Voidforged Myth",
	}
	local bestKey, bestLabel = nil, nil
	for k, v in pairs(map) do
		if x >= k and (not bestKey or k > bestKey) then
			bestKey, bestLabel = k, v
		end
	end
	return bestLabel
end

function AutoPIExtended:_ComputeCandidateScores(list, rank, N, baseline, K, c)
	local function clamp(x, lo, hi)
		if x < lo then return lo end
		if x > hi then return hi end
		return x
	end

	local out = {}
	for _, specID in ipairs(list or {}) do
		if specID ~= 258 then  -- skip Shadow Priests (they PI themselves)
			local bucket = self.spec_cache[specID]
			if bucket and next(bucket) then
				local thisRank = rank[specID] or N
				local specScore = (N > 1) and ((N - thisRank) / (N - 1)) or 1.0

				for guid, name in pairs(bucket) do
					local entry = self.group_cache[guid]
					if entry and entry.spec and self:isDPS(entry.spec) then
						local ilvl = entry.ilvl
						local ilvlScore = 0
						local rawIlvlScore = 0
						if self.db.use_weighted_scoring and ilvl and ilvl > 0 then
							local raw = (ilvl - baseline) / K
							rawIlvlScore = raw
							ilvlScore = clamp(raw, -c, c)
						end
						local score = specScore + ilvlScore
						table.insert(out, {
							guid = guid,
							name = name,
							specID = specID,
							rank = thisRank,
							ilvl = ilvl or 0,
							specScore = specScore,
							ilvlScore = ilvlScore,
							rawIlvlScore = rawIlvlScore,
							total = score,
						})
					end
				end
			end
		end
	end

	table.sort(out, function(a,b)
		if a.total ~= b.total then return a.total > b.total end
		if a.rank ~= b.rank then return a.rank < b.rank end
		if a.ilvl ~= b.ilvl then return a.ilvl > b.ilvl end
		return (a.name or "") < (b.name or "")
	end)

	return out
end

-- Rank the inspected group DPS against a spec-priority list (best first).
function AutoPIExtended:_ScoreList(list)
	local rank = {}
	for i, specID in ipairs(list) do rank[specID] = i end
	local baseline = self:_ComputeAutoBaseline()
	local K = self:_ComputeEffectiveK(baseline)
	local c = math.abs(tonumber(self.db.ilvl_clamp) or 0.10)
	return self:_ComputeCandidateScores(list, rank, #list, baseline, K, c)
end

function AutoPIExtended:_ResetCaches()
	self.group_cache = {}   -- [guid] = { name=..., spec=..., ts=... }
	self.name_cache = {}    -- [lower(name)] = guid
	self.spec_cache = {}    -- [specID] = { [guid]=name, ... }
	self.inspectQueue = {}  -- array of {guid=..., unit=..., tries=...}
	self.inspectPending = nil -- {guid=..., unit=..., tries=...}
	self.inspectInProgress = false
	self.inspectGiveUp = {} -- [guid] = time() until which we stop retrying this unit

	-- Inspect pipeline telemetry
	self.inspectStats = { requests = 0, success = 0, timeouts = 0, skips = 0 }
	self.inspectLastRequestAt = nil
	self.inspectCurrent = nil -- {guid=..., unit=..., name=...}
	self._inspectTimeoutToken = 0
	self._lastAnnouncedTarget = nil
	if self._announceTimer then self._announceTimer:Cancel() end
	self._announceTimer = nil
end

function AutoPIExtended:_RemoveGuid(guid)
	local entry = self.group_cache[guid]
	if not entry then return end
	self.name_cache[(entry.name or ""):lower()] = nil
	if entry.spec and self.spec_cache[entry.spec] then
		self.spec_cache[entry.spec][guid] = nil
		if not next(self.spec_cache[entry.spec]) then
			self.spec_cache[entry.spec] = nil
		end
	end
	if self.inspectGiveUp then self.inspectGiveUp[guid] = nil end
	self.group_cache[guid] = nil
end

function AutoPIExtended:_UpsertGuidSpec(guid, name, specID)
	if not guid or not name or not specID or specID <= 0 then return end

	-- Remove previous spec mapping if changed
	local old = self.group_cache[guid]
	if old and old.spec and old.spec ~= specID and self.spec_cache[old.spec] then
		self.spec_cache[old.spec][guid] = nil
	end

	local prev = self.group_cache[guid]
	self.group_cache[guid] = { name = name, spec = specID, ts = time(), ilvl = prev and prev.ilvl }
	self.name_cache[name:lower()] = guid

	self.spec_cache[specID] = self.spec_cache[specID] or {}
	self.spec_cache[specID][guid] = name
end

function AutoPIExtended:_RebuildRoster()
	-- Remove anyone no longer in group
	local still = {}

	for unit in unit_iter() do
		if unit and UnitExists(unit) then
			local guid = UnitGUID(unit)
			if guid then still[guid] = unit end
		end
	end

	for guid in pairs(self.group_cache) do
		if not still[guid] then
			self:_RemoveGuid(guid)
		end
	end
end

function AutoPIExtended:_QueueInspect(guid, unit, priority)
	-- Avoid duplicates / already have pending
	for _, item in ipairs(self.inspectQueue) do
		if item.guid == guid then return end
	end
	if self.inspectPending and self.inspectPending.guid == guid then return end
	local entry = { guid = guid, unit = unit, tries = 0 }
	if priority then
		table.insert(self.inspectQueue, 1, entry)
	else
		table.insert(self.inspectQueue, entry)
	end
end

function AutoPIExtended:_ScanGroupForSpecs()
	if InCombatLockdown() then return end
	if not (IsInGroup() or IsInRaid()) then return end

	self:_RebuildRoster()

	local now = time()
	for unit in unit_iter() do
		if unit and UnitExists(unit) and UnitIsConnected(unit) and not UnitIsUnit(unit, "player") then
			local guid = UnitGUID(unit)
			local name = UnitName(unit)
			if guid and name and CanInspect(unit) then
				-- Don't re-queue a unit we recently gave up on (kept failing) until
				-- its cooldown lapses, so persistent stragglers can't keep the queue
				-- perpetually non-empty.
				local giveUpUntil = self.inspectGiveUp and self.inspectGiveUp[guid]
				if not (giveUpUntil and now < giveUpUntil) then
					local cached = self.group_cache[guid]
					local isNew = not cached
					local stale = isNew or (not cached.spec) or (not cached.ts) or (now - cached.ts > self.CACHE_TTL)
					if stale then
						self:_QueueInspect(guid, unit, isNew)
					end
				end
			end
		end
	end

	self:_ProcessInspectQueue()
end

function AutoPIExtended:_ProcessInspectQueue()
	if self.inspectInProgress then return end
	if InCombatLockdown() then return end
	if not self.inspectQueue[1] then return end

	-- Pop next valid unit
	local item = table.remove(self.inspectQueue, 1)
	while item and (not item.unit or not UnitExists(item.unit) or not CanInspect(item.unit)) do
		-- Telemetry: this unit was not inspectable right now
		if self.inspectStats then self.inspectStats.skips = (self.inspectStats.skips or 0) + 1 end
		item = table.remove(self.inspectQueue, 1)
	end
	if not item then return end

	self.inspectInProgress = true
	self.inspectPending = item
	self.inspectCurrent = { guid = item.guid, unit = item.unit, name = (item.unit and UnitName(item.unit)) }

	-- NotifyInspect is throttled by Blizzard; we keep it single-flight
	if self.inspectStats then self.inspectStats.requests = (self.inspectStats.requests or 0) + 1 end
	self.inspectLastRequestAt = GetTime()
	self._inspectTimeoutToken = (self._inspectTimeoutToken or 0) + 1
	local token = self._inspectTimeoutToken

	NotifyInspect(item.unit)

	-- Timeout guard: if INSPECT_READY never fires, don't get stuck forever
	C_Timer.After(3.25, function()
		if not self.inspectPending then return end
		if token ~= self._inspectTimeoutToken then return end
		-- Still pending: count a timeout and move on
		if self.inspectStats then self.inspectStats.timeouts = (self.inspectStats.timeouts or 0) + 1 end
		ClearInspectPlayer()
		local pending = self.inspectPending
		self.inspectPending = nil
		self.inspectInProgress = false
		self.inspectCurrent = nil
		-- Requeue at end (it may become inspectable shortly), but only up to
		-- INSPECT_MAX_TRIES; past that, give up on it for a cooldown so the queue
		-- can actually drain instead of cycling this unit forever.
		if pending and pending.guid and pending.unit and UnitExists(pending.unit) then
			pending.tries = (pending.tries or 0) + 1
			if pending.tries < self.INSPECT_MAX_TRIES then
				table.insert(self.inspectQueue, pending)
			elseif self.inspectGiveUp then
				self.inspectGiveUp[pending.guid] = time() + self.INSPECT_GIVEUP_COOLDOWN
			end
		end
		C_Timer.After(0.25, function() self:_ProcessInspectQueue() end)
	end)
end

function AutoPIExtended:INSPECT_READY(event, guid) -- luacheck: ignore 212 (event unused; WoW always passes it)
	-- Only accept the inspect we initiated
	if not self.inspectPending or guid ~= self.inspectPending.guid then return end

	-- Telemetry: successful inspect response
	if self.inspectStats then self.inspectStats.success = (self.inspectStats.success or 0) + 1 end
	self.inspectCurrent = nil
	-- Bump token so the timeout callback won't fire for this request
	self._inspectTimeoutToken = (self._inspectTimeoutToken or 0) + 1

	local unit = self.inspectPending.unit
	local name = unit and UnitName(unit)
	local specID = (unit and UnitExists(unit)) and GetInspectSpecialization(unit) or nil
	local ilvl = (unit and UnitExists(unit) and C_PaperDollInfo and C_PaperDollInfo.GetInspectItemLevel) and C_PaperDollInfo.GetInspectItemLevel(unit) or nil

	-- Clear inspect state asap
	ClearInspectPlayer()
	self.inspectPending = nil
	self.inspectInProgress = false

	-- This unit answered, so clear any prior give-up cooldown on it.
	if self.inspectGiveUp then self.inspectGiveUp[guid] = nil end

	if name and specID and specID > 0 then
		self:_UpsertGuidSpec(guid, name, specID)
		if ilvl and ilvl > 0 and self.group_cache[guid] then self.group_cache[guid].ilvl = ilvl end
		self:rewriteMacro()
	end

	-- Process next, slightly delayed to respect throttle
	C_Timer.After(0.25, function() self:_ProcessInspectQueue() end)

	-- Fresh spec data just arrived: (re)arm the debounced announce. It fires once
	-- new data stops coming in (see _ScheduleAnnounce), rather than requiring the
	-- queue to be perfectly empty.
	self:_ScheduleAnnounce()
end

-- Chat type that reaches the current group, or nil when solo.
function AutoPIExtended:_GroupChannel() -- luacheck: ignore 212 (self unused; WoW method convention)
	if IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then return "INSTANCE_CHAT" end
	if IsInRaid() then return "RAID" end
	if IsInGroup() then return "PARTY" end
end

-- What this client should announce: a key identifying the content (to detect
-- changes) and the chat lines. Nil when there is nothing to say, or when Psychic
-- Link has another priest coordinating.
function AutoPIExtended:_AnnounceInfo()
	if self:_IsLinked() then
		if self:_IsCoordinator() then return self:_LinkAnnounceInfo() end
		return nil
	end
	local target = self._piTarget
	if not target or target == "" then return nil end

	-- Keep the public announcement neutral: just the target name. We deliberately
	-- do NOT broadcast the HIGH/MED/LOW confidence word — next to a player's name
	-- in group chat it reads like a judgment of that person, when it actually only
	-- reflects how close the score race was. Only when it's a genuine toss-up do we
	-- add the runner-up, framed as useful info ("who's the backup") rather than
	-- doubt. (Full confidence detail still lives on the HUD/debug for the priest.)
	local suffix = ""
	if self._piConfidence == "LOW" and self._piRunnerUp and self._piRunnerUp ~= "" then
		suffix = (" (%s close behind)"):format(self._piRunnerUp)
	end
	return target, { "AutoPI Extended: PI → " .. target .. suffix }
end

-- Send the announcement. Returns false if chat is blocked right now; otherwise
-- records what was announced so the auto logic won't repeat it.
function AutoPIExtended:_AnnounceWinner()
	if InCombatLockdown() or C_ChatInfo.InChatMessagingLockdown() then return false end
	local key, lines = self:_AnnounceInfo()
	local channel = self:_GroupChannel()
	if not channel then return true end
	self._lastAnnouncedTarget = key
	for _, line in ipairs(lines or {}) do SendChatMessage(line, channel) end
	return true
end

-- Force an announcement of the current target (manual HUD button).
function AutoPIExtended:_ForceAnnounceWinner()
	if self:_IsLinked() and not self:_IsCoordinator() then
		print("AutoPIExtended: " .. self:_LinkStatus() .. " and announces for the group.")
		return
	end
	self:_AnnounceWinner()
end

-- Debounced announce: (re)start a short timer that fires once inspect data has
-- stopped arriving for ANNOUNCE_DEBOUNCE seconds. Each successful inspect pushes
-- the timer out, so we announce when the scan effectively settles — without
-- depending on the inspect queue ever being fully empty (which a big raid may
-- never reach). Timeouts don't call this, so unreachable stragglers can't keep
-- delaying the announce.
function AutoPIExtended:_ScheduleAnnounce()
	if self._announceTimer then self._announceTimer:Cancel() end
	self._announceTimer = C_Timer.NewTimer(self.ANNOUNCE_DEBOUNCE, function()
		self._announceTimer = nil
		self:_MaybeAnnounceWinner()
	end)
end

-- Announce the current winner if it actually changed since the last announcement
-- (so joins/leaves re-announce, but a steady target doesn't spam group chat).
-- Timing is handled by the caller (the debounce in _ScheduleAnnounce); this just
-- decides whether there's a new target worth announcing.
function AutoPIExtended:_MaybeAnnounceWinner()
	if not self.db.announce_enabled then return end
	if (self:_AnnounceInfo()) == self._lastAnnouncedTarget then return end
	-- Blocked by combat: try again when it ends (PLAYER_REGEN_ENABLED)
	self._announceBlocked = not self:_AnnounceWinner()
end

function AutoPIExtended:_StartScanner()
	if self._scanner then return end
	self._scanner = C_Timer.NewTicker(self.SCAN_INTERVAL, function()
		self:_ScanGroupForSpecs()
	end)
	-- Initial scan shortly after load/roster changes
	C_Timer.After(1.0, function() self:_ScanGroupForSpecs() end)
end

function AutoPIExtended:_StopScanner()
	if self._scanner then
		self._scanner:Cancel()
		self._scanner = nil
	end
end

-- ------------------------------------------------------------

function AutoPIExtended:ADDON_LOADED(event, addOnName)
	if addOnName ~= "AutoPIExtended" then return end
	self:UnregisterEvent(event)

	-- Priests only: stay completely inert for every other class (no DB, no
	-- options panel, no frames, no scanner, no macro updates). classID 5 = Priest.
	local _, classid = UnitClassBase("player")
	if classid ~= 5 then return end

	AutoPIExtendedDB = AutoPIExtendedDB or {}
	self.db = AutoPIExtendedDB
	for k, v in pairs(self.defaults) do
		if self.db[k] == nil then
			self.db[k] = v
		end
	end

	if self.db.use_bloodmallet_spec_ids == nil then
		self.db.use_bloodmallet_spec_ids = true
	end

	-- Schema migrations: run once per version, then stamp db_version so they
	-- don't re-run. Add a new block here whenever a default changes and existing
	-- saved values should be updated.
	if (self.db.db_version or 0) < 1 then
		-- v1: raise ilvl clamp default 0.10 → 0.25
		self.db.ilvl_clamp = self.defaults.ilvl_clamp
	end
	if (self.db.db_version or 0) < 2 then
		-- v2: Season 2 ilvls. Move the manual baseline off the old 250 default,
		-- but leave it alone if the user set their own value.
		if self.db.ilvl_baseline == 250 then
			self.db.ilvl_baseline = self.defaults.ilvl_baseline
		end
	end
	self.db.db_version = 2

	self:_ResetCaches()
	self:_LinkInit()

	self:RegisterEvent("PLAYER_REGEN_ENABLED")
	self:RegisterEvent("GROUP_ROSTER_UPDATE")
	self:RegisterEvent("INSPECT_READY")
	self:RegisterEvent("PLAYER_ENTERING_WORLD")
	self:_StartScanner()

	self:InitializeOptions()

	C_Timer.After(2, function()
		self:rewriteMacro()
	end)
end

function AutoPIExtended:GROUP_ROSTER_UPDATE()
	-- Rebuild roster + kick a scan soon. After it settles, recompute the winner
	-- and re-announce if it changed (covers leavers that need no new inspect).
	self:_RebuildRoster()
	self:_LinkRoster()
	C_Timer.After(0.5, function()
		self:_ScanGroupForSpecs()
		self:rewriteMacro()
		-- Debounced so a leaver that changes the winner (no new inspect needed)
		-- still re-announces, without firing mid-scan on a preliminary winner.
		self:_ScheduleAnnounce()
	end)
end

function AutoPIExtended:PLAYER_ENTERING_WORLD()
	-- Instance/zone changed: the active ranking (raid vs M+) may differ, so
	-- refresh the macro and rescan the group shortly after the world loads.
	-- Clear the last-announced target so a fresh instance re-announces.
	self._lastAnnouncedTarget = nil
	C_Timer.After(1.0, function()
		self:_LinkRoster()
		self:_LinkSync()
		self:rewriteMacro()
		self:_ScanGroupForSpecs()
	end)
end

function AutoPIExtended:PLAYER_REGEN_ENABLED()
	-- Leaving combat: refresh macro + continue inspections
	self:rewriteMacro()
	if self._announceBlocked then
		self._announceBlocked = nil
		self:_ScheduleAnnounce()
	end
	C_Timer.After(0.5, function() self:_ProcessInspectQueue() end)
end

function AutoPIExtended:rewriteMacro()
	if InCombatLockdown() then return end

	-- Prefer GetMacroIndexByName over hard-coded index ranges (future-proof)
	local found = GetMacroIndexByName(self.MACRO_NAME)
	if found == 0 then found = nil end

	local targetname = nil
	self._piConfidence = nil
	self._piDelta = nil
	self._piRunnerUp = nil

	-- First check preferred players (manual named-character list).
	-- No inspect required — the user has explicitly chosen these targets and their
	-- order, so we trust the list and only verify the player is currently in the group.
	-- Build a present-in-group lookup (name lower -> actual name) without inspect data.
	local present = {}
	for unit in unit_iter() do
		if unit and UnitExists(unit) and UnitIsConnected(unit) and not UnitIsUnit(unit, "player") then
			local n = UnitName(unit)
			if n then present[n:lower()] = n end
		end
	end
	for line in (self.db.playerslist or ""):gmatch("[^\n]+") do
		local name = line:gsub("^%s+", ""):gsub("%s+$", ""):match("^[^-]+")
		if name and name ~= "" then
			local actual = present[name:lower()]
			if actual then
				targetname = actual
				self._piConfidence = "preferred"
				break
			end
		end
	end

	-- If no preferred player found, select from DPS specs
	if not targetname then
		-- Score the group against a single spec-priority list and return the
		-- winning player name (or nil if no group DPS matches any spec in it).
		-- Sets self._piDelta / self._piConfidence as a side effect.
		local function selectFromList(list)
			if not list then return nil end
			local scores = self:_ScoreList(list)
			if scores[1] then
				local delta = scores[2] and ((scores[1].total or 0) - (scores[2].total or 0)) or (scores[1].total or 0)
				self._piDelta = delta
				self._piConfidence = self:_ConfidenceFor(delta)
				-- Runner-up name, used by the chat announcement on close calls.
				self._piRunnerUp = scores[2] and scores[2].name or nil
				return scores[1].name
			end

			-- Fallback to pure spec order if weighted scoring is disabled AND we didn't find anything via iteration
			if not self.db.use_weighted_scoring then
				for _, specID in ipairs(list) do
					if specID ~= 258 and self.spec_cache[specID] and next(self.spec_cache[specID]) then
						local _, name = next(self.spec_cache[specID])
						return name
					end
				end
			end
			return nil
		end

		-- Priority: manual spec-order list (if enabled), then the auto Bloodmallet
		-- list as the final fallback.
		if not self.db.use_bloodmallet_spec_ids then
			targetname = selectFromList(self.db.specIDs_order)
		end
		if not targetname then
			local viaAuto = selectFromList(self:_ActiveBloodmalletList())
			if viaAuto then
				-- Only an actual fallback when manual mode was on but matched no one.
				if not self.db.use_bloodmallet_spec_ids then
					self._piConfidence = "auto-fallback"
				end
				targetname = viaAuto
			end
		end
	end

	-- Psychic Link: swap in the coordinator's assignment when grouped with other
	-- priests running the addon
	targetname = self:_LinkApply(targetname)

	-- Refresh the on-screen target box (runs every out-of-combat update)
	self._piTarget = targetname
	self:_UpdateTargetFrame()

	local spellname = C_Spell.GetSpellName(10060) -- Power Infusion
	local macro = "#showtooltip"

	if self.db.spell391109 then
		macro = macro .. "\n/cast [known:391109] " .. C_Spell.GetSpellName(391109)
	end

	if self.db.spell228260 then
		macro = macro .. "\n/cast [known:228260] " .. C_Spell.GetSpellName(228260)
	end

	if targetname then
		macro = macro .. ("\n/cast [@%s,exists,help,nodead] %s; [@focus,exists,help,nodead] %s; %s"):format(targetname, spellname, spellname, spellname)
	else
		macro = macro .. ("\n/cast [@focus,exists,help,nodead] %s; %s"):format(spellname, spellname)
	end

	if self.db.trinket1 then
		macro = macro .. "\n/use 13"
	end

	if self.db.trinket2 then
		macro = macro .. "\n/use 14"
	end

	if self._current_macro == macro then return end
	self._current_macro = macro

	if found then
		EditMacro(found, self.MACRO_NAME, "INV_MISC_QUESTIONMARK", macro)
	else
		CreateMacro(self.MACRO_NAME, "INV_MISC_QUESTIONMARK", macro, true)
	end

	print("AutoPIExtended: updated PI macro — winner is " .. (targetname or "default/focus"))
end


-- Build the debug report as an array of text lines (shared by the chat dump
-- and the live debug window).
function AutoPIExtended:_BuildDebugLines()
	local lines = {}
	local function add(s) lines[#lines + 1] = s end

	self:_LinkDebugLines(add)

	local list, listLabel
	if self.db.use_bloodmallet_spec_ids then
		list, listLabel = self:_ActiveBloodmalletList()
	else
		list, listLabel = self.db.specIDs_order, "manual order"
	end
	if not list or #list == 0 then
		add("no spec order list configured.")
		return lines
	end

	-- Build rank map
	local rank = {}
	for i, specID in ipairs(list) do rank[specID] = i end
	local N = #list

	local baseline, baselineSource = self:_ComputeAutoBaseline()
	local K_manual = tonumber(self.db.ilvl_k) or 100
	if K_manual == 0 then K_manual = 100 end
	local K, Ksource = self:_ComputeEffectiveK(baseline)
	local c = tonumber(self.db.ilvl_clamp) or 0.10
	if c < 0 then c = -c end
	-- Baseline may be nil if no inspect data has been collected yet
	if not baseline or baseline == 0 then
		baseline = tonumber(self.db.ilvl_baseline) or self._last_baseline_used or 0
		baselineSource = baselineSource or "manual/fallback"
	end

	-- Mirror rewriteMacro: if the manual spec-order list matches no group DPS,
	-- fall back to the auto Bloodmallet list.
	if not self.db.use_bloodmallet_spec_ids then
		local preScores = self:_ComputeCandidateScores(list, rank, N, baseline, K, c)
		if not preScores or #preScores == 0 then
			local autoList, autoLabel = self:_ActiveBloodmalletList()
			if autoList and #autoList > 0 then
				list = autoList
				listLabel = (autoLabel or "auto") .. " (manual had no match, fell back)"
				rank = {}
				for i, specID in ipairs(list) do rank[specID] = i end
				N = #list
			end
		end
	end
	add("spec list = " .. (listLabel or "?"))

	-- Group inspection coverage (DPS only)
	local dpsTotal, dpsInspected = 0, 0
	local function _CountUnit(unit)
		if not UnitExists(unit) or UnitIsUnit(unit, "player") then return end
		if UnitIsConnected(unit) == false then return end
		local guid = UnitGUID(unit)
		local entry = guid and self.group_cache and self.group_cache[guid] or nil
		local role = UnitGroupRolesAssigned(unit)
		local isDps = (role == "DAMAGER") or (entry and entry.spec and self:isDPS(entry.spec))
		if not isDps then return end
		dpsTotal = dpsTotal + 1
		if entry and entry.spec and self:isDPS(entry.spec) and entry.ilvl and entry.ilvl > 0 then
			dpsInspected = dpsInspected + 1
		end
	end
	if IsInRaid() then
		for i=1, GetNumGroupMembers() do _CountUnit("raid"..i) end
	elseif IsInGroup() then
		for i=1, GetNumSubgroupMembers() do _CountUnit("party"..i) end
	end
	local inspectedPct = (dpsTotal > 0) and (100 * dpsInspected / dpsTotal) or 0

	local scores = self:_ComputeCandidateScores(list, rank, N, baseline, K, c)

	local candidatesInspected = 0
	if scores then
		for _, s in ipairs(scores) do
			if s.ilvl and s.ilvl > 0 then candidatesInspected = candidatesInspected + 1 end
		end
	end

	add(("weighted=%s  DPS=%d inspected=%d (%.0f%%)  candidates=%d (inspected=%d)  baseline=%.1f (%s)  K=%.1f (%s)%s  clamp=%.2f")
		:format(tostring(self.db.use_weighted_scoring), dpsTotal, dpsInspected, inspectedPct, (scores and #scores or 0), candidatesInspected, baseline, baselineSource or "?", K, Ksource or "?", (self.db.ilvl_auto_k and (" [manualK="..tostring(K_manual).."]") or ""), c))

	-- Inspect pipeline telemetry
	local qlen = self.inspectQueue and #self.inspectQueue or 0
	local cur = self.inspectCurrent
	local curName = cur and cur.name or "nil"
	local curGuid = cur and cur.guid or "nil"
	local age = self.inspectLastRequestAt and (GetTime() - self.inspectLastRequestAt) or nil
	local st = self.inspectStats or {}
	-- Count units currently in their give-up cooldown (kept failing to inspect).
	local gaveUp = 0
	if self.inspectGiveUp then
		local now = time()
		for _, until_ in pairs(self.inspectGiveUp) do
			if until_ and now < until_ then gaveUp = gaveUp + 1 end
		end
	end
	add("Inspect pipeline:")
	add(("  queue=%d  gaveUp=%d"):format(qlen, gaveUp))
	add(("  current=%s (GUID=%s)"):format(curName, curGuid))
	if age then
		add(("  lastRequest=%.1fs ago"):format(age))
	else
		add("  lastRequest=nil")
	end
	add(("  stats: requests=%d  success=%d  timeouts=%d  skips=%d")
		:format(tonumber(st.requests) or 0, tonumber(st.success) or 0, tonumber(st.timeouts) or 0, tonumber(st.skips) or 0))

	if not scores or #scores == 0 then
		add("no eligible DPS candidates with known spec yet (inspect may still be warming up).")
		return lines
	end

	local delta
	if scores[2] then
		delta = (scores[1].total or 0) - (scores[2].total or 0)
	else
		delta = (scores[1].total or 0)
	end

	local conf = self:_ConfidenceFor(delta)

	add(("winner=%s  confidence=%s (Δ=%.3f)"):format(scores[1].name or "?", conf, delta))

	-- Top 10 candidates
	local maxLines = math.min(10, #scores)
	for i = 1, maxLines do
		local s = scores[i]
		local _, specName = GetSpecializationInfoByID(s.specID)
		specName = specName or ("specID " .. tostring(s.specID))
		local track = self:_IlvlToTrackLabel(s.ilvl)
		local raw = tonumber(s.rawIlvlScore) or 0
		add(("%2d) %-16s  %-22s  ilvl=%d%s  rank=%d  spec=%.3f  ilvl=%.3f(raw=%.3f)  total=%.3f")
			:format(i, s.name or "?", specName, tonumber(s.ilvl) or 0, track and (" ["..track.."]") or "", tonumber(s.rank) or 0, tonumber(s.specScore) or 0, tonumber(s.ilvlScore) or 0, raw, tonumber(s.total) or 0))
	end

	return lines
end

-- One-shot dump to the chat frame.
function AutoPIExtended:PrintDebugScores()
	for _, line in ipairs(self:_BuildDebugLines()) do
		print("AutoPIExtended debug: " .. line)
	end
end

-- ------------------------------------------------------------
-- Live debug window (refreshes in place, no chat scroll)
-- ------------------------------------------------------------

function AutoPIExtended:_RefreshDebugWindow()
	local f = self.debugWindow
	if not f or not f:IsShown() then return end
	-- Guard so a transient error never blanks the window or kills the ticker.
	local ok, text = pcall(function() return table.concat(self:_BuildDebugLines(), "\n") end)
	if ok then
		f.body:SetText(text)
	else
		f.body:SetText("|cffff5555error building debug report:|r\n" .. tostring(text))
	end
end

function AutoPIExtended:_StopDebugTicker()
	if self._debugTicker then
		self._debugTicker:Cancel()
		self._debugTicker = nil
	end
end

function AutoPIExtended:_EnsureDebugWindow()
	if self.debugWindow then return self.debugWindow end

	local f = CreateFrame("Frame", "AutoPIExtendedDebugWindow", UIParent, "BackdropTemplate")
	f:SetSize(820, 380)
	f:SetPoint("CENTER")
	f:SetFrameStrata("DIALOG")
	f:SetClampedToScreen(true)
	f:SetBackdrop({
		bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
		edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
		tile = true, tileSize = 32, edgeSize = 16,
		insets = { left = 4, right = 4, top = 4, bottom = 4 },
	})
	f:SetBackdropColor(0, 0, 0, 0.9)

	-- Draggable by the whole frame
	f:EnableMouse(true)
	f:SetMovable(true)
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", f.StartMoving)
	f:SetScript("OnDragStop", f.StopMovingOrSizing)

	local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	title:SetPoint("TOPLEFT", 14, -12)
	title:SetText("AutoPI Extended — Debug (live)")

	local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", 2, 2)

	local body = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	body:SetPoint("TOPLEFT", 16, -34)
	body:SetPoint("BOTTOMRIGHT", -16, 14)
	body:SetJustifyH("LEFT")
	body:SetJustifyV("TOP")
	-- Leave word wrap at its default (on); explicit "\n" line breaks then render
	-- as separate lines. (SetWordWrap(false) collapses the text to one line.)
	f.body = body

	-- ESC closes; stop the refresh ticker whenever hidden
	tinsert(UISpecialFrames, "AutoPIExtendedDebugWindow")
	f:SetScript("OnHide", function() AutoPIExtended:_StopDebugTicker() end)

	f:Hide()  -- start hidden so first ToggleDebugWindow shows rather than hides
	self.debugWindow = f
	return f
end

function AutoPIExtended:ToggleDebugWindow()
	local f = self:_EnsureDebugWindow()
	if f:IsShown() then
		f:Hide()
		return
	end
	f:Show()
	self:_RefreshDebugWindow()
	self:_StopDebugTicker()
	self._debugTicker = C_Timer.NewTicker(0.5, function() self:_RefreshDebugWindow() end)
end

-- ------------------------------------------------------------
-- On-screen PI target box (draggable HUD: icon + target + confidence)
-- ------------------------------------------------------------

function AutoPIExtended:_EnsureTargetFrame()
	if self.targetFrame then return self.targetFrame end

	local f = CreateFrame("Frame", "AutoPIExtendedTargetFrame", UIParent, "BackdropTemplate")
	f:SetSize(230, 68)
	f:SetFrameStrata("MEDIUM")
	f:SetClampedToScreen(true)
	f:SetBackdrop({
		bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
		edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
		tile = true, tileSize = 16, edgeSize = 14,
		insets = { left = 4, right = 4, top = 4, bottom = 4 },
	})
	f:SetBackdropColor(0, 0, 0, 0.6)

	-- Position: restore saved spot or default near top-center
	local pos = self.db and self.db.target_frame_pos
	if pos and pos.point then
		f:SetPoint(pos.point, UIParent, pos.relPoint or pos.point, pos.x or 0, pos.y or 0)
	else
		f:SetPoint("TOP", UIParent, "TOP", 0, -200)
	end

	-- Draggable; persist position on release
	f:EnableMouse(true)
	f:SetMovable(true)
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", f.StartMoving)
	f:SetScript("OnDragStop", function(frame)
		frame:StopMovingOrSizing()
		local point, _, relPoint, x, y = frame:GetPoint()
		AutoPIExtended.db.target_frame_pos = { point = point, relPoint = relPoint, x = x, y = y }
	end)

	-- Hovering the box (outside its buttons) lists every linked priest's target
	f:SetScript("OnEnter", function(frame) AutoPIExtended:_LinkTooltip(frame) end)
	f:SetScript("OnLeave", function() GameTooltip:Hide() end)

	-- Icon is a secure button so clicking it targets the PI target (works in combat)
	local iconBtn = CreateFrame("Button", nil, f, "SecureActionButtonTemplate")
	iconBtn:SetSize(36, 36)
	iconBtn:SetPoint("LEFT", 8, 0)
	-- Fire on both up and down so cast-on-key-down users still trigger the action.
	iconBtn:RegisterForClicks("AnyUp", "AnyDown")
	iconBtn:SetAttribute("type", "target")
	iconBtn:SetAttribute("unit", "")
	local icon = iconBtn:CreateTexture(nil, "ARTWORK")
	icon:SetAllPoints()
	icon:SetTexture(C_Spell.GetSpellTexture(10060))
	icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
	iconBtn:SetHighlightTexture("Interface\\Buttons\\UI-Common-MouseHilight", "ADD")
	iconBtn:SetScript("OnEnter", function(btn)
		GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
		local t = AutoPIExtended._piTarget
		if t then
			GameTooltip:SetText("Click to target " .. t)
		else
			GameTooltip:SetText("No PI target")
		end
		GameTooltip:Show()
	end)
	iconBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
	f.icon = icon
	f.iconBtn = iconBtn

	local name = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
	name:SetPoint("LEFT", iconBtn, "RIGHT", 8, 8)
	name:SetJustifyH("LEFT")
	f.name = name

	local conf = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	conf:SetPoint("TOPLEFT", name, "BOTTOMLEFT", 0, -3)
	conf:SetJustifyH("LEFT")
	f.conf = conf

	local scan = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	scan:SetPoint("TOPLEFT", conf, "BOTTOMLEFT", 0, -2)
	scan:SetJustifyH("LEFT")
	f.scan = scan

	-- Small debug button in the upper-right corner
	local dbgBtn = CreateFrame("Button", nil, f)
	dbgBtn:SetSize(20, 14)
	dbgBtn:SetPoint("TOPRIGHT", f, "TOPRIGHT", -5, -5)
	local dbgBg = dbgBtn:CreateTexture(nil, "BACKGROUND")
	dbgBg:SetAllPoints()
	dbgBg:SetColorTexture(0.15, 0.15, 0.4, 0.8)
	local dbgLabel = dbgBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	dbgLabel:SetAllPoints()
	dbgLabel:SetText("D")
	dbgBtn:SetHighlightTexture("Interface\\Buttons\\UI-Common-MouseHilight", "ADD")
	dbgBtn:SetScript("OnClick", function() AutoPIExtended:ToggleDebugWindow() end)
	dbgBtn:SetScript("OnEnter", function(btn)
		GameTooltip:SetOwner(btn, "ANCHOR_BOTTOM")
		GameTooltip:SetText("Toggle debug window")
		GameTooltip:Show()
	end)
	dbgBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
	f.dbgBtn = dbgBtn

	-- Announce button, just left of the debug button: re-sends the current target
	local annBtn = CreateFrame("Button", nil, f)
	annBtn:SetSize(20, 14)
	annBtn:SetPoint("TOPRIGHT", dbgBtn, "TOPLEFT", -4, 0)
	local annBg = annBtn:CreateTexture(nil, "BACKGROUND")
	annBg:SetAllPoints()
	annBg:SetColorTexture(0.15, 0.4, 0.15, 0.8)
	local annLabel = annBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	annLabel:SetAllPoints()
	annLabel:SetText("A")
	annBtn:SetHighlightTexture("Interface\\Buttons\\UI-Common-MouseHilight", "ADD")
	annBtn:SetScript("OnClick", function() AutoPIExtended:_ForceAnnounceWinner() end)
	annBtn:SetScript("OnEnter", function(btn)
		GameTooltip:SetOwner(btn, "ANCHOR_BOTTOM")
		GameTooltip:SetText("Announce PI target to group")
		GameTooltip:Show()
	end)
	annBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
	f.annBtn = annBtn

	self.targetFrame = f
	return f
end

-- Wrap a name in its unit's class color; unchanged if the class isn't known.
function AutoPIExtended:_ClassColored(unit, name) -- luacheck: ignore 212 (self unused; WoW method convention)
	local _, classFile = UnitClass(unit)
	local color = classFile and C_ClassColor.GetClassColor(classFile)
	return color and color:WrapTextInColorCode(name) or name
end

function AutoPIExtended:_UpdateTargetFrame()
	if not self.db then return end
	if not self.db.show_target_frame then
		if self.targetFrame then self.targetFrame:Hide() end
		return
	end

	local f = self:_EnsureTargetFrame()
	f:Show()

	local target = self._piTarget
	if target and target ~= "" then
		-- Class-color the name once the client knows the unit's class; until then
		-- (or if the name doesn't resolve as a unit) keep the default font color.
		f.name:SetText(self:_ClassColored(target, target))
	else
		f.name:SetText("|cff888888(focus / default)|r")
	end

	-- Keep the icon button's target in sync (SecureActionButtonTemplate handles the actual targeting)
	if f.iconBtn and not InCombatLockdown() then
		f.iconBtn:SetAttribute("unit", target or "")
	end

	local conf = self._piConfidence
	if conf == "preferred" then
		f.conf:SetText("|cff66ccffpreferred player|r")
	elseif conf == "link" then
		f.conf:SetText("|cffcc99ffPsychic Link" .. (target and "" or ": no target left") .. "|r")
	elseif conf then
		local color = (conf == "HIGH" and "ff44ff44") or (conf == "MED" and "ffffcc33") or "ffff6644"
		local delta = self._piDelta and ("  (Δ%.3f)"):format(self._piDelta) or ""
		f.conf:SetText(("confidence: |c%s%s|r%s"):format(color, conf, delta))
	else
		f.conf:SetText("")
	end

	-- Scan progress: how many group members have been successfully inspected
	if f.scan then
		local total, scanned = 0, 0
		for unit in unit_iter() do
			if unit and UnitExists(unit) and not UnitIsUnit(unit, "player") and UnitIsConnected(unit) then
				total = total + 1
				local guid = UnitGUID(unit)
				local entry = guid and self.group_cache and self.group_cache[guid]
				if entry and entry.spec and entry.spec > 0 then
					scanned = scanned + 1
				end
			end
		end
		if total > 0 then
			local link = self:_LinkStatus()
			f.scan:SetText("|cff888888scan " .. scanned .. "/" .. total .. (link and ("  " .. link) or "") .. "|r")
		else
			f.scan:SetText("")
		end
	end
end

function AutoPIExtended:ToggleTargetFrame()
	self.db.show_target_frame = not self.db.show_target_frame
	self:_UpdateTargetFrame()
	print("AutoPIExtended: PI target box " .. (self.db.show_target_frame and "shown" or "hidden"))
end


SLASH_AUTOPIEXTENDED1 = "/autopie"
SLASH_AUTOPIEXTENDED2 = "/apie"
SlashCmdList.AUTOPIEXTENDED = function(msg)
	if not AutoPIExtended.db then return end -- inactive (non-priest)
	msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$","")
	if msg == "debug print" or msg == "debug chat" then
		AutoPIExtended:PrintDebugScores()
		return
	end
	if msg == "debug" then
		AutoPIExtended:ToggleDebugWindow()
		return
	end
	if msg == "hud" or msg == "box" then
		AutoPIExtended:ToggleTargetFrame()
		return
	end
	-- default: open settings
	if AutoPIExtended.settingsCategoryID then
		Settings.OpenToCategory(AutoPIExtended.settingsCategoryID)
	elseif AutoPIExtended.panel_main and AutoPIExtended.panel_main.name then
		Settings.OpenToCategory(AutoPIExtended.panel_main.name)
	end
end