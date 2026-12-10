package.path = "tests/?.lua;" .. package.path
local T = require("support")
local eq = T.eq

local function freshFormat()
	local env = T.newEnv()
	local ns = {}
	T.loadBase(ns)
	T.load(ns, "Core/Format.lua")
	return ns, env
end

-- Text painted in one syntax colour, so tests can ask "what colour is this token".
local function painted(ns, key, text)
	return ns.SYNTAX[key].code .. text
end

print("format")

T.case("the culprit comes from the message, taint, blocked actions or the stack", function()
	local ns = freshFormat()
	local F = ns.Format
	eq(F.GetCulprit({ message = "Interface/AddOns/MyAddon/Core.lua:5: boom" }), "MyAddon", "message path")
	eq(F.GetCulprit({ message = "x.lua:1: secret test (execution tainted by 'Tainter')" }), "Tainter", "taint")
	eq(F.GetCulprit({ message = "x (execution tainted by '*** ForceTaint_Strong ***')" }), nil, "forced taint names nobody")
	eq(F.GetCulprit({ message = "[ADDON_ACTION_BLOCKED] AddOn 'Blocked' tried to call the protected function 'X()'." }), "Blocked", "blocked action")
	eq(F.GetCulprit({ message = '[string "print(1"]:1: x' }), "/run", "chat script")
	local viaStack = {
		message = "...terface/AddOns/Blizzard_Minimap/Minimap.lua:5: boom",
		stack = "[Interface/AddOns/Blizzard_Minimap/Minimap.lua]:5: in function <x>\n[Interface/AddOns/Hooker/Hook.lua]:9: in function 'Hook'",
	}
	eq(F.GetCulprit(viaStack), "Hooker", "first non-game frame in the stack")
	eq(F.GetCulprit({ message = "...terface/AddOns/Blizzard_Minimap/Minimap.lua:5: boom" }), nil, "game-only error has no culprit")
end)

T.case("game and engine frames are dimmed, addon frames show their owner", function()
	local ns = freshFormat()
	local text = ns.Format.FormatError({
		message = "Interface/AddOns/Owner/A.lua:1: boom",
		counter = 1,
		stack = "[Interface/AddOns/Owner/A.lua]:1: in function 'Run'\n[C]: in function 'pcall'\n[Interface/AddOns/Blizzard_X/B.lua]:2: in function <x>",
	})
	assert(text:find(painted(ns, "addon", "Owner") .. "|r", 1, true), "owner painted gold")
	assert(text:find(painted(ns, "funcName", "'Run'"), 1, true), "named function bright")
	assert(text:find(painted(ns, "dim", "Blizzard_X/B.lua"), 1, true), "game path dimmed")
	assert(text:find(painted(ns, "dim", "[C]: "), 1, true), "engine frame dimmed")
	assert(text:find(painted(ns, "dim", "AddOn: ") .. "|r" .. painted(ns, "addon", "Owner"), 1, true), "culprit line")
end)

T.case("nested locals keep their depth and colour by kind", function()
	local ns = freshFormat()
	local text = ns.Format.FormatError({
		message = "m",
		counter = 1,
		locals = 'self=Frame <T.xml:12>{\n inner="v"\n}\nflag=<secret boolean>\n(*temporary)=nil',
	})
	assert(text:find("\n   " .. painted(ns, "varName", "inner"), 1, true), "child indented")
	assert(text:find(painted(ns, "typeName", "Frame") .. "|r " .. painted(ns, "punct", "<T.xml:12>{"), 1, true), "widget reference")
	assert(text:find(painted(ns, "secret", "<secret boolean>"), 1, true), "secret placeholder")
	assert(text:find(painted(ns, "dim", "(*temporary)"), 1, true), "temporary slot dimmed")
end)

T.case("frames from our own capture path at the top of an old stack are hidden", function()
	local ns = freshFormat()
	local own = "[Interface/AddOns/" .. ns.ADDON_NAME .. "/Core/Capture.lua]:139: in function <x>"
	local text = ns.Format.FormatError({
		message = "m",
		counter = 1,
		stack = own .. "\n[C]: in function 'pcall'\n" .. own .. "\n[Interface/AddOns/Real/R.lua]:3: in function <y>",
		locals = "errorMessage=\"handler state\"",
	})
	eq(text:find("Capture.lua", 1, true), nil, "own frames dropped")
	assert(text:find(painted(ns, "addon", "Real"), 1, true), "real frame kept")
	eq(text:find("handler state", 1, true), nil, "handler locals hidden")
	assert(text:find("Not shown.", 1, true), "note explains the gap")
end)

