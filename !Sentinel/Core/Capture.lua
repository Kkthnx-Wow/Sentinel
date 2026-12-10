-- Sentinel: Capture.lua
-- The error-capture engine. It takes over the error handler as early as it can
-- (this file loads near the top of the list), reads the call stack and locals for
-- each fault, and flood-protects so a spamming addon can't tank the frame rate.
-- Error messages can be Secret Values, so we guard those before ever calling
-- tostring on them. Lua warnings arrive as plain text and need no such guard.

local _, ns = ...
local DB = ns.DB
local L = ns.L

local G = ns.G
local issecretvalue = G.issecretvalue
local GetTime = G.GetTime
local time = G.time
local tostring = tostring
local wipe = wipe

-- Hot-path upvalues for the capture path, which can get bursty.
local State = ns.State
local MAX_PER_SEC = ns.ERRORS_PER_SEC_BEFORE_THROTTLE

-----------------------------------------------------------------------
-- Walk the call stack back to the frame where the error actually happened, so
-- the reported trace starts at the real fault site and not inside our handler.
-----------------------------------------------------------------------
local resolveErrorStack
-- Stack height when the client entered captureError. The faulting function is the
-- frame that called the handler, so it sits exactly one level past captureError.
local handlerHeight
local GetCallstackHeight = GetCallstackHeight
do
	local GetErrorCallstackHeight = GetErrorCallstackHeight
	local debugstack = debugstack
	function resolveErrorStack()
		local height = GetCallstackHeight()
		local errorCallStackHeight = GetErrorCallstackHeight()
		if errorCallStackHeight then
			local debugStackLevel = height - (errorCallStackHeight - 1)
			if debugStackLevel >= 1 then
				return debugstack(debugStackLevel), debugStackLevel
			end
		end
		-- The client sometimes reports no error height. A fixed offset breaks whenever
		-- the capture path changes shape, so measure from the handler's entry height.
		local level = height - handlerHeight + 2
		return debugstack(level), level
	end
end

-- The second argument is skipFunctionsAndUserdata. Passing true drops function and
-- userdata locals, which matches Blizzard's own handler and keeps the dump small.
local function resolveErrorLocals(level)
	return debuglocals(level, true)
end

-----------------------------------------------------------------------
-- The error handler
-----------------------------------------------------------------------
local msgsAllowed = MAX_PER_SEC
local msgsAllowedLastTime = GetTime()
local lastWarningTime = 0

-- How long the paused state keeps reporting after the last dropped error. The token
-- bucket refills within a tenth of a second, so without a hold the status line and
-- tooltip could never actually show it. It is refreshed on every dropped error, so it
-- only expires once the storm has genuinely stopped.
local FLOOD_PAUSE_HOLD = 5

-- Flood protection is momentary, so the raw State.paused flag is not safe to read from
-- status displays: it is only cleared by the next captured error, which may never come,
-- leaving "paused (flood protection)" showing for the rest of the session. Everything
-- that reports the pause asks this instead, and the flag clears itself once it expires.
function ns.IsFloodPaused()
	local untilTime = State.floodResumeAt
	if untilTime and GetTime() < untilTime then
		return true
	end
	if untilTime then
		-- The hold has lapsed, so stop reporting a pause and let the warning gate reset.
		State.floodResumeAt = nil
		State.paused = false
	end
	return false
end

-- True while subscribers are being notified (see the end of captureError).
local dispatching = false

local MAX_COUNTER = ns.MAX_COUNTER

local capBlock = ns.CapBlock

-- Stack and locals can embed Secret Values too. Store readable placeholders instead
-- of opaque values in SavedVariables.
local function captureStackLocals()
	local stack, level = resolveErrorStack()
	stack = stack or "debugstack returned nil."
	local locals = resolveErrorLocals(level) or "debuglocals returned nil."
	if issecretvalue(stack) then
		stack = "<secret stack>"
	end
	if issecretvalue(locals) then
		locals = "<secret locals>"
	end
	return capBlock(stack), capBlock(locals)
end

-- Every secret message reads the same placeholder, so on its own it would fold every
-- unrelated secret error into one row. The first stack line names the call site, which
-- keeps errors from different places apart while repeats of one still merge.
local SECRET_MESSAGE = "<secret error message>"
local function secretMessageAt(stack)
	local site = type(stack) == "string" and stack:match("^%s*([^\n]-)%s*\n") or nil
	if site and site ~= "" then
		return SECRET_MESSAGE .. " at " .. site
	end
	return SECRET_MESSAGE
end

