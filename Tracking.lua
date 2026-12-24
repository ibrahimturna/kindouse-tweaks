-- Kindouse Tweaks: gathering
-- Keeps Find Herbs or Find Minerals on (the game only allows one of them at a
-- time, so ticking one setting unticks the other). The game drops tracking when
-- you die, and it can also go at a loading screen, when another tracking spell
-- replaces it or when it is clicked off.
--
-- Nothing polls. MINIMAP_UPDATE_TRACKING fires whenever tracking changes,
-- whatever the cause, and a few more events say when it can be cast again
-- (alive, out of combat, landed ...). Each only schedules one short check;
-- a timer repeats it just while a cast is being confirmed or waited for.
--
-- If the game ignores the casts made from the timer, the cast is made inside
-- your next key press instead, which the game trusts more.

local ADDON, ns = ...

-- spell IDs, so it works in every language (both ranks the game lists)
local KINDS = {
	{ key = "trackHerbs", other = "trackMinerals", spells = { [2383] = true, [8387] = true } },
	{ key = "trackMinerals", other = "trackHerbs", spells = { [2580] = true, [8388] = true } },
}
local GLOBAL_COOLDOWN = 61304 -- the game's own spell ID for it

local DELAY = 1       -- seconds from an event to the check (death, zoning settle first)
local RETRY = 2       -- seconds until a cast is confirmed, or tried again
local MAX_TRIES = 3   -- from the timer, and again from key presses

local pending, tries = false, 0
local byKey = false   -- the timer was ignored: cast on key presses until a reload
local gaveUp = false  -- out of tries: wait for the next event
local refused = false -- blocked even on a key press: off until a reload
local last = {}       -- tracking spells that were on at the previous check
local override        -- another tracking spell the player switched to
local attempt         -- { name, spellID, at, key, reason }: the cast being confirmed
local failedAt        -- when a failure was last reported

local f = CreateFrame("Frame")
local keys            -- listens for key presses; only shown while one is waited for

local function Wanted()
	for _, kind in ipairs(KINDS) do
		if ns.Get(kind.key) then return kind end
	end
end

local function OnGlobalCooldown()
	local info = C_Spell and C_Spell.GetSpellCooldown and C_Spell.GetSpellCooldown(GLOBAL_COOLDOWN)
	if not info then return false end
	local start, duration = info.startTime, info.duration
	if issecretvalue and (issecretvalue(start) or issecretvalue(duration)) then return false end
	return start and duration and duration > 0 and start + duration > GetTime()
end

-- Reason not to cast now, or nil. Casting could break stealth or a druid's or
-- shaman's form, or cut off another cast, so it waits instead.
local function Busy()
	if UnitIsDeadOrGhost("player") or InCombatLockdown() then return "wait" end
	if UnitOnTaxi("player") or IsStealthed() then return "wait" end
	local _, class = UnitClass("player")
	if (class == "DRUID" or class == "SHAMAN") and (GetShapeshiftForm() or 0) > 0 then return "wait" end
	local cast, channel = UnitCastingInfo("player"), UnitChannelInfo("player")
	if issecretvalue and (issecretvalue(cast) or issecretvalue(channel)) then return "casting" end
	if cast or channel or OnGlobalCooldown() then return "casting" end
end

-- on: active tracking spells; entry: the ticked one, if this character knows it
local function Scan()
	local on, entry = {}, nil
	local kind = Wanted()
	for index = 1, C_Minimap.GetNumTrackingTypes() do
		local info = C_Minimap.GetTrackingInfo(index)
		if info and info.spellID then
			if info.active then on[info.spellID] = true end
			if kind and kind.spells[info.spellID] and (not entry or info.active) then
				entry = { index = index, active = info.active, name = info.name, spellID = info.spellID }
			end
		end
	end
	return on, entry
end

