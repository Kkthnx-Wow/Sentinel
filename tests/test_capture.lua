package.path = "tests/?.lua;" .. package.path
local T = require("support")
local eq = T.eq

local function freshCapture()
	local env = T.newEnv()
	local ns = {}
	T.loadBase(ns)
	T.load(ns, "Core/Capture.lua")
	return ns, env
end

print("capture")

T.case("installs the handler and blocks other addons from replacing it", function()
	local _, env = freshCapture()
	eq(type(env.handler), "function", "handler")
	_G.seterrorhandler(function() end)
	eq(env.handler ~= nil, true, "handler untouched")
end)

T.case("stores a new error and announces it as new", function()
	local ns, env = freshCapture()
	env.handler("Interface/AddOns/Foo/Bar.lua:10: boom")
	eq(ns.DB.Count(), 1, "stored")
	local e = ns.DB.errors[1]
	eq(e.counter, 1, "counter")
	eq(e.stack, "stack", "stack")
	eq(env.events[#env.events].name, "Sentinel.ErrorCaptured", "event")
	eq(env.events[#env.events].args[2], true, "isNew")
end)

T.case("a repeat bumps the counter instead of adding a row", function()
	local ns, env = freshCapture()
	env.handler("same")
	env.clock = env.clock + 1
	env.handler("same")
	eq(ns.DB.Count(), 1, "rows")
	eq(ns.DB.errors[1].counter, 2, "counter")
	eq(env.events[#env.events].args[2], false, "isNew")
end)

T.case("a local fault matching a received report gets its own local row", function()
	local ns, env = freshCapture()
	ns.DB.Store({ message = "shared", session = ns.DB.GetSessionId(), source = "Peer-Realm", counter = 3 })
	env.handler("shared")
	eq(ns.DB.Count(), 2, "rows")
	eq(ns.DB.SessionCount(), 1, "local session rows")
	eq(ns.DB.errors[1].counter, 3, "received row untouched")
	eq(ns.DB.errors[2].source, nil, "new row is local")
end)

T.case("a stored row with no time stamp does not fault the repeat path", function()
	local ns, env = freshCapture()
	ns.DB.Store({ message = "legacy", session = ns.DB.GetSessionId(), counter = 1 })
	env.handler("legacy")
	eq(ns.DB.errors[1].counter, 2, "counter")
	eq(type(ns.DB.errors[1].time), "number", "time restamped")
	for _, line in ipairs(env.printed) do
		eq(line:find("attempt to"), nil, "no fault printed")
	end
end)

T.case("flood protection stops capture and reports it once", function()
	local ns, env = freshCapture()
	for i = 1, 40 do
		env.handler("flood " .. i)
	end
	eq(ns.DB.Count() <= ns.ERRORS_PER_SEC_BEFORE_THROTTLE, true, "stored within bucket")
	eq(ns.State.paused, true, "paused flag")
	env.clock = env.clock + 5
	env.handler("after the storm")
	eq(ns.State.paused, false, "resumed")
end)

T.case("pause setting drops new errors", function()
	local ns, env = freshCapture()
	ns.DB.config.capturePaused = true
	env.handler("ignored")
	eq(ns.DB.Count(), 0, "stored")
end)

T.case("a fault inside the store step does not wedge later captures", function()
	local ns, env = freshCapture()
	local realStore = ns.DB.Store
	ns.DB.Store = function()
		error("boom")
	end
	env.handler("first")
	ns.DB.Store = realStore
	env.clock = env.clock + 1
	env.handler("second")
	eq(ns.DB.Count(), 1, "second error stored")
end)

T.case("without an error height the trace still starts at the faulting function", function()
	local env = T.newEnv()
	-- The harness measures height from the real Lua stack, and debugstack(1) is the
	-- function that called debugstack.
	_G.debugstack = function(level)
		local info = debug.getinfo(level + 1, "Sl")
		return info and (info.short_src .. ":" .. info.currentline) or "none"
	end
	local ns = {}
	T.loadBase(ns)
	T.load(ns, "Core/Capture.lua")
	local faultLine
	local function faultSite()
		faultLine = debug.getinfo(1, "l").currentline + 1
		env.handler("boom")
	end
	faultSite()
	local stack = ns.DB.errors[1].stack
	eq(stack:match("test_capture%.lua:(%d+)$"), tostring(faultLine), "stack starts at the fault, not inside the capture path: " .. stack)
end)

T.case("oversized stack and locals are capped on whole lines", function()
	local env = T.newEnv()
	local line = ("x"):rep(99) .. "\n"
	_G.debugstack = function()
		return line:rep(500)
	end
	_G.debuglocals = function()
		return ("y"):rep(20000)
	end
	local ns = {}
	T.loadBase(ns)
	T.load(ns, "Core/Capture.lua")
	env.handler("big")
	local e = ns.DB.errors[1]
	assert(#e.stack <= ns.MAX_BLOCK_BYTES + 4, "stack capped: " .. #e.stack)
	eq(e.stack:sub(-4), "\n...", "marker")
	eq((#e.stack - 4) % 100, 99, "cut on a line break")
	assert(#e.locals <= ns.MAX_BLOCK_BYTES + 4, "locals capped: " .. #e.locals)
end)

T.case("a subscriber fault is stored once and never re-dispatched", function()
	local ns, env = freshCapture()
	-- securecallfunction hands a subscriber's error straight back to the error handler.
	local dispatches = 0
	_G.EventRegistry.TriggerEvent = function()
		dispatches = dispatches + 1
		env.handler("Interface/AddOns/Sentinel/UI/MainFrame.lua:1: subscriber broke")
	end
	env.handler("first")
	eq(dispatches, 1, "dispatched once")
	eq(ns.DB.Count(), 2, "both errors stored")
	eq(ns.State.paused, false, "flood protection not tripped")
	env.clock = env.clock + 1
	env.handler("second")
	eq(dispatches, 2, "later errors still dispatch")
end)

T.case("each blocked function from one addon is reported, repeats are not", function()
	local env = T.newEnv()
	local onEvent
	_G.CreateFrame = function()
		return setmetatable({
			SetScript = function(_, _, fn)
				onEvent = fn
			end,
		}, { __index = function() return function() end end })
	end
	local ns = {}
	T.loadBase(ns)
	T.load(ns, "Core/Capture.lua")
	onEvent(nil, "ADDON_ACTION_BLOCKED", "Foo", "CastSpellByName()")
	env.clock = env.clock + 1
	onEvent(nil, "ADDON_ACTION_BLOCKED", "Foo", "CastSpellByName()")
	onEvent(nil, "ADDON_ACTION_BLOCKED", "Foo", "TargetUnit()")
	eq(ns.DB.Count(), 2, "one row per addon and function")
end)

T.case("a secret message is stored under a placeholder named by its call site", function()
	local env = T.newEnv()
	local secret = setmetatable({}, { __tostring = function() error("tostring on a secret") end })
	_G.issecretvalue = function(v)
		return v == secret
	end
	local site = 'Interface/AddOns/Foo/Bar.lua:12: in function <Interface/AddOns/Foo/Bar.lua:10>'
	-- Capture caches debugstack at load, so the stub reads the trace from a variable.
	local trace = site .. "\n[C]: ?\n"
	_G.debugstack = function()
		return trace
	end
	local ns = {}
	T.loadBase(ns)
	T.load(ns, "Core/Capture.lua")
	env.handler(secret)
	env.clock = env.clock + 1
	env.handler(secret)
	eq(ns.DB.Count(), 1, "repeats from one site merge")
	local e = ns.DB.errors[1]
	eq(e.message, "<secret error message> at " .. site, "placeholder names the site")
	eq(e.counter, 2, "counter")
	eq(e.stack, site .. "\n[C]: ?\n", "stack kept")
	trace = "Interface/AddOns/Baz/Qux.lua:3: in main chunk\n"
	env.clock = env.clock + 1
	env.handler(secret)
	eq(ns.DB.Count(), 2, "another site gets its own row")
end)

T.case("a message whose tostring throws is stored as unprintable", function()
	local ns, env = freshCapture()
	env.handler(setmetatable({}, { __tostring = function() error("bad tostring") end }))
	eq(ns.DB.errors[1].message, "<unprintable error message>", "placeholder")
end)

T.case("a throwing dispatch is reported and does not block later dispatches", function()
	local _, env = freshCapture()
	local calls = 0
	_G.EventRegistry.TriggerEvent = function()
		calls = calls + 1
		error("dispatch broke")
	end
	env.handler("first")
	env.clock = env.clock + 1
	env.handler("second")
	eq(calls, 2, "second error still dispatched")
	eq(env.printed[1]:find("dispatch broke") ~= nil, true, "fault printed")
end)

T.case("a grabber that owns the handler is disabled and reported", function()
	local env = T.newEnv()
	env.loadedAddOns["!BugGrabber"] = true
	-- The grabber loaded first and blanked seterrorhandler.
	_G.seterrorhandler = function() end
	local ns = {}
	T.loadBase(ns)
	T.load(ns, "Core/Capture.lua")
	eq(ns.State.handlerBlocked, true, "handler blocked")
	eq(ns.State.rivalGrabbers[1], "!BugGrabber", "rival named")
	eq(env.disabledAddOns[1], "!BugGrabber", "disabled for next load")
end)

T.case("a clean install owns the handler and names no rival", function()
	local ns = freshCapture()
	eq(ns.State.handlerBlocked, false, "handler owned")
	eq(ns.State.rivalGrabbers, nil, "no rivals")
end)

T.case("a grabber that loaded but did not take the handler is left enabled", function()
	local env = T.newEnv()
	env.loadedAddOns["!Swatter"] = true
	local ns = {}
	T.loadBase(ns)
	T.load(ns, "Core/Capture.lua")
	eq(ns.State.handlerBlocked, false, "handler owned")
	eq(#env.disabledAddOns, 0, "nothing disabled")
end)

T.finish()