T.case("list labels lead with the owner instead of the file path", function()
	local ns = freshFormat()
	local F = ns.Format
	local strip = function(s)
		return (s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
	end
	eq(strip(F.ShortMessage({ message = "Interface/AddOns/Owner/Deep/Path/File.lua:12: attempt to index a nil value" })), "Owner  attempt to index a nil value", "path dropped")
	eq(strip(F.ShortMessage({ message = "[ADDON_ACTION_BLOCKED] AddOn 'Owner' tried to call the protected function 'CastSpell()'." })), "Owner  blocked CastSpell()", "blocked action")
	eq(strip(F.ShortMessage({ message = "plain text with no owner" })), "plain text with no owner", "unchanged without an owner")
	assert(strip(F.MessageLine({ message = "Interface/AddOns/Owner/File.lua:12: boom" })):find("Owner/File.lua:12", 1, true), "tooltip line keeps the path")
end)

T.case("plain export names the culprit", function()
	local ns = freshFormat()
	local plain = ns.Format.PlainError({ message = "Interface/AddOns/MyAddon/Core.lua:5: boom", counter = 2 })
	eq(plain, "2x Interface/AddOns/MyAddon/Core.lua:5: boom\nAddOn: MyAddon", "plain text")
end)

T.case("plain export keeps link text and shows every other pipe literally", function()
	local ns = freshFormat()
	local plain = ns.Format.PlainError({ message = "got |cff00ff00|Hitem:1|h[Thing]|h|r a || b |cbad |Kq1|k", counter = 1 })
	eq(plain, "1x got [Thing] a |||| b ||cbad ||Kq1||k", "links and colours gone, pipes doubled")
end)

T.case("a cut locals tail is trimmed only when earlier lines remain", function()
	local ns = freshFormat()
	local trim = ns.Format.TrimLocalsTail
	local text, cut = trim("a=1\nb=MotionSicknessFrame <MotionSick")
	eq(text, "a=1\n", "dangling line dropped")
	eq(cut, true, "reported as cut")
	local oneLine = "x=5(*temporary)=nil(*temporary)=MotionSicknessFrame <MotionSick"
	text, cut = trim(oneLine)
	eq(text, oneLine, "a one-line dump is kept whole")
	eq(cut, false, "nothing reported cut")
end)

T.case("a long single-line dump trims in linear time", function()
	local ns = freshFormat()
	local long = ("x"):rep(8000) .. "\n..."
	local start = os.clock()
	for _ = 1, 20 do
		ns.Format.TrimLocalsTail(long)
	end
	assert(os.clock() - start < 0.1, "20 trims took " .. (os.clock() - start) .. " s")
end)

T.case("a rethrown error keeps the outer file as its path", function()
	local ns = freshFormat()
	local text = ns.Format.FormatError({ message = "Interface/AddOns/Outer/a.lua:5: Interface/AddOns/Inner/b.lua:10: boom", counter = 1 })
	assert(text:find(painted(ns, "addon", "Outer"), 1, true), "outer owner painted as the path")
	eq(text:find(painted(ns, "addon", "Inner"), 1, true), nil, "inner path stays in the message")
	eq(text:find("Interface/AddOns/Inner", 1, true), nil, "inner path loses its prefix too")
end)

T.case("a source name cut inside Interface/AddOns/ loses the fragment", function()
	local ns = freshFormat()
	local text = ns.Format.FormatError({
		message = "m",
		counter = 1,
		stack = "[Interface/AddOns/Blizzard_X/A.lua]:1: in function <...ns/Blizzard_X/A.lua:2>\n"
			.. "[Interface/AddOns/Blizzard_X/A.lua]:3: in function <...e/AddOns/Blizzard_Y/B.lua:4>",
	})
	assert(text:find("<Blizzard_X/A.lua:2>", 1, true), "cut after AddOns")
	assert(text:find("<Blizzard_Y/B.lua:4>", 1, true), "cut before AddOns")
	eq(text:find("...", 1, true), nil, "no leftover marker")
	local strip = function(s)
		return (s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
	end
	eq(strip(ns.Format.ShortMessage({ message = "...ns/Blizzard_X/A.lua:9: boom" })), "Blizzard_X  boom", "row names the game folder")
end)

T.case("the environment report lists the client and loaded addons with versions", function()
	local ns, env = freshFormat()
	env.addOnList = { "zeta", "Alpha", "NotLoaded" }
	env.loadedAddOns = { zeta = true, Alpha = true }
	local report = ns.Format.EnvironmentReport()
	eq(report:find("WoW 12.1.5 (build 1, interface 120105), enUS", 1, true) ~= nil, true, "client line: " .. report)
	eq(report:find("Loaded addons (2): Alpha test, zeta test", 1, true) ~= nil, true, "sorted addons: " .. report)
end)

T.case("infinite locals are numbers and a tainting addon is painted gold", function()
	local ns = freshFormat()
	local text = ns.Format.FormatError({
		message = "Interface/AddOns/A/a.lua:1: compare failed (execution tainted by 'Tainter')",
		counter = 1,
		locals = "low=-Infinite\nhigh=Infinite\n",
	})
	assert(text:find(painted(ns, "number", "-Infinite"), 1, true), "negative infinity")
	assert(text:find(painted(ns, "number", "Infinite"), 1, true), "infinity")
	assert(text:find(painted(ns, "addon", "'Tainter'"), 1, true), "tainting addon in gold")
end)

T.finish()
