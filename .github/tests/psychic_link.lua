-- Psychic Link self-check: runs several simulated priest clients against a fake
-- WoW API. From the repo root: lua5.1 .github/tests/psychic_link.lua

local clients, clock, lockdown, chat = {}, 0, false, {}

local roster = { -- every group member; DPS specs: 63 Fire, 265 Affliction, 259 Assassination
	{ guid = "Player-1-A", name = "Anna" }, { guid = "Player-1-B", name = "Beth" },
	{ guid = "Player-1-C", name = "Cora" },
	{ guid = "Player-1-D1", name = "Mage", spec = 63 },
	{ guid = "Player-1-D2", name = "Lock", spec = 265 },
	{ guid = "Player-1-D3", name = "Rogue", spec = 259 },
}

local function stub() end
local function newClient(index, version)
	local me, timers, env = roster[index], {}, {}
	local function unit(u)
		if u == "player" then return me end
		local n = u:match("^raid(%d+)$")
		if n then return roster[tonumber(n)] end
		for _, m in ipairs(roster) do if m.name == u then return m end end
	end
	local function timer(delay, fn)
		local t = { at = clock + delay, fn = fn }
		t.Cancel = function() t.dead = true end
		timers[#timers + 1] = t
		return t
	end
	for k, v in pairs({
		print = stub, issecretvalue = function() return false end,
		CreateFrame = function() return { SetScript = stub, RegisterEvent = stub, UnregisterEvent = stub } end,
		SlashCmdList = {}, LE_PARTY_CATEGORY_INSTANCE = 2, time = function() return clock end,
		GetTime = function() return clock end,
		IsInGroup = function(cat) return cat ~= 2 end, IsInRaid = function() return true end,
		IsInInstance = function() return true, "raid" end,
		GetNumGroupMembers = function() return #roster end,
		InCombatLockdown = function() return false end,
		UnitExists = function(u) return unit(u) ~= nil end,
		UnitIsConnected = function(u) return not unit(u).offline end,
		UnitGUID = function(u) return unit(u) and unit(u).guid end,
		UnitName = function(u) return unit(u) and unit(u).name end,
		UnitIsUnit = function(a, b) return unit(a) == unit(b) end,
		Ambiguate = function(n) return (n:gsub("%-.*", "")) end,
		GetSpecializationInfoByID = function() return nil, nil, nil, nil, "DAMAGER" end,
		GetMacroIndexByName = function() return 0 end, CreateMacro = stub, EditMacro = stub,
		SendChatMessage = function(text) chat[#chat + 1] = me.name .. ": " .. text end,
		C_Spell = { GetSpellName = function() return "Power Infusion" end },
		C_SpellBook = { IsSpellKnown = function() return true end },
		C_AddOns = { GetAddOnMetadata = function() return version end },
		C_Timer = { NewTimer = timer, After = timer, NewTicker = timer },
		C_ChatInfo = {
			RegisterAddonMessagePrefix = stub,
			InChatMessagingLockdown = function() return lockdown end,
			SendAddonMessage = function(prefix, text, channel)
				if lockdown then return 11 end
				assert(#text <= 255)
				for _, c in ipairs(clients) do
					c.addon:CHAT_MSG_ADDON("CHAT_MSG_ADDON", prefix, text, channel, me.name .. "-Realm")
				end
				return 0
			end,
		},
	}) do env[k] = v end
	setmetatable(env, { __index = _G })
	for _, file in ipairs({ "Core.lua", "PsychicLink.lua", "Options.lua" }) do
		setfenv(assert(loadfile(file)), env)()
	end

	local addon = env.AutoPIExtended
	addon.db = {}
	for k, v in pairs(addon.defaults) do addon.db[k] = v end
	addon.db.show_target_frame = false
	addon:_ResetCaches()
	addon:_LinkReset()
	for _, m in ipairs(roster) do
		if m.spec then
			addon:_UpsertGuidSpec(m.guid, m.name, m.spec)
			addon.group_cache[m.guid].ilvl = 300
		end
	end
	local client = { addon = addon, timers = timers }
	clients[#clients + 1] = client
	return addon
end

local function run(seconds)
	for _ = 1, seconds * 4 do
		clock = clock + 0.25
		for _, c in ipairs(clients) do
			for i = #c.timers, 1, -1 do
				local t = c.timers[i]
				if t.dead then
					table.remove(c.timers, i)
				elseif t.at <= clock then
					table.remove(c.timers, i)
					t.fn()
				end
			end
		end
	end
end

local function noOverlap(n)
	local seen, count = {}, 0
	for _, c in ipairs(clients) do
		local t = c.addon._piTarget
		if t then
			assert(not seen[t], "two priests share " .. t)
			seen[t], count = true, count + 1
		end
	end
	assert(count == n, ("expected %d targets, got %d"):format(n, count))
end

-- Solo: unchanged behavior, announces its own target
local a = newClient(1, "12.1.7.9")
a:_LinkRoster() a:rewriteMacro()
assert(a._piTarget == "Lock")
a:_AnnounceWinner()
assert(chat[1]:find("Anna: AutoPI Extended: PI → Lock", 1, true), chat[1])

-- Newest version coordinates (12.1.7.46 beats 12.1.7.9), and only it announces
chat = {}
local b = newClient(2, "12.1.7.46")
local c = newClient(3, "12.1.7.9")
for _, x in ipairs({ b, c }) do x:_LinkRoster() x:rewriteMacro() end
run(40)
assert(b:_IsCoordinator() and not a:_IsCoordinator() and not c:_IsCoordinator())
noOverlap(3)
assert(#chat == 1 and chat[1]:find("^Beth:"), table.concat(chat, "\n"))

-- Every client knows everyone's target (HUD tooltip), not just its own
local rows = {}
local env = getfenv(a._LinkTooltip)
env.UnitClass = stub
env.GameTooltip = { SetOwner = stub, SetText = stub, Show = stub,
	AddDoubleLine = function(_, left, right) rows[#rows + 1] = left .. "=" .. right end }
a:_LinkTooltip({})
assert(table.concat(rows, ";") == ("Anna=%s;Beth (leads)=%s;Cora=%s"):format(a._piTarget, b._piTarget, c._piTarget),
	table.concat(rows, ";"))

-- A manual pick is kept, announced as manual, and everyone else moves around it
chat = {}
c.db.playerslist = "Lock"
c:rewriteMacro()
run(40)
assert(c._piTarget == "Lock")
noOverlap(3)
assert(#chat == 1 and chat[1]:find("Cora → Lock (manual)", 1, true), table.concat(chat, "\n"))

-- Messages blocked: a change waits, nobody reshuffles, then it syncs
lockdown = true
local before = a._piTarget
c.db.playerslist = before
c:rewriteMacro()
run(20)
assert(a._piTarget == before)
lockdown = false
for _, x in ipairs({ a, b, c }) do x:ADDON_RESTRICTION_STATE_CHANGED() end
run(20)
assert(c._piTarget == before)
noOverlap(3)

-- Coordinator drops offline: the others agree on exactly one replacement
c.db.playerslist = ""
c:rewriteMacro()
run(20)
roster[2].offline = true
table.remove(clients, 2)
for _, x in ipairs({ a, c }) do x:_LinkRoster() x:rewriteMacro() end
run(20)
assert(a:_IsCoordinator() ~= c:_IsCoordinator(), "equal versions must tie-break to one coordinator")
noOverlap(2)

-- Turning the feature off leaves the other priest solo
c.db.psychic_link = false
c:_LinkToggled(false)
assert(not a:_IsLinked() and not c:_IsLinked())

print("psychic_link: ok")