-- The actual store and dedupe work. Runs inside pcall (see captureError), so a fault
-- in here can never wedge capture. Returns the stored error object and whether it was
-- genuinely new.
local function storeError(errorMessage, isSimple, session, isSecret)
	-- Captured here, at the same depth as below, so the stack level math still holds.
	local stack, locals
	if isSecret and not isSimple then
		stack, locals = captureStackLocals()
		errorMessage = secretMessageAt(stack)
	end
	local errorObject, index = DB.FetchByMessage(errorMessage)
	local isNew = not errorObject

	if isNew then
		-- A brand new error. Store the bare object first, then enrich it. If
		-- fetching the stack itself errors we still keep the message.
		errorObject = {
			message = errorMessage,
			session = session,
			time = time(),
			counter = 1,
		}
		DB.Store(errorObject)
		if stack then
			errorObject.stack, errorObject.locals = stack, locals
		elseif not isSimple then
			errorObject.stack, errorObject.locals = captureStackLocals()
		end
	else
		-- A repeat. Bump the counter, re-stamp time and stack if it is from an older
		-- session or hasn't fired in a while, and float it to the end of the list.
		errorObject.counter = (errorObject.counter or 1) + 1
		if errorObject.counter > MAX_COUNTER then
			errorObject.counter = MAX_COUNTER
		end
		if errorObject.session ~= session then
			DB.Remove(index)
			DB.Store(errorObject)
			errorObject.session = session
			errorObject.time = time()
			if stack then
				errorObject.stack, errorObject.locals = stack, locals
			elseif not isSimple then
				errorObject.stack, errorObject.locals = captureStackLocals()
			end
		else
			local now = time()
			local elapsed = now - (errorObject.time or 0)
			errorObject.time = now
			if elapsed > 10 then
				DB.Remove(index)
				DB.Store(errorObject)
			end
			-- Refresh stack/locals on repeats idle more than two minutes so recurring
			-- errors don't keep a stale trace from the first occurrence.
			if elapsed > 120 then
				if stack then
					errorObject.stack, errorObject.locals = stack, locals
				elseif not isSimple then
					errorObject.stack, errorObject.locals = captureStackLocals()
				end
			end
		end
	end

	return errorObject, isNew
end

local function captureError(errorMessage, isSimple)
	-- Recorded first, while this is still the frame directly above the fault.
	handlerHeight = GetCallstackHeight()
	if DB.config.capturePaused then
		return
	end

	-- Flood protection. Refill a token bucket over time, and if we run dry we stop
	-- capturing until the storm passes. That keeps our CPU off the render path.
	local now = GetTime()
	msgsAllowed = msgsAllowed + (now - msgsAllowedLastTime) * MAX_PER_SEC
	msgsAllowedLastTime = now
	if msgsAllowed < 1 then
		-- Refresh the reporting window on every dropped error, so the status line and
		-- tooltip keep showing the pause for as long as the storm lasts.
		State.floodResumeAt = now + FLOOD_PAUSE_HOLD
		if not State.paused then
			State.paused = true
			if now > lastWarningTime + 10 then
				ns.Print(L["Capture paused: too many errors per second. Fix or disable the failing addon."])
				lastWarningTime = now
			end
		end
		return
	end
	State.paused = false
	if msgsAllowed > MAX_PER_SEC then
		msgsAllowed = MAX_PER_SEC
	end
	msgsAllowed = msgsAllowed - 1

	-- The message can be a Secret Value, which tainted code may not compare, read or
	-- tostring. issecretvalue is the only safe first touch (it is false for nil). The
	-- error is still counted, listed and alerted under a placeholder, and the stack can
	-- still name the culprit addon. This is the addon's Secret boundary, and everything
	-- stored from here on is a plain string.
	local isSecret = issecretvalue(errorMessage)
	if isSecret then
		errorMessage = SECRET_MESSAGE
	elseif type(errorMessage) ~= "string" then
		-- error() accepts any value, and a table's __tostring can itself throw or return
		-- a secret, so the conversion is guarded the same way.
		local ok, text = pcall(tostring, errorMessage)
		if not ok or issecretvalue(text) or type(text) ~= "string" then
			text = "<unprintable error message>"
		end
		errorMessage = text
	end

	local session = DB.GetSessionId()

	-- pcall catches its own faults without calling the error handler, so a bug in the
	-- store path is reported once and can never loop back through here.
	local ok, errorObject, isNew = pcall(storeError, errorMessage, isSimple, session, isSecret)
	if not ok then
		-- errorObject holds the pcall error message here.
		ns.Print(errorObject)
		return
	end

	if isNew then
		State.hadNewErrorThisLoad = true
	end

	-- Notify displays (window and minimap) without coupling to them. isNew lets the
	-- alert handler in Core.lua sound and announce only for genuinely new errors.
	--
	-- EventRegistry runs each subscriber through securecallfunction, which hands a
	-- subscriber's fault straight back to this handler instead of raising it here. That
	-- fault is still stored above, but it must not dispatch again, or a broken display
	-- would re-enter itself until flood protection tripped.
	if dispatching then
		return
	end
	-- pcall so a throw can never leave dispatching stuck true, which would stop every
	-- later window and badge refresh for the rest of the session.
	dispatching = true
	local dispatched, dispatchError = pcall(EventRegistry.TriggerEvent, EventRegistry, "Sentinel.ErrorCaptured", errorObject, isNew)
	dispatching = false
	if not dispatched then
		ns.Print(dispatchError)
	end
end