-- When ours went off as another tracking spell came on, the player cast that
-- one: leave it alone until it is off again.
local function Learn(on)
	local ours = Wanted().spells
	local lost, came = false, nil
	for spellID in pairs(last) do
		if ours[spellID] and not on[spellID] then lost = true end
	end
	for spellID in pairs(on) do
		if ours[spellID] then
			lost = false
		elseif not last[spellID] then
			came = spellID
		end
	end
	if lost and came then override = came end
	if override and not on[override] then override = nil end
	last = on
end

-- ends the current attempt, and says so in chat if the tracking did come on
local function Confirm(on)
	f:UnregisterEvent("UI_ERROR_MESSAGE")
	if on[attempt.spellID] then
		ns.Print("switched " .. attempt.name .. " on.")
		tries, attempt = 0, nil
	end
end

-- out of tries: say so with the game's own error text, at most once a minute
local function ReportFailure(name, reason)
	gaveUp = true
	if failedAt and GetTime() - failedAt < 60 then return end
	failedAt = GetTime()
	ns.Print("couldn't switch " .. name .. " on after " .. MAX_TRIES .. " tries"
		.. (byKey and " on key presses. " or ". ")
		.. (reason and ("The game said: " .. reason) or "The game gave no reason."))
end

local Schedule

local function Cast(entry, key)
	tries = tries + 1
	attempt = { name = entry.name, spellID = entry.spellID, at = GetTime(), key = key }
	f:RegisterEvent("UI_ERROR_MESSAGE")
	C_Minimap.SetTracking(entry.index, true)
	Schedule(RETRY)
end

----------------------------------------------------------------------
-- key press fallback
----------------------------------------------------------------------
-- never cast on these: chat, menus and modifiers on their own
local SKIP_KEYS = {
	ESCAPE = true, ENTER = true, NUMPADENTER = true, TAB = true, PRINTSCREEN = true,
	LSHIFT = true, RSHIFT = true, LCTRL = true, RCTRL = true, LALT = true, RALT = true,
	LMETA = true, RMETA = true, CAPSLOCK = true,
}
-- nor on keys bound to abilities: the global cooldown would eat the ability
local ABILITY = { "ACTIONBUTTON", "ACTIONBAR", "SHAPESHIFTBUTTON", "CLICK ", "SPELL ", "MACRO ", "ITEM ", "INTERACT" }

local function OnKey(self, key)
	if pending or attempt or SKIP_KEYS[key] then return end
	if IsShiftKeyDown() or IsControlKeyDown() or IsAltKeyDown() or GetCurrentKeyBoardFocus() then return end
	local action = GetBindingAction(key, true) or ""
	for _, text in ipairs(ABILITY) do
		if action:find(text, 1, true) then return end
	end
	if Busy() then return end
	self:Hide()
	local _, entry = Scan()
	if entry and not entry.active and not override then Cast(entry, true) end
end

-- The listener must pass every key on to the game. That is set first and
-- checked, and without it the listener is not used at all: it would swallow
-- the whole keyboard. (Only called out of combat, where it can be set.)
local function WaitForKey()
	if not keys then
		local frame = CreateFrame("Frame", nil, UIParent)
		frame:Hide()
		if not pcall(frame.SetPropagateKeyboardInput, frame, true) or not frame:GetPropagateKeyboardInput() then
			frame:EnableKeyboard(false)
			return false
		end
		frame:SetScript("OnKeyDown", OnKey)
		frame:EnableKeyboard(true)
		keys = frame
	end
	keys:Show()
	return true
end

local function StopKeys()
	if keys then keys:Hide() end
end

