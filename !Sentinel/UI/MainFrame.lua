-- Sentinel: MainFrame.lua
-- The display window is a two-pane layout with a scrollable error list on the left
-- and a syntax-highlighted detail pane on the right, plus tabs, search, and the
-- Copy / Export / Send / TaintLog / Delete / Clear / Reload actions.
--
-- Built lazily (only created the first time it is opened) and entirely from stable
-- widget APIs. The list is virtualized, only the rows in view exist as frames, so a
-- full 1000-error store costs the same to draw as a handful.

local _, ns = ...
local UI = ns.UI
local DB = ns.DB
local L = ns.L
local Format = ns.Format
local Comm = ns.Comm
local TaintLog = ns.TaintLog
local Widgets = ns.Widgets

local floor = math.floor

local ROW_HEIGHT = 18
local SEARCH_DEBOUNCE = 0.15
-- Fallback list viewport height until the scroll frame has been laid out.
local LIST_VIEW_HEIGHT = 358
-- Exports past this many characters drop the oldest errors. A multi-megabyte string in
-- an EditBox freezes the client for seconds.
local EXPORT_MAX_CHARS = 200000

-- Skip tooltips in instance combat, where frame APIs can trip secret or taint noise.
local function shouldSuppressTooltip()
	if not InCombatLockdown() then
		return false
	end
	local _, instanceType = IsInInstance()
	return instanceType == "raid" or instanceType == "party" or instanceType == "pvp" or instanceType == "arena"
end

-- Reused scratch tables (optimization guide section 3/7).
local listScratch = {}
local exportParts = {}
local searchDebounceTimer

-- Precompute the row label format once (constant colour code + format spec) so the
-- per-row path in RefreshRows never rebuilds it (optimization guide section 3).
local ROW_FORMAT = ns.SYNTAX.counter.code .. "%dx|r %s"
-- Rows received from another player carry an orange mark, the same orange as "Sent by".
local RECEIVED_MARK = ns.CHROME.received.code .. "*|r "
-- Tooltip label and muted text.
local LABEL_R, LABEL_G, LABEL_B = ns.CHROME.label:GetRGB()
local MUTED_R, MUTED_G, MUTED_B = ns.CHROME.muted:GetRGB()

-- Window-scoped widgets (filled in by Build()).
local window, listScroll, listChild, detailScroll, detailChild, detailText, countText, searchBox, listEmpty
local rows = {}
local tabButtons = {}
local taintBtn
-- Older/newer arrows and label for browsing past sessions on the Previous tab.
local sessionNav
local updateSessionNav

-- Set true only while the combat auto-hide is calling window:Hide(), so the
-- OnHide handler can tell that forced hide apart from a real user close.
local combatHiding = false

-- Forward declarations. The export dialog (showExport, below) reuses these skinning
-- helpers that are implemented further down, so they must exist as upvalues here.
local applyMawBorder, makePane, createScrollFrame

-- Current view state.
local state = {
	tab = "session", -- all | session | previous | received | search
	list = {},
	selected = nil,
	searchText = "",
	-- Session shown on the Previous tab. nil means the newest past session with errors.
	viewSession = nil,
}

-- Button skin (tabs, action buttons, close). Keep Blizzard's native button
-- textures, then desaturate/tint them the same way the close button looked good:
-- grey button art, white text, original bevel/border.
-----------------------------------------------------------------------
-- Vertex tints multiplied over the desaturated (grey) native art. Rest is the brand
-- accent, hover and active push past it toward cyan. The engine clamps each channel at 1.0.
local BUTTON_REST_R, BUTTON_REST_G, BUTTON_REST_B = ns.CHROME.accent:GetRGB()
local BUTTON_HOVER_R, BUTTON_HOVER_G, BUTTON_HOVER_B = 0.29, 1.0, 1.0
local BUTTON_ACTIVE_R, BUTTON_ACTIVE_G, BUTTON_ACTIVE_B = 0.29, 1.0, 1.0

local function tintButtonTextures(b, r, g, bl)
	local textures = b.sentinelButtonTextures
	if not textures then
		return
	end
	for i = 1, #textures do
		textures[i]:SetDesaturated(true)
		textures[i]:SetVertexColor(r, g, bl)
	end
end

local function applyButtonColors(b)
	if b.isActive then
		tintButtonTextures(b, BUTTON_ACTIVE_R, BUTTON_ACTIVE_G, BUTTON_ACTIVE_B)
	else
		tintButtonTextures(b, BUTTON_REST_R, BUTTON_REST_G, BUTTON_REST_B)
	end
	-- Selected-tab halo. The active and rest vertex tints are too close to read on
	-- their own, so a soft additive glow behind the active tab makes the current
	-- view obvious. Only tabs have sentinelGlow (action/close buttons skip it).
	if b.sentinelGlow then
		b.sentinelGlow:SetShown(b.isActive)
	end
end

local function onButtonEnter(b)
	tintButtonTextures(b, BUTTON_HOVER_R, BUTTON_HOVER_G, BUTTON_HOVER_B)
end

local function onButtonLeave(b)
	applyButtonColors(b)
end