-----------------------------------------------------------------------
-- Event capture for taint and blocked actions, plus Lua warnings
-----------------------------------------------------------------------
local events = {}

do
	local badAddons = {}
	local badAddonCount = 0
	local MAX_BAD_ADDONS = 64
	function events.ADDON_ACTION_FORBIDDEN(event, addonName, addonFunc)
		-- Blocked-action (taint) events are a different class from real Lua errors and
		-- are often just noise from other addons. When the option is off we ignore them
		-- entirely, no capture, no alert, no storage. The flag is read live from DB.config.
		if not DB.config.captureTaint then
			return
		end
		local name = addonName or "<name>"
		local func = addonFunc or "<func>"
		-- Report each addon and function pair once, since these can fire every frame and
		-- would otherwise drain the flood budget meant for real Lua errors. Keying on the
		-- pair keeps a second, different blocked call from the same addon visible.
		local key = name .. "\0" .. func
		if not badAddons[key] then
			-- Bound the map so a long session of unique offenders can't grow forever.
			if badAddonCount >= MAX_BAD_ADDONS then
				wipe(badAddons)
				badAddonCount = 0
			end
			badAddons[key] = true
			badAddonCount = badAddonCount + 1
			-- Stored in English like every Lua error, so the culprit parser in Format.lua
			-- and the dedupe key work the same on every client language.
			captureError(("[%s] AddOn '%s' tried to call the protected function '%s'."):format(event, name, func), true)
		end
	end
	events.ADDON_ACTION_BLOCKED = events.ADDON_ACTION_FORBIDDEN
end

function events.MACRO_ACTION_FORBIDDEN(_, addonFunc)
	if not DB.config.captureTaint then
		return
	end
	captureError(("Macro tried to call the protected function '%s'."):format(addonFunc or "<func>"), true)
end
events.MACRO_ACTION_BLOCKED = events.MACRO_ACTION_FORBIDDEN

-- Both clients declare the warning payload as a plain string that is never secret, and
-- the default ScriptErrorsFrame also treats it as normal text.
function events.LUA_WARNING(_, warningText)
	captureError("LUA_WARNING: " .. tostring(warningText or ""), true)
end

do
	local frame = CreateFrame("Frame")
	frame:SetScript("OnEvent", function(_, event, ...)
		local handler = events[event]
		if handler then
			handler(event, ...)
		end
	end)
	frame:RegisterEvent("ADDON_ACTION_BLOCKED")
	frame:RegisterEvent("ADDON_ACTION_FORBIDDEN")
	frame:RegisterEvent("MACRO_ACTION_BLOCKED")
	frame:RegisterEvent("MACRO_ACTION_FORBIDDEN")
	frame:RegisterEvent("LUA_WARNING")

	-- Stop the default UI from showing the blocked-action popup and tooltip, since the
	-- window now holds that information. Both target clients route these through
	-- Blizzard_Game's GameEvent handlers (UIParent no longer registers them), and
	-- UnregisterInternalEvent ignores an event it never registered. The pcall covers
	-- a future client that renames or removes the helper. With blocked-action capture
	-- turned off the game keeps its own popup, so a blocked call is never silent. The
	-- choice is read once here, so changing the option takes effect on the next reload.
	local GameEvent = _G.GameEvent
	if DB.config.captureTaint and GameEvent and GameEvent.UnregisterInternalEvent then
		for _, event in ipairs({ "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN", "MACRO_ACTION_BLOCKED", "MACRO_ACTION_FORBIDDEN" }) do
			pcall(GameEvent.UnregisterInternalEvent, event)
		end
	end
	if ScriptErrorsFrame then
		ScriptErrorsFrame:UnregisterEvent("LUA_WARNING")
	end
end

-----------------------------------------------------------------------
-- Install our handler and prevent anyone else from replacing it.
-----------------------------------------------------------------------
seterrorhandler(captureError)
-- A grabber that loaded first may already have blanked seterrorhandler, leaving the
-- call above as a silent no-op. Core.lua reports that at login.
State.handlerBlocked = geterrorhandler() ~= captureError
-- Replacing the global is deliberate. It taints that one key, but there is no hook that
-- keeps a later addon from taking the handler, and only one handler can be live.
_G.seterrorhandler = function() end

-----------------------------------------------------------------------
-- Only one addon can own the error handler. When a known grabber loaded first and kept
-- it, that grabber is disabled for the next load and login names it, so the change is
-- never silent. A grabber that is installed but did not take the handler is left alone.
-----------------------------------------------------------------------
if State.handlerBlocked then
	local OTHER_GRABBERS = { "!BugGrabber", "!BaudErrorFrame", "!Swatter", "!ImprovedErrorFrame" }
	for _, name in ipairs(OTHER_GRABBERS) do
		if C_AddOns.IsAddOnLoaded(name) then
			C_AddOns.DisableAddOn(name)
			State.rivalGrabbers = State.rivalGrabbers or {}
			State.rivalGrabbers[#State.rivalGrabbers + 1] = name
		end
	end
end