----------------------------------------------------------------------
-- the check
----------------------------------------------------------------------
local function Check()
	pending = false
	if refused or not Wanted() then
		attempt = nil
		f:UnregisterEvent("UI_ERROR_MESSAGE")
		StopKeys()
		return
	end
	-- confirmed even if you got into a fight meanwhile
	if attempt then Confirm((Scan())) end
	local busy = Busy()
	if busy then
		attempt = nil
		if busy == "casting" then Schedule(RETRY) end
		return -- otherwise an event says when it is over
	end
	local failed = attempt -- the last cast, when it didn't take
	attempt = nil
	local on, entry = Scan()
	Learn(on)
	if not entry or entry.active or override then
		tries, gaveUp = 0, false
		StopKeys()
		return
	end
	if gaveUp then return end
	if tries >= MAX_TRIES then
		local reason = failed and failed.reason
		if byKey or reason then
			ReportFailure(entry.name, reason)
			return
		end
		-- ignored without a word: use key presses from now on
		byKey, tries = true, 0
		ns.Print("the game ignored switching " .. entry.name .. " on " .. MAX_TRIES .. " times, so it will be done on your next key press.")
	end
	if not byKey then
		Cast(entry)
	elseif not WaitForKey() then
		ReportFailure(entry.name)
	end
end

function Schedule(delay)
	if pending then return end
	pending = true
	C_Timer.After(delay, Check)
end

for _, event in ipairs({
	"MINIMAP_UPDATE_TRACKING",                   -- tracking changed, whatever the cause
	"PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA",
	"PLAYER_DEAD", "PLAYER_ALIVE", "PLAYER_UNGHOST",
	"PLAYER_REGEN_ENABLED", "PLAYER_CONTROL_GAINED", -- fight over, flight path over
	"UPDATE_STEALTH", "UPDATE_SHAPESHIFT_FORM",
	"SKILL_LINES_CHANGED",                       -- profession learned
	"ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN",
}) do
	pcall(f.RegisterEvent, f, event)
end
f:SetScript("OnEvent", function(_, event, name, func)
	if event == "UI_ERROR_MESSAGE" then -- only listened to while a cast is confirmed
		if attempt and GetTime() - attempt.at < 1 and type(func) == "string"
			and not (issecretvalue and issecretvalue(func)) then
			attempt.reason = func
		end
		return
	end
	if event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
		if name ~= ADDON or type(func) ~= "string" or not func:find("SetTracking", 1, true) then return end
		if attempt and not attempt.key then
			-- refused from the timer: go straight to key presses
			byKey, tries, attempt = true, 0, nil
			ns.Print("the game doesn't let tracking switch on by itself, so it will be done on your next key press.")
		elseif not refused then
			refused = true
			ns.Print("the game refused to switch tracking on, so that is off until you reload.")
		end
		return
	end
	if refused or not Wanted() then return end
	if event == "PLAYER_DEAD" or event == "PLAYER_ENTERING_WORLD" then
		attempt = nil
		last, override = {}, nil -- what went off here wasn't the player's choice
	end
	if event ~= "MINIMAP_UPDATE_TRACKING" then tries, gaveUp = 0, false end
	Schedule(DELAY)
end)

----------------------------------------------------------------------
-- settings
----------------------------------------------------------------------
-- both could be ticked before they excluded each other: keep the last one used
ns.OnLoad(function()
	if ns.db.trackHerbs and ns.db.trackMinerals then
		ns.db[ns.db.trackingLast == "trackMinerals" and "trackHerbs" or "trackMinerals"] = false
	end
	ns.db.trackingLast, ns.db.trackingOneOnly = nil, nil
end)

local function Register(kind, spell, otherSpell)
	ns.Register({
		key = kind.key,
		category = "Gathering",
		new = true,
		label = "Keep " .. spell .. " on",
		tooltip = "Keeps " .. spell .. " on if your character knows it. It comes back by itself after dying, a loading screen or anything else that turns it off, as soon as you are alive, out of combat and not stealthed or shapeshifted. Untick this to turn tracking off yourself.\n\nThe game only allows one of the two at a time, so ticking this unticks " .. otherSpell .. ".",
		default = false,
		apply = function(enabled, isLogin)
			if isLogin then return end -- PLAYER_ENTERING_WORLD does it
			if not enabled then
				StopKeys()
				return
			end
			ns.Set(kind.other, false)
			last, override, attempt = {}, nil, nil
			tries, gaveUp = 0, false
			Schedule(0)
		end,
	})
end

Register(KINDS[1], "Find Herbs", "Find Minerals")
Register(KINDS[2], "Find Minerals", "Find Herbs")
