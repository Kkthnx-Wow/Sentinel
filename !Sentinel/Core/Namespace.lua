-- Sentinel: Namespace.lua
-- The first file loaded. Creates the private shared namespace and shared constants.
-- Every other file does `local addonName, ns = ...` to grab this same table
-- reference, so nothing here needs a global.

local addonName, ns = ...

-----------------------------------------------------------------------
-- Module containers
-----------------------------------------------------------------------
ns.DB = {}
ns.Format = {}
ns.Comm = {}
ns.UI = {}
ns.Config = {}

-- Shared, mutable runtime state (never written from a secure path).
ns.State = {
	sessionId = -1,
	paused = false,
	-- A new error was captured and no alert has announced it yet.
	hadNewErrorThisLoad = false,
	-- Set when the error window (or auto-open) is deferred across combat.
	reopenAfterCombat = false,
	-- Set by Capture.lua when another error catcher kept the error handler this session.
	handlerBlocked = false,
}

-----------------------------------------------------------------------
-- Constants
-----------------------------------------------------------------------
ns.ADDON_NAME = addonName
ns.DISPLAY_NAME = "Sentinel"
ns.PREFIX = "Sentinel" -- addon comm prefix
-- Version string straight from the .toc, so the UI never drifts out of sync.
-- Retail and Forever both expose metadata only through C_AddOns.
ns.VERSION = C_AddOns.GetAddOnMetadata(addonName, "Version") or ""
-- Bundled media, so the icons never depend on built-in paths, atlases or fileIDs that
-- can move between patches. ICON is the bug logo in blue at rest and ICON_ALERT the
-- same bug in red while the session has errors (converted by tools/gen_media.py).
ns.MEDIA = "Interface\\AddOns\\" .. addonName .. "\\Media\\"
ns.ICON = ns.MEDIA .. "Logo.tga"
ns.ICON_ALERT = ns.MEDIA .. "Logo-Alert.tga"
-- White glow laid over the icon while the mouse is on the minimap button.
ns.ICON_HOVER = ns.MEDIA .. "Logo-Hover.tga"

-- Keep at most this many stored errors. Beyond this the oldest are dropped so the
-- SavedVariables file never balloons (see optimization guide section 10).
ns.MAX_ERRORS = 1000

-- Highest repeat count one error can reach, for local captures, received reports and
-- rows loaded from SavedVariables alike, so a long-lived spammy error stays bounded.
ns.MAX_COUNTER = 99999

-- If errors arrive faster than this per second, capture pauses to protect the
-- frame rate, since addon CPU time competes with rendering.
ns.ERRORS_PER_SEC_BEFORE_THROTTLE = 10

ns.COLORS = {
	chat = "|cff00bfff", -- Sentinel brand color, electric blue, matches the title counter and syntax
}

-- Flat, modern dark theme (RGBA 0-1). The window fill is Material Dark (#121212) and
-- nested panes use Charcoal (#1A1A1A) so they layer cleanly, edged in Deep Cyan-Gray.
ns.THEME = {
	window = { 18 / 255, 18 / 255, 18 / 255, 0.97 }, -- #121212 Material Dark
	pane = { 26 / 255, 26 / 255, 26 / 255, 0.95 }, -- #1A1A1A Charcoal
	paneBorder = { 45 / 255, 64 / 255, 74 / 255, 1 }, -- #2D404A Deep Cyan-Gray
}

-- Syntax-highlighting palette (cyan and silver, tuned for the #121212 pane).
-- Each entry caches the final color-code prefix in `.code`, which avoids
-- ColorMixin:GenerateHexColor() work during row and detail formatting
-- (optimization section 3), while still exposing GetRGB() for widget base colors.
-- The 0-1 channels are read from the same hex string, so the two never disagree.
local function makeSyntaxColor(hex)
	local r = tonumber(hex:sub(3, 4), 16) / 255
	local g = tonumber(hex:sub(5, 6), 16) / 255
	local b = tonumber(hex:sub(7, 8), 16) / 255
	return {
		code = "|c" .. hex,
		GetRGB = function()
			return r, g, b
		end,
	}
end

ns.SYNTAX = {
	counter = makeSyntaxColor("ff00bfff"), -- frequency badge (1x), electric blue
	message = makeSyntaxColor("ffffffff"), -- headline error message, crisp white
	header = makeSyntaxColor("ff00bfff"), -- "Locals" label, electric blue like the counter
	path = makeSyntaxColor("ff4dd0e1"), -- file paths, soft cyan
	line = makeSyntaxColor("ff00ffff"), -- line numbers, bright cyan
	punct = makeSyntaxColor("ff6b8896"), -- punctuation, slate gray, 4.6:1 on the pane, a step below dim
	varName = makeSyntaxColor("ff80deea"), -- locals names, light aqua under the header
	string = makeSyntaxColor("ffcfd8dc"), -- string values, light silver
	number = makeSyntaxColor("ff00bfff"), -- numeric values, electric blue
	nilValue = makeSyntaxColor("ffff6b6b"), -- nil, soft red so the empty value pops
	keyword = makeSyntaxColor("ffffb74d"), -- true and false, warm amber
	stackText = makeSyntaxColor("ff90a4ae"), -- stack base, blue-gray under the strings
	addon = makeSyntaxColor("ffffd180"), -- addon folder in a stack frame, soft gold so the owner stands out
	dim = makeSyntaxColor("ff788893"), -- game and engine frames, pushed back but still about 4.8:1 on the pane
	funcName = makeSyntaxColor("ffe0e0e0"), -- named functions in a stack frame
	secret = makeSyntaxColor("ffce93d8"), -- <secret ...> placeholders, lavender
	typeName = makeSyntaxColor("ff81c784"), -- widget and table references in locals, soft green
}

-- Interface colours, kept apart from the syntax roles above so retuning how code reads
-- never recolours buttons or tooltips. Ratios are against the #1A1A1A pane.
ns.CHROME = {
	accent = makeSyntaxColor("ff00bfff"), -- brand blue: buttons, selection, tooltip titles, title count
	label = makeSyntaxColor("ffcfd8dc"), -- tooltip labels and click hints, 12:1
	muted = makeSyntaxColor("ff788893"), -- empty states, version tag, footnotes, 4.8:1
	received = makeSyntaxColor("ffff9800"), -- reports from another player, orange apart from addon gold
}

-----------------------------------------------------------------------
-- Cached globals used in hot paths (optimization section 3).
-- Each consumer file aliases these to file-scope locals at load time.
-----------------------------------------------------------------------
ns.G = {
	-- The one Secret Value primitive the addon needs. Midnight wraps values tainted code
	-- may not read, and the capture boundary uses this to turn them into plain text
	-- before they are stored. Older clients get the always-false fallback.
	issecretvalue = _G.issecretvalue or function()
		return false
	end,
	GetTime = GetTime,
	time = time,
	IsInInstance = IsInInstance,
}

-----------------------------------------------------------------------
-- Lightweight chat printer
-----------------------------------------------------------------------
local prefix = ns.COLORS.chat .. ns.DISPLAY_NAME .. ":|r "
function ns.Print(...)
	print(prefix, ...)
end

-----------------------------------------------------------------------
-- Public API table, the single intentional global (optimization section 2).
-- Other addons and displays can read the `Sentinel` global but cannot overwrite it.
-----------------------------------------------------------------------
ns.API = {}
_G[ns.DISPLAY_NAME] = setmetatable({}, {
	__index = ns.API,
	__newindex = function() end,
	__metatable = false,
})