-- Every texture a button draws (the three slices, its state textures and highlight) is
-- one of its regions, so the region list alone covers them, each exactly once.
local function collectButtonTextures(b)
	local textures = {}
	local regions = { b:GetRegions() }
	for i = 1, #regions do
		if regions[i]:GetObjectType() == "Texture" then
			textures[#textures + 1] = regions[i]
		end
	end
	b.sentinelButtonTextures = textures
end

local function skinButton(b)
	collectButtonTextures(b)
	local fs = b:GetFontString()
	if fs then
		fs:SetTextColor(1, 1, 1)
	end
	b:HookScript("OnEnter", onButtonEnter)
	b:HookScript("OnLeave", onButtonLeave)
	applyButtonColors(b)
end

local function skinCloseButton(b)
	collectButtonTextures(b)
	b:HookScript("OnEnter", onButtonEnter)
	b:HookScript("OnLeave", onButtonLeave)
	applyButtonColors(b)
end

-- Hover help for tabs and action buttons. The title reuses the button's own label
-- (brand cyan, matching the row tooltip header) and the body explains what it does,
-- so Copy vs Export and the four tabs are no longer guesswork. HookScript appends to
-- the colour hooks set in skinButton, so both still fire.
local function setButtonTooltip(b, title, body)
	b:HookScript("OnEnter", function(self)
		if shouldSuppressTooltip() then
			return
		end
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:AddLine(title, ns.CHROME.accent:GetRGB())
		if body then
			GameTooltip:AddLine(body, 1, 1, 1, true)
		end
		GameTooltip:Show()
	end)
	b:HookScript("OnLeave", GameTooltip_Hide)
end

-----------------------------------------------------------------------
-- Build the list for the active tab
-----------------------------------------------------------------------
-- Lowercased message plus stack per error, so a search for an addon name also finds
-- errors that only mention it in the trace. Weak keys let deleted errors go, and the
-- stored source strings detect a refreshed stack without bloating SavedVariables.
-- The cache only pays off between keystrokes of one search, and the errors it keys
-- on live for the whole session, so it is emptied when a search ends or the window
-- closes rather than holding a lowercased copy of every stack until reload.
local searchCache = setmetatable({}, { __mode = "k" })

local function clearSearchCache()
	wipe(searchCache)
end

local function searchText(e)
	local m, s = e.message, e.stack
	local entry = searchCache[e]
	if entry and entry.m == m and entry.s == s then
		return entry.text
	end
	local text = (type(m) == "string" and m or "") .. "\n" .. (type(s) == "string" and s or "")
	text = text:lower()
	searchCache[e] = { m = m, s = s, text = text }
	return text
end

local function buildList()
	local tab = state.tab
	if tab == "all" then
		return DB.GetAll()
	elseif tab == "session" then
		return DB.GetBySession(DB.GetSessionId(), listScratch)
	elseif tab == "previous" then
		return DB.GetBySession(state.viewSession or (DB.GetSessionId() - 1), listScratch)
	elseif tab == "received" then
		return DB.GetReceived(listScratch)
	elseif tab == "search" then
		wipe(listScratch)
		local needle = state.searchText:lower()
		local all = DB.GetAll()
		for i = 1, #all do
			local e = all[i]
			if searchText(e):find(needle, 1, true) then
				listScratch[#listScratch + 1] = e
			end
		end
		return listScratch
	end
	wipe(listScratch)
	return listScratch
end

local function scheduleSearchRefresh()
	-- NewTimer, not After: After returns no handle, so there would be nothing to cancel
	-- and every keystroke would queue its own full rebuild.
	if searchDebounceTimer then
		searchDebounceTimer:Cancel()
	end
	searchDebounceTimer = C_Timer.NewTimer(SEARCH_DEBOUNCE, function()
		searchDebounceTimer = nil
		UI.Refresh()
	end)
end

-----------------------------------------------------------------------
-- Detail pane
-----------------------------------------------------------------------
-- What the pane is currently showing. Formatting a stack is the expensive part of a
-- refresh, so the pane re-renders only when the error, its repeat count, the font or the
-- wrap width changed. Starts dirty so the first call draws the placeholder.
local shownError, shownCounter
local detailDirty = true

local function scrollDetailToTop()
	-- The scrollbar follows OnVerticalScroll, so moving the frame is enough.
	detailScroll:SetVerticalScroll(0)
end

local function updateDetail()
	if not detailText then
		return
	end
	local err = state.selected
	local counter = err and (err.counter or 1)
	if not detailDirty and err == shownError and counter == shownCounter then
		return
	end
	-- A repeat of the error you are reading must not yank the scroll back to the top.
	local sameError = err ~= nil and err == shownError
	shownError, shownCounter, detailDirty = err, counter, false

	local text
	if err then
		text = Format.FormatError(err)
	else
		text = ns.CHROME.muted.code .. L["Select an error on the left to see its full stack trace and locals here."] .. "|r"
	end
	detailText:SetText(text)
	-- Resize the scroll child height so the scrollbar reflects the full formatted
	-- body. Width is owned by the scroll frame's OnSizeChanged, so leave it alone.
	local contentHeight = math.max(detailText:GetStringHeight() + 4, 1)
	detailChild:SetHeight(contentHeight)
	if detailScroll and not sameError then
		scrollDetailToTop()
	end
end

-- Detail-pane font size. We change only the pixel size on the pane's existing font
-- file so the face stays consistent, then re-apply the base colour (SetFont keeps the
-- vertex colour, but we set it again to be safe) and reflow the wrapped height.
local DETAIL_FONT_SIZES = { 12, 14, 16, 18 }
local function applyDetailFont()
	if not detailText then
		return
	end
	local index = DB.config.detailFontSize or 2
	local size = DETAIL_FONT_SIZES[index] or DETAIL_FONT_SIZES[2]
	local file, _, flags = detailText:GetFont()
	if file then
		detailText:SetFont(file, size, flags)
		detailText:SetTextColor(ns.SYNTAX.stackText:GetRGB())
	end
	detailDirty = true
	updateDetail()
end

function UI.SetDetailFontSize(index)
	DB.config.detailFontSize = index
	applyDetailFont()
end

-----------------------------------------------------------------------
-- List rows (frame pool)
-----------------------------------------------------------------------
local function onRowClick(row)
	state.selected = row.errorObject
	UI.UpdateRowSelection()
	updateDetail()
end

-- Hover summary, when it last fired, how many times, which session, and -- if the
-- bug was shared by another player -- who sent it.
local function onRowEnter(row)
	if shouldSuppressTooltip() then
		return
	end
	local err = row.errorObject
	if not err then
		return
	end
	GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
	GameTooltip:AddLine(ns.DISPLAY_NAME, ns.CHROME.accent:GetRGB())
	GameTooltip:AddLine(Format.MessageLine(err), 1, 1, 1, true)
	GameTooltip:AddLine(" ")
	local culprit = Format.GetCulprit(err)
	if culprit then
		GameTooltip:AddDoubleLine(L["AddOn"], culprit, LABEL_R, LABEL_G, LABEL_B, ns.SYNTAX.addon:GetRGB())
	end
	GameTooltip:AddDoubleLine(L["Occurrences"], tostring(err.counter or 1), LABEL_R, LABEL_G, LABEL_B, 1, 1, 1)
	if err.time then
		GameTooltip:AddDoubleLine(L["Last seen"], date("%Y-%m-%d %H:%M:%S", err.time), LABEL_R, LABEL_G, LABEL_B, 1, 1, 1)
	end
	GameTooltip:AddDoubleLine(L["Session"], tostring(err.session or "?"), LABEL_R, LABEL_G, LABEL_B, 1, 1, 1)
	if err.source then
		GameTooltip:AddDoubleLine(L["Sent by"], tostring(err.source), LABEL_R, LABEL_G, LABEL_B, ns.CHROME.received:GetRGB())
	end
	GameTooltip:AddLine(" ")
	GameTooltip:AddLine(L["Click to view full details."], MUTED_R, MUTED_G, MUTED_B)
	GameTooltip:Show()
end

local function createRow(slot)
	local row = CreateFrame("Button", nil, listChild)
	row:SetHeight(ROW_HEIGHT)
	row:RegisterForClicks("LeftButtonUp")

	local hl = row:CreateTexture(nil, "HIGHLIGHT")
	hl:SetAllPoints()
	Widgets.SetTexture(hl, "groupfinder-button-highlight")
	hl:SetDesaturated(true)
	hl:SetVertexColor(ns.CHROME.accent:GetRGB())
	hl:SetBlendMode("ADD")

	row.sel = row:CreateTexture(nil, "BACKGROUND")
	row.sel:SetAllPoints()
	-- A solid tint keeps the selection readable next to the hover glow.
	row.sel:SetColorTexture(BUTTON_REST_R, BUTTON_REST_G, BUTTON_REST_B, 0.22)
	row.sel:Hide()

	row.text = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	row.text:SetPoint("LEFT", 4, 0)
	row.text:SetPoint("RIGHT", -4, 0)
	row.text:SetJustifyH("LEFT")
	row.text:SetWordWrap(false)

	row:SetScript("OnClick", onRowClick)
	row:SetScript("OnEnter", onRowEnter)
	row:SetScript("OnLeave", GameTooltip_Hide)
	row:Hide()
	rows[slot] = row
	return row
end

local layoutPass = 0
local suppressLayout = false

-- Jump the list back to the top. The caller refreshes right after, so the scroll
-- hook skips its own redraw of a list that is about to be replaced.
local function resetListScroll()
	suppressLayout = true
	listScroll:SetVerticalScroll(0)
	suppressLayout = false
end

-- Draws the slice of the list that is in view, newest first. A row is tied to its
-- list position (slot = position modulo pool size), so scrolling by one row rebinds
-- one frame instead of all of them, and a row only reformats when its error or repeat
-- count changed.
local function layoutRows()
	if suppressLayout or not listScroll or not listChild then
		return
	end
	local list = state.list
	local n = #list
	local poolSize = math.ceil((listScroll:GetHeight() or 0) / ROW_HEIGHT)
	if poolSize < 1 then
		poolSize = math.ceil(LIST_VIEW_HEIGHT / ROW_HEIGHT)
	end
	poolSize = poolSize + 1 -- one partly-visible row at the bottom edge
	for slot = #rows + 1, poolSize do
		createRow(slot)
	end

	layoutPass = layoutPass + 1
	local firstIndex = floor(listScroll:GetVerticalScroll() / ROW_HEIGHT) + 1
	local lastIndex = math.min(firstIndex + poolSize - 1, n)
	local selected = state.selected
	for index = firstIndex, lastIndex do
		local err = list[n - index + 1]
		local row = rows[(index - 1) % poolSize + 1]
		row.pass = layoutPass
		local count = err.counter or 1
		if row.errorObject ~= err or row.shownCount ~= count then
			row.errorObject = err
			row.shownCount = count
			local label = Format.ShortMessage(err)
			if err.source then
				label = RECEIVED_MARK .. label
			end
			row.text:SetText(ROW_FORMAT:format(count, label))
		end
		if row.shownIndex ~= index then
			row.shownIndex = index
			row:ClearAllPoints()
			row:SetPoint("TOPLEFT", listChild, "TOPLEFT", 0, -(index - 1) * ROW_HEIGHT)
			row:SetPoint("TOPRIGHT", listChild, "TOPRIGHT", 0, -(index - 1) * ROW_HEIGHT)
		end
		row.sel:SetShown(err == selected)
		row:Show()
	end

	-- Hide every pooled row that has no list position this pass.
	for slot = 1, #rows do
		local row = rows[slot]
		if row.pass ~= layoutPass and row.errorObject then
			row.errorObject = nil
			row.shownIndex = nil
			row:Hide()
		end
	end
end

-- Cheap path for a selection change, no reformatting.
function UI.UpdateRowSelection()
	local selected = state.selected
	for slot = 1, #rows do
		local row = rows[slot]
		if row.errorObject then
			row.sel:SetShown(row.errorObject == selected)
		end
	end
end

function UI.RefreshRows()
	if not listChild then
		return
	end
	local n = #state.list
	listChild:SetHeight(math.max(n * ROW_HEIGHT, 1))
	layoutRows()
	countText:SetText((ns.CHROME.accent.code .. "%d|r"):format(n))
	if listEmpty then
		-- An empty search result is not a clean UI, so do not claim it is.
		if state.tab == "search" then
			listEmpty:SetText(L["No errors match your search."])
		else
			listEmpty:SetText(L["No errors caught, your UI is clean."])
		end
		listEmpty:SetShown(n == 0)
	end
end

-- Bring a list entry into view, used when a chat link opens a specific error.
local function scrollListToError(err)
	local list = state.list
	local n = #list
	for position = n, 1, -1 do
		if list[position] == err then
			local index = n - position + 1
			local top = (index - 1) * ROW_HEIGHT
			-- The child height was just set, so refresh the scroll range before clamping to it.
			listScroll:UpdateScrollChildRect()
			local viewHeight = listScroll:GetHeight() or LIST_VIEW_HEIGHT
			local offset = listScroll:GetVerticalScroll()
			if top < offset then
				listScroll:SetVerticalScroll(top)
			elseif top + ROW_HEIGHT > offset + viewHeight then
				listScroll:SetVerticalScroll(top + ROW_HEIGHT - viewHeight)
			end
			return
		end
	end
end

-----------------------------------------------------------------------
-- Refresh everything (called on open, tab change, capture, etc.)
-----------------------------------------------------------------------
function UI.Refresh()
	if not window or not window:IsShown() then
		return
	end
	state.list = buildList()

	-- Keep the current selection if it's still present, otherwise pick the newest.
	local stillThere = false
	for i = 1, #state.list do
		if state.list[i] == state.selected then
			stillThere = true
			break
		end
	end
	if not stillThere then
		state.selected = state.list[#state.list]
	end

	UI.RefreshRows()
	updateDetail()
	updateSessionNav()
end

-----------------------------------------------------------------------
-- Tabs
-----------------------------------------------------------------------
-- Shows the arrows only on the Previous tab and greys out a direction with nothing left.
function updateSessionNav()
	if not sessionNav then
		return
	end
	local onPrevious = state.tab == "previous"
	sessionNav:SetShown(onPrevious)
	if not onPrevious then
		return
	end
	local viewing = state.viewSession or (DB.GetSessionId() - 1)
	sessionNav.label:SetText(L["Session %d"]:format(viewing))
	sessionNav.older:SetEnabled(DB.GetNeighborSession(viewing, -1) ~= nil)
	sessionNav.newer:SetEnabled(DB.GetNeighborSession(viewing, 1) ~= nil)
end

local function selectTab(tab)
	state.tab = tab
	state.selected = nil
	if tab ~= "search" then
		clearSearchCache()
	end
	if tab == "previous" then
		-- Start on the newest past session that actually has errors, so a few clean
		-- logins in a row do not open the tab to an empty list.
		local current = DB.GetSessionId()
		state.viewSession = DB.GetNeighborSession(current, -1) or (current - 1)
	end
	if tab ~= "search" then
		searchBox:SetText("")
	end
	for _, b in pairs(tabButtons) do
		b.isActive = (b.tab == tab)
		applyButtonColors(b)
	end
	resetListScroll()
	UI.Refresh()
end

-----------------------------------------------------------------------
-- Export / Copy dialog (reusable read-only text box)
-----------------------------------------------------------------------
local exportFrame
-- Plain text for a list of errors, oldest first. Past EXPORT_MAX_CHARS the oldest
-- errors are left out, since a huge string freezes the EditBox.
local function buildExportText(list)
	wipe(exportParts)
	local total = #list
	local used, kept = 0, 0
	for i = total, 1, -1 do
		local part = Format.PlainError(list[i])
		used = used + #part
		if kept > 0 and used > EXPORT_MAX_CHARS then
			break
		end
		kept = kept + 1
		exportParts[kept] = part
	end
	-- Parts were gathered newest first, flip them back to reading order.
	for i = 1, floor(kept / 2) do
		exportParts[i], exportParts[kept + 1 - i] = exportParts[kept + 1 - i], exportParts[i]
	end
	if kept < total then
		ns.Print(L["Export limited to the newest %d of %d errors."]:format(kept, total))
	end
	local text = table.concat(exportParts, "\n\n" .. ("-"):rep(40) .. "\n\n", 1, kept)
	-- The parts can total hundreds of kilobytes, so do not keep them alive until the
	-- next export.
	wipe(exportParts)
	return text
end

local function showExport(text)
	if not exportFrame then
		exportFrame = CreateFrame("Frame", "SentinelExportFrame", UIParent)
		tinsert(UISpecialFrames, "SentinelExportFrame") -- closes on Escape
		exportFrame:SetSize(560, 380)
		exportFrame:SetPoint("CENTER")
		exportFrame:SetFrameStrata("FULLSCREEN_DIALOG")
		-- Same skin as the main window, a Maw border with a dark #121212 fill.
		applyMawBorder(exportFrame)
		exportFrame:EnableMouse(true)
		exportFrame:SetMovable(true)
		exportFrame:RegisterForDrag("LeftButton")
		exportFrame:SetScript("OnDragStart", exportFrame.StartMoving)
		exportFrame:SetScript("OnDragStop", exportFrame.StopMovingOrSizing)

		-- Brand title to match the main frame, with the copy hint beneath it.
		local title = exportFrame:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
		title:SetPoint("TOPLEFT", 16, -16)
		title:SetText(ns.COLORS.chat .. ns.DISPLAY_NAME .. "|r")

		local hint = exportFrame:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
		hint:SetPoint("BOTTOMLEFT", title, "BOTTOMRIGHT", 5, 0)
		-- This is the only instruction for copying the report, so keep it readable. The
		-- decorative version tag on the main window can stay muted.
		hint:SetTextColor(LABEL_R, LABEL_G, LABEL_B)
		hint:SetText(L["Select the text below, then press Ctrl-C to copy."])

		local close = Widgets.CreateCloseButton(exportFrame)
		close:SetPoint("TOPRIGHT", -15, -15)
		skinCloseButton(close)

		-- Recessed charcoal pane around the text box, like the main frame's panes.
		local pane = makePane(exportFrame)
		pane:SetPoint("TOPLEFT", 14, -42)
		pane:SetPoint("BOTTOMRIGHT", -14, 14)

		local scroll = createScrollFrame(pane)
		scroll:SetPoint("TOPLEFT", 6, -12)
		scroll:SetPoint("BOTTOMRIGHT", -26, 6)

		local edit = CreateFrame("EditBox", nil, scroll)
		edit:SetMultiLine(true)
		edit:SetFontObject("ChatFontNormal")
		edit:SetWidth(500)
		edit:SetTextColor(0.85, 0.85, 0.85)
		edit:SetAutoFocus(false)
		-- The box holds focus while open, so Escape has to close the frame from here.
		edit:SetScript("OnEscapePressed", function()
			exportFrame:Hide()
		end)
		scroll:SetScrollChild(edit)
		exportFrame.edit = edit
		-- An export can be 200 KB of text. Drop it once the box closes instead of
		-- keeping it alive until the next export.
		exportFrame:SetScript("OnHide", function(self)
			self.edit:SetText("")
		end)
	end
	exportFrame.edit:SetText(text or "")
	exportFrame:Show()
	exportFrame.edit:HighlightText()
	exportFrame.edit:SetFocus()
end

-----------------------------------------------------------------------
-- Send dialog
-----------------------------------------------------------------------
local function performWipe()
	DB.Reset()
	state.selected = nil
	UI.UpdateMinimapCount()
	UI.Refresh()
	ns.Print(L["All stored errors have been wiped."])
end

function UI.ConfirmWipe()
	StaticPopup_Show("SENTINEL_CONFIRM_WIPE")
end

-- The popup text shows how many errors are about to go out, not the session id.
function UI.PromptSendSession()
	local count = DB.SessionCount()
	if count == 0 then
		ns.Print(L["No errors in this session to send."])
	else
		StaticPopup_Show("SENTINEL_SEND_SESSION", count)
	end
end

StaticPopupDialogs["SENTINEL_CONFIRM_WIPE"] = {
	text = L["Permanently delete every stored error from every session."] .. "\n\n" .. L["This cannot be undone."],
	button1 = L["Clear"],
	button2 = CANCEL,
	OnAccept = performWipe,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	preferredIndex = 3,
}

-- The name box holds focus, so the dialog's own Enter and Escape handling never sees
-- those keys. The popup edit box only acts on them through these two callbacks.
local function sendOnEnter(editBox)
	editBox:GetParent():GetButton1():Click()
end

local function clearAndFocusName(self)
	local editBox = self:GetEditBox()
	editBox:SetText("")
	editBox:SetFocus()
end

-- The error to send travels as the popup's data, so picking another row while the
-- popup is open cannot change what goes out.
StaticPopupDialogs["SENTINEL_SEND"] = {
	text = L["Send the currently selected error to a player."],
	button1 = L["Send"],
	button2 = CLOSE,
	hasEditBox = true,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	enterClicksFirstButton = true,
	OnAccept = function(self, errorObject)
		Comm.SendError(self:GetEditBox():GetText(), errorObject)
	end,
	OnShow = clearAndFocusName,
	EditBoxOnEnterPressed = sendOnEnter,
	EditBoxOnEscapePressed = StaticPopup_StandardEditBoxOnEscapePressed,
	preferredIndex = 3,
}

StaticPopupDialogs["SENTINEL_SEND_SESSION"] = {
	text = L["Send all errors from this session (%d) to a player."],
	button1 = L["Send"],
	button2 = CLOSE,
	hasEditBox = true,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	enterClicksFirstButton = true,
	OnAccept = function(self)
		Comm.SendSession(self:GetEditBox():GetText())
	end,
	OnShow = clearAndFocusName,
	EditBoxOnEnterPressed = sendOnEnter,
	EditBoxOnEscapePressed = StaticPopup_StandardEditBoxOnEscapePressed,
	preferredIndex = 3,
}

-----------------------------------------------------------------------
-- Build the window
-----------------------------------------------------------------------
local function makeActionButton(parent, text, width, onClick, tooltip)
	local b = Widgets.CreateButton(parent, text, width)
	b:SetScript("OnClick", onClick)
	skinButton(b)
	if tooltip then
		setButtonTooltip(b, text, tooltip)
	end

	return b
end

-- Window chrome comes from Widgets.lua, which draws only bundled textures.
function createScrollFrame(parent)
	return Widgets.CreateScrollFrame(parent)
end

function applyMawBorder(frame)
	local c = ns.THEME.window
	Widgets.ApplyMawBorder(frame, c[1], c[2], c[3], c[4])
end

function makePane(parent)
	return Widgets.CreatePane(parent, ns.THEME.pane, ns.THEME.paneBorder)
end

-- Long translations widen buttons and tabs to fit their labels. Each entry is one row:
-- the frames in it plus its fixed margins and gaps. The window grows until every row
-- fits, so a left group never runs into the right one. English fits the default width.
local WINDOW_MIN_WIDTH = 900
local fitRows = {}

local function fitWindowWidth()
	local need = WINDOW_MIN_WIDTH
	for _, row in ipairs(fitRows) do
		local width = row.fixed
		for _, frame in ipairs(row) do
			width = width + frame:GetWidth()
		end
		need = math.max(need, width)
	end
	window:SetWidth(floor(need + 0.5))
end

local function updateTaintLogButton()
	if taintBtn then
		Widgets.SetButtonText(taintBtn, TaintLog.GetButtonLabel())
		fitWindowWidth()
	end
end
ns.UI.UpdateTaintLogButton = updateTaintLogButton

local function onTabClick(b)
	selectTab(b.tab)
end

local function makeTab(parent, text, tab, tooltip)
	local b = Widgets.CreateButton(parent, text, 120)
	b.tab = tab
	b:SetScript("OnClick", onTabClick)
	skinButton(b)
	if tooltip then
		setButtonTooltip(b, text, tooltip)
	end

	-- Selected-tab highlight. The auction-house nav "select" atlas is built
	-- for rectangular nav buttons, so it hugs the tab shape. Drawn on OVERLAY with
	-- additive blend and the theme cyan tint so it sits over the grey button art
	-- without hiding the bevel or label.
	local glow = b:CreateTexture(nil, "OVERLAY")
	Widgets.SetTexture(glow, "auctionhouse-nav-button-secondary-select")
	glow:SetDesaturated(true)
	glow:SetVertexColor(BUTTON_REST_R, BUTTON_REST_G, BUTTON_REST_B)
	glow:SetBlendMode("ADD")
	glow:SetPoint("TOPLEFT", -0, 0)
	glow:SetPoint("BOTTOMRIGHT", 0, -0)
	glow:Hide()
	b.sentinelGlow = glow

	tabButtons[#tabButtons + 1] = b
	return b
end

local function Build()
	window = CreateFrame("Frame", "SentinelFrame", UIParent)
	window:SetSize(WINDOW_MIN_WIDTH, 500)
	window:SetPoint("CENTER")
	window:SetFrameStrata("DIALOG")
	window:SetToplevel(true)
	window:EnableMouse(true)
	window:SetMovable(true)
	window:SetClampedToScreen(true)
	window:RegisterForDrag("LeftButton")
	window:SetScript("OnDragStart", window.StartMoving)
	window:SetScript("OnDragStop", window.StopMovingOrSizing)
	applyMawBorder(window)
	tinsert(UISpecialFrames, "SentinelFrame") -- closes on Escape

	local title = window:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
	title:SetPoint("TOPLEFT", 16, -16)
	title:SetText(ns.COLORS.chat .. ns.DISPLAY_NAME .. "|r")

	-- Version tag, two font sizes smaller than the title (Large -> Normal -> Small),
	-- muted gray, baseline-aligned just to the right of the name. The old charcoal
	-- (#3F3F46) was under 2:1 against the #121212 fill and read as blank.
	local version = window:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
	version:SetPoint("BOTTOMLEFT", title, "BOTTOMRIGHT", 5, 0)
	version:SetTextColor(MUTED_R, MUTED_G, MUTED_B)
	version:SetText("v" .. ns.VERSION)

	-- A muted vertical rule separates the count from the version, so "v1.6.0 3"
	-- no longer reads as one four-part version string. A texture is used instead of a
	-- glyph so it renders regardless of the client font.
	local countDivider = window:CreateTexture(nil, "ARTWORK")
	countDivider:SetColorTexture(unpack(ns.THEME.paneBorder))
	countDivider:SetSize(1, 12)
	countDivider:SetPoint("LEFT", version, "RIGHT", 8, 0)

	countText = window:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
	countText:SetPoint("LEFT", countDivider, "RIGHT", 8, 2)

	local close = Widgets.CreateCloseButton(window)
	close:SetPoint("TOPRIGHT", -15, -15)
	skinCloseButton(close)

	-- Tabs
	local tabAll = makeTab(window, L["All bugs"], "all", L["Every error stored across every session, including reports received from other players."])
	tabAll:SetPoint("TOPLEFT", 14, -42)
	local tabSession = makeTab(window, L["This session"], "session", L["Errors caught since your last login or UI reload."])
	tabSession:SetPoint("LEFT", tabAll, "RIGHT", 4, 0)
	local tabPrev = makeTab(window, L["Previous session"], "previous", L["Errors caught during your previous play session."] .. "\n\n" .. L["The arrows next to the tabs step through older sessions."])
	tabPrev:SetPoint("LEFT", tabSession, "RIGHT", 4, 0)
	local tabRecv = makeTab(window, L["Received"], "received", L["Error reports other players have sent to you with Sentinel."])
	tabRecv:SetPoint("LEFT", tabPrev, "RIGHT", 4, 0)

	-- Session browser, shown only on the Previous tab.
	sessionNav = CreateFrame("Frame", nil, window)
	sessionNav:SetSize(150, 22)
	sessionNav:SetPoint("LEFT", tabRecv, "RIGHT", 8, 0)
	local function stepSession(step)
		local viewing = state.viewSession or (DB.GetSessionId() - 1)
		local target = DB.GetNeighborSession(viewing, step)
		if target then
			state.viewSession = target
			state.selected = nil
			resetListScroll()
			UI.Refresh()
		end
	end
	sessionNav.older = makeActionButton(sessionNav, "<", 24, function()
		stepSession(-1)
	end, L["Show an older session."])
	sessionNav.older:SetPoint("LEFT")
	sessionNav.newer = makeActionButton(sessionNav, ">", 24, function()
		stepSession(1)
	end, L["Show a newer session."])
	sessionNav.newer:SetPoint("RIGHT")
	sessionNav.label = sessionNav:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	sessionNav.label:SetPoint("LEFT", sessionNav.older, "RIGHT", 4, 0)
	sessionNav.label:SetPoint("RIGHT", sessionNav.newer, "LEFT", -4, 0)
	sessionNav:Hide()

	-- Search box
	searchBox = Widgets.CreateSearchBox(window, 200, SEARCH)
	searchBox:SetPoint("TOPRIGHT", -16, -43)
	-- Hook so the box keeps its own placeholder and clear-button handling.
	searchBox:HookScript("OnTextChanged", function(self)
		local text = self:GetText()
		if text and text ~= "" and not text:find("^%s*$") then
			state.searchText = text
			-- Remember where the search started, so clearing it goes back there.
			if state.tab ~= "search" then
				state.tabBeforeSearch = state.tab
			end
			state.tab = "search"
			state.selected = nil
			for _, b in pairs(tabButtons) do
				b.isActive = false
				applyButtonColors(b)
			end
			resetListScroll()
			scheduleSearchRefresh()
		elseif state.tab == "search" then
			selectTab(state.tabBeforeSearch or "session")
		end
	end)

	-- Header divider under the title/tabs
	local divider = window:CreateTexture(nil, "ARTWORK")
	divider:SetHeight(1)
	divider:SetPoint("TOPLEFT", 14, -70)
	divider:SetPoint("TOPRIGHT", -14, -70)
	divider:SetColorTexture(1, 1, 1, 0.10)

	-- Left pane, the error list inside a flat charcoal pane
	local listInset = makePane(window)
	listInset:SetPoint("TOPLEFT", 14, -78)
	listInset:SetSize(288, 376)

	-- The scroll frame brings its own thin bar, wheel handling and range tracking.
	listScroll = createScrollFrame(listInset)
	listScroll:SetPoint("TOPLEFT", 6, -12)
	listScroll:SetPoint("BOTTOMRIGHT", -26, 6)
	listChild = CreateFrame("Frame", nil, listScroll)
	-- listInset is 288 wide with a 6px left inset and a 26px scrollbar gutter.
	listChild:SetSize(256, 1)
	listScroll:SetScrollChild(listChild)
	-- Only the rows in view exist, so every scroll or range change redraws that slice.
	listScroll:HookScript("OnVerticalScroll", layoutRows)
	listScroll:HookScript("OnScrollRangeChanged", layoutRows)
	listScroll.panExtent = ROW_HEIGHT * 3

	listEmpty = listInset:CreateFontString(nil, "ARTWORK", "GameFontDisableLarge")
	listEmpty:SetPoint("CENTER", 0, 20)
	listEmpty:SetWidth(240)
	listEmpty:SetText(L["No errors caught, your UI is clean."])

	-- Right pane, the detail view inside a flat charcoal pane
	local detailInset = makePane(window)
	detailInset:SetPoint("TOPLEFT", listInset, "TOPRIGHT", 12, 0)
	detailInset:SetPoint("BOTTOMRIGHT", window, "BOTTOMRIGHT", -14, 44)

	detailScroll = createScrollFrame(detailInset)
	detailScroll:SetPoint("TOPLEFT", 6, -12)
	detailScroll:SetPoint("BOTTOMRIGHT", -26, 6)

	-- FontString (not EditBox), read-only detail text with reliable per-token |c
	-- coloring. EditBox mishandles multiple inline color codes on a single line,
	-- which left locals looking monochromatic even when Format.lua painted each
	-- token. Copy/Export still use PlainError, so nothing is lost.
	detailChild = CreateFrame("Frame", nil, detailScroll)
	detailChild:SetSize(1, 1)
	detailText = detailChild:CreateFontString(nil, "ARTWORK", "ChatFontNormal")
	-- Anchor both sides so the text always fills the scroll child, and let that
	-- child track the scroll frame's width. The window can be resized wider
	-- without leaving the detail text wrapping short of the pane edge.
	detailText:SetPoint("TOPLEFT")
	detailText:SetPoint("RIGHT")
	detailText:SetJustifyH("LEFT")
	detailText:SetJustifyV("TOP")
	detailText:SetWordWrap(true)
	detailText:SetNonSpaceWrap(false)
	detailText:SetTextColor(ns.SYNTAX.stackText:GetRGB())
	detailScroll:SetScrollChild(detailChild)
	-- Hook, don't replace: the scroll frame uses OnSizeChanged to resize its bar.
	detailScroll:HookScript("OnSizeChanged", function(_, width)
		if width and width > 0 then
			detailChild:SetWidth(width)
			-- Reflow the wrapped height for the new width.
			detailDirty = true
			updateDetail()
		end
	end)
	-- Apply the saved detail font size to the freshly built pane.
	applyDetailFont()

	-- Bottom action buttons
	local copyBtn = makeActionButton(window, L["Copy"], 90, function()
		if state.selected then
			showExport(Format.PlainError(state.selected))
		end
	end, L["Copies the one error selected on the left. Opens a text box, select all and press Ctrl-C."])
	copyBtn:SetPoint("BOTTOMLEFT", 16, 14)

	local exportBtn = makeActionButton(window, L["Export"], 90, function()
		showExport(buildExportText(state.list))
	end, L["Exports every error in the current tab at once. Opens a text box, select all and press Ctrl-C."])
	exportBtn:SetPoint("LEFT", copyBtn, "RIGHT", 6, 0)

	local sendBtn = makeActionButton(window, L["Send"], 90, function()
		if IsShiftKeyDown() then
			-- Power-user shortcut. The primary path is the Send session button.
			UI.PromptSendSession()
		elseif state.selected then
			StaticPopup_Show("SENTINEL_SEND", nil, nil, state.selected)
		else
			ns.Print(L["Nothing selected to send."])
		end
	end, L["Send the selected error to another Sentinel user. Unavailable inside instances."]
		.. "\n\n"
		.. L["Shortcut: Shift-click Send also sends the whole session."])
	sendBtn:SetPoint("LEFT", exportBtn, "RIGHT", 6, 0)

	local sessionBtn = makeActionButton(window, L["Send session"], 100, UI.PromptSendSession, L["Send every error from this session to another Sentinel user. Unavailable inside instances."])
	sessionBtn:SetPoint("LEFT", sendBtn, "RIGHT", 6, 0)

	local reloadBtn = makeActionButton(window, L["Reload UI"], 100, function()
		ReloadUI()
	end, L["Reload your interface, handy after disabling a broken addon."])
	reloadBtn:SetPoint("BOTTOMRIGHT", -16, 14)

	local clearBtn = makeActionButton(window, L["Clear"], 80, function()
		UI.ConfirmWipe()
	end, L["Permanently delete every stored error from every session."])
	clearBtn:SetPoint("RIGHT", reloadBtn, "LEFT", -6, 0)

	local deleteBtn = makeActionButton(window, L["Delete"], 80, function()
		local selected = state.selected
		if not selected then
			ns.Print(L["Nothing selected to delete."])
			return
		end
		-- Keep the reader's place: select the row that sits below the deleted one in the
		-- newest-first list, or the one above it when the last row goes.
		local list = state.list
		local neighbor
		for i = 1, #list do
			if list[i] == selected then
				neighbor = list[i - 1] or list[i + 1]
				break
			end
		end
		if DB.RemoveObject(selected) then
			state.selected = neighbor
			UI.Refresh()
			UI.UpdateMinimapCount()
			ns.Print(L["Deleted selected error."])
		end
	end, L["Permanently delete only the selected error."])
	deleteBtn:SetPoint("RIGHT", clearBtn, "LEFT", -6, 0)

	if TaintLog.IsAvailable() then
		taintBtn = makeActionButton(window, TaintLog.GetButtonLabel(), 110, function()
			local level = TaintLog.CycleLevel()
			updateTaintLogButton()
			ns.Print(TaintLog.GetStatusLine(level))
		end, TaintLog.GetTooltip())
		taintBtn:SetPoint("RIGHT", deleteBtn, "LEFT", -6, 0)
	end

	-- Fixed parts of each row: outer margins, the gaps between frames, and at least 16 px
	-- between the left and right groups.
	fitRows[1] = { tabAll, tabSession, tabPrev, tabRecv, sessionNav, searchBox, fixed = 14 + 4 * 3 + 8 + 16 + 16 }
	local bottom = { copyBtn, exportBtn, sendBtn, sessionBtn, deleteBtn, clearBtn, reloadBtn, fixed = 16 + 6 * 3 + 16 + 6 * 2 + 16 }
	if taintBtn then
		bottom[#bottom + 1] = taintBtn
		bottom.fixed = bottom.fixed + 6
	end
	fitRows[2] = bottom
	fitWindowWidth()

	window:SetScript("OnShow", function()
		-- Chat-link open, jump straight to that error (session tab when possible).
		local pending = ns.State.pendingError
		ns.State.pendingError = nil
		if pending then
			local tab = "all"
			if pending.source then
				tab = "received"
			elseif pending.session == DB.GetSessionId() then
				tab = "session"
			elseif type(pending.session) == "number" and pending.session < DB.GetSessionId() then
				-- An older error opens on its own session page.
				tab = "previous"
				state.viewSession = pending.session
			end
			state.tab = tab
			searchBox:SetText("")
			for _, b in pairs(tabButtons) do
				b.isActive = (b.tab == tab)
				applyButtonColors(b)
			end
			state.selected = pending
			resetListScroll()
			UI.Refresh()
			scrollListToError(pending)
		else
			-- Smart default on every open, show This session (most relevant to what you're
			-- doing now). If this session is clean but older bugs exist, fall back to All
			-- bugs so the window never opens to a confusingly empty list.
			local default = "session"
			if DB.SessionCount() == 0 and DB.Count() > 0 then
				default = "all"
			end
			selectTab(default)
		end
		updateTaintLogButton()
	end)

	-- A user-initiated close (Escape via UISpecialFrames, the X button, or the
	-- /sentinel toggle) must cancel any queued post-combat reopen. Otherwise a
	-- window you closed mid-combat would spring back the instant combat ends,
	-- which is exactly the "stuck to combat" behaviour we are fixing. The combat
	-- auto-hide sets combatHiding first so its own Hide() stays exempt.
	window:SetScript("OnHide", function()
		clearSearchCache()
		-- The export box belongs to the window, so it never outlives it.
		if exportFrame then
			exportFrame:Hide()
		end
		if combatHiding then
			return
		end
		ns.State.reopenAfterCombat = false
	end)

	-- CreateFrame returns a frame that is already shown, so the first UI.Open()'s
	-- window:Show() would be a no-op that never fires OnShow (leaving no tab
	-- selected). Hide it now so the first open is a real hidden->shown transition.
	window:Hide()
end

-----------------------------------------------------------------------
-- Public API
-----------------------------------------------------------------------
function UI.IsShown()
	return window and window:IsShown()
end

function UI.Open()
	if not window then
		Build()
	end
	window:Show()
end

-- Open or refocus the window on a specific stored error, used by chat hyperlinks.
function UI.OpenToError(errorObject)
	if type(errorObject) ~= "table" then
		return
	end
	ns.State.pendingError = errorObject
	if UI.IsShown() then
		-- Already visible, so OnShow won't re-fire. Apply the same path manually.
		local onShow = window and window:GetScript("OnShow")
		if onShow then
			onShow(window)
		end
	else
		UI.Open()
	end
end

function UI.Close()
	-- Manual close cancels a pending post-combat restore.
	ns.State.reopenAfterCombat = false
	if exportFrame and exportFrame:IsShown() then
		exportFrame:Hide()
	end
	if window then
		window:Hide()
	end
end

function UI.Toggle()
	if UI.IsShown() then
		UI.Close()
	else
		UI.Open()
	end
end

-----------------------------------------------------------------------
-- Combat visibility
-- Hide the error window on pull so Escape and clicks aren't stuck under
-- lockdown, then restore after combat if we hid it or queued an auto-open.
-- PLAYER_DEAD and PLAYER_ENTERING_WORLD resync in case regen misses when you
-- die mid-encounter.
-----------------------------------------------------------------------
local function tryReopenAfterCombat()
	if not ns.State.reopenAfterCombat then
		return
	end
	if InCombatLockdown() then
		return
	end
	ns.State.reopenAfterCombat = false
	UI.Open()
end

local combatFrame = CreateFrame("Frame")
combatFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
combatFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
combatFrame:RegisterEvent("PLAYER_DEAD")
combatFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
combatFrame:SetScript("OnEvent", function(_, event)
	if event == "PLAYER_REGEN_DISABLED" then
		-- When auto-hide is turned off, leave the window alone through combat.
		-- The player can still close it by hand at any time.
		if not DB.config.hideInCombat then
			return
		end
		local wasOpen = UI.IsShown()
		if wasOpen or (exportFrame and exportFrame:IsShown()) then
			ns.State.reopenAfterCombat = true
		end
		if exportFrame and exportFrame:IsShown() then
			exportFrame:Hide()
		end
		if wasOpen then
			-- Direct, flagged Hide so OnHide sees combatHiding and keeps the
			-- reopen queued instead of treating this as a user close.
			combatHiding = true
			window:Hide()
			combatHiding = false
		end
	elseif event == "PLAYER_REGEN_ENABLED" or event == "PLAYER_DEAD" or event == "PLAYER_ENTERING_WORLD" then
		tryReopenAfterCombat()
	end
end)

-- Refresh when a bug is caught locally or received. Coalesce bursts to one
-- end-of-frame rebuild so an error storm can't restack the list N times/frame.
local CB_OWNER = {}
local refreshQueued = false
local function flushRefresh()
	refreshQueued = false
	UI.Refresh()
end
local function queueRefresh()
	if refreshQueued then
		return
	end
	-- Hidden window, Refresh early-outs anyway, so skip the timer.
	if not window or not window:IsShown() then
		return
	end
	refreshQueued = true
	C_Timer.After(0, flushRefresh)
end
EventRegistry:RegisterCallback("Sentinel.ErrorCaptured", queueRefresh, CB_OWNER)
EventRegistry:RegisterCallback("Sentinel.ErrorReceived", queueRefresh, CB_OWNER)
