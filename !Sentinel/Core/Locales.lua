-- Sentinel: Locales.lua
-- Localization table. Defaults to enUS and falls back to the key itself for any
-- missing entry via the metatable, so the UI never shows nil.

local _, ns = ...

local L = setmetatable({}, {
	__index = function(t, k)
		rawset(t, k, k)
		return k
	end,
})
ns.L = L

-- enUS (default)
L["No errors caught, your UI is clean."] = "No errors caught, your UI is clean."
L["No errors this session. %d stored under All bugs."] = "No errors this session. %d stored under All bugs."
L["...and %d more."] = "...and %d more."
L["No errors match your search."] = "No errors match your search."
L["All bugs"] = "All bugs"
L["This session"] = "This session"
L["Previous session"] = "Previous session"
L["AddOn"] = "AddOn"
L["blocked %s"] = "blocked %s"
L["Not shown. An older Sentinel build read these from its own handler, not from the error."] = "Not shown. An older Sentinel build read these from its own handler, not from the error."
L["Session %d"] = "Session %d"
L["Show an older session."] = "Show an older session."
L["Show a newer session."] = "Show a newer session."
L["The arrows next to the tabs step through older sessions."] = "The arrows next to the tabs step through older sessions."
L["Received"] = "Received"
L["Copy"] = "Copy"
L["Export"] = "Export"
L["Send"] = "Send"
L["Send session"] = "Send session"
L["Delete"] = "Delete"
L["Clear"] = "Clear"
L["Reload UI"] = "Reload UI"
L["Select an error on the left to see its full stack trace and locals here."] = "Select an error on the left to see its full stack trace and locals here."

-- Tab tooltips
L["Every error stored across every session, including reports received from other players."] = "Every error stored across every session, including reports received from other players."
L["Errors caught since your last login or UI reload."] = "Errors caught since your last login or UI reload."
L["Errors caught during your previous play session."] = "Errors caught during your previous play session."
L["Error reports other players have sent to you with Sentinel."] = "Error reports other players have sent to you with Sentinel."

-- Action button tooltips
L["Copies the one error selected on the left. Opens a text box, select all and press Ctrl-C."] = "Copies the one error selected on the left. Opens a text box, select all and press Ctrl-C."
L["Exports every error in the current tab at once. Opens a text box, select all and press Ctrl-C."] = "Exports every error in the current tab at once. Opens a text box, select all and press Ctrl-C."
L["Send the selected error to another Sentinel user. Unavailable inside instances."] = "Send the selected error to another Sentinel user. Unavailable inside instances."
L["Send every error from this session to another Sentinel user. Unavailable inside instances."] = "Send every error from this session to another Sentinel user. Unavailable inside instances."
L["Shortcut: Shift-click Send also sends the whole session."] = "Shortcut: Shift-click Send also sends the whole session."
L["Send all errors from this session (%d) to a player."] = "Send all errors from this session (%d) to a player."
L["Sent %d errors to %s."] = "Sent %d errors to %s."
L["Sending %d of %d session errors (message size limit)."] = "Sending %d of %d session errors (message size limit)."
L["No errors in this session to send."] = "No errors in this session to send."
L["You received %d error reports from %s."] = "You received %d error reports from %s."
L["Permanently delete only the selected error."] = "Permanently delete only the selected error."
L["Reload your interface, handy after disabling a broken addon."] = "Reload your interface, handy after disabling a broken addon."

-- Error row tooltip
L["Occurrences"] = "Occurrences"
L["Last seen"] = "Last seen"
L["Session"] = "Session"
L["Sent by"] = "Sent by"
L["Click to view full details."] = "Click to view full details."

-- Alerts
L["A new error was caught. Type /sentinel to view it."] = "A new error was caught. Type /sentinel to view it."
L["A new error was caught: %s"] = "A new error was caught: %s"
L["That error is no longer stored."] = "That error is no longer stored."
L["Another error catcher (%s) is handling errors this session. It is now disabled, /reload to let Sentinel catch them."] = "Another error catcher (%s) is handling errors this session. It is now disabled, /reload to let Sentinel catch them."
L["Another addon took over the error handler, so Sentinel is not catching errors this session."] = "Another addon took over the error handler, so Sentinel is not catching errors this session."
L["Capture paused: too many errors per second. Fix or disable the failing addon."] = "Capture paused: too many errors per second. Fix or disable the failing addon."

-- Sharing
L["Select the text below, then press Ctrl-C to copy."] = "Select the text below, then press Ctrl-C to copy."
L["(locals truncated)"] = "(locals truncated)"
L["Export limited to the newest %d of %d errors."] = "Export limited to the newest %d of %d errors."
L["Send the currently selected error to a player."] = "Send the currently selected error to a player."
L["Sent error to %s."] = "Sent error to %s."
L["You received an error report from %s."] = "You received an error report from %s."
L["Cannot send while in an instance (Midnight blocks addon messages there). Use Export instead."] = "Cannot send while in an instance (Midnight blocks addon messages there). Use Export instead."
L["Enter a valid player name."] = "Enter a valid player name."
L["Nothing selected to send."] = "Nothing selected to send."
L["Nothing selected to delete."] = "Nothing selected to delete."
L["Deleted selected error."] = "Deleted selected error."

-- Config
L["Show minimap button"] = "Show minimap button"
L["Toggle the Sentinel button next to the minimap."] = "Toggle the Sentinel button next to the minimap."
L["Play a sound on new errors"] = "Play a sound on new errors"
L["Plays a short sound (throttled) whenever a new, unique error is caught."] = "Plays a short sound (throttled) whenever a new, unique error is caught."
L["Announce new errors in chat"] = "Announce new errors in chat"
L["Prints a short notice to chat when a new error is caught. Includes a clickable link to open that error."] = "Prints a short notice to chat when a new error is caught. Includes a clickable link to open that error."
L["Auto-open on error"] = "Auto-open on error"
L["Automatically open the window when a new error is caught (never during combat)."] = "Automatically open the window when a new error is caught (never during combat)."
L["Hide the window when entering combat"] = "Hide the window when entering combat"
L["Automatically hide the error window when you enter combat, then restore it when combat ends. Turn this off to let the window stay open through combat. Either way, you can always open or close it manually with Escape or the close button."] = "Automatically hide the error window when you enter combat, then restore it when combat ends. Turn this off to let the window stay open through combat. Either way, you can always open or close it manually with Escape or the close button."
L["Capture blocked-action errors"] = "Capture blocked-action errors"
L["Capture ADDON_ACTION_FORBIDDEN and other blocked-action (taint) events. Turn off to ignore this taint noise from other addons entirely."] = "Capture ADDON_ACTION_FORBIDDEN and other blocked-action (taint) events. Turn off to ignore this taint noise from other addons entirely."
L["Pause error capture"] = "Pause error capture"
L["Temporarily stop recording new errors and warnings. Turn this on while a known issue is spamming, then turn it back off when you are ready to capture again."] = "Temporarily stop recording new errors and warnings. Turn this on while a known issue is spamming, then turn it back off when you are ready to capture again."
L["Detail font size"] = "Detail font size"
L["Font size for the stack trace and locals in the detail pane."] = "Font size for the stack trace and locals in the detail pane."
L["Small"] = "Small"
L["Normal"] = "Normal"
L["Large"] = "Large"
L["X-Large"] = "X-Large"
L["Wipe all stored errors"] = "Wipe all stored errors"
L["Permanently delete every stored error from every session."] = "Permanently delete every stored error from every session."
L["All stored errors have been wiped."] = "All stored errors have been wiped."
L["Error capture is paused."] = "Error capture is paused."
L["Error capture is now paused."] = "Error capture is now paused."
L["Error capture is now active."] = "Error capture is now active."
L["Error sound is now on."] = "Error sound is now on."
L["Error sound is now off."] = "Error sound is now off."
L["Error chat alerts are now on."] = "Error chat alerts are now on."
L["Error chat alerts are now off."] = "Error chat alerts are now off."
L["on"] = "on"
L["off"] = "off"
L["Capture"] = "Capture"
L["Sound"] = "Sound"
L["Chat alerts"] = "Chat alerts"
L["Blocked-action capture"] = "Blocked-action capture"
L["Stored errors"] = "Stored errors"
L["this session"] = "this session"
L["paused (flood protection)"] = "paused (flood protection)"
L["Capture paused: too many errors per second (automatic)."] = "Capture paused: too many errors per second (automatic)."
L["Usage: /sen [help|status|config|clear|pause|resume|sound|chat|taintlog|test|build]"] = "Usage: /sen [help|status|config|clear|pause|resume|sound|chat|taintlog|test|build]"
L["/sen or /sentinel - toggle the error window."] = "/sen or /sentinel - toggle the error window."
L["/sen status - show current capture and alert settings."] = "/sen status - show current capture and alert settings."
L["/sen config - open Sentinel settings."] = "/sen config - open Sentinel settings."
L["/sen clear - wipe all stored errors."] = "/sen clear - wipe all stored errors."
L["/sen pause - stop capturing new errors."] = "/sen pause - stop capturing new errors."
L["/sen resume - start capturing new errors again."] = "/sen resume - start capturing new errors again."
L["/sen sound - toggle the new-error sound."] = "/sen sound - toggle the new-error sound."
L["/sen chat - toggle new-error chat announcements."] = "/sen chat - toggle new-error chat announcements."
L["/sen taintlog - cycle Blizzard taintLog level (0-4)."] = "/sen taintlog - cycle Blizzard taintLog level (0-4)."
L["/sen test - generate a test error."] = "/sen test - generate a test error."
L["/sen build - print your WoW build information."] = "/sen build - print your WoW build information."

-- Minimap tooltip
L["Left-click: open the error window"] = "Left-click: open the error window"
L["Right-click: open settings"] = "Right-click: open settings"
L["Shift-click: reload the UI"] = "Shift-click: reload the UI"
L["Alt-click: wipe all errors"] = "Alt-click: wipe all errors"

-- Blizzard taintLog CVar (12.0+)
L["TaintLog: Off"] = "TaintLog: Off"
L["TaintLog: %d"] = "TaintLog: %d"
L["TaintLog level 0"] = "Off"
L["TaintLog level 1"] = "Blocked actions"
L["TaintLog level 2"] = "Global taint"
L["TaintLog level 3"] = "Upvalue taint"
L["TaintLog level 4"] = "Table field taint"
L["Taint log is now off."] = "Taint log is now off."
L["Taint log level set to %d (%s). Output: taint.log"] = "Taint log level set to %d (%s). Output: taint.log"
L["TaintLog button tooltip"] = "Cycles Blizzard's taintLog level (left-click). Debug output is written to taint.log in your World of Warcraft folder.\n\n0: Off\n1: Blocked actions and leading taint events\n2: Tainted global variable reads/writes\n3: Tainted upvalue reads/writes\n4: Tainted table field reads/writes"
L["Taint log"] = "Taint log"
L["Taint log is not available on this client."] = "Taint log is not available on this client."

-- New in 1.5.5
L["Sharing is unavailable (missing libraries). Use Export instead."] = "Sharing is unavailable (missing libraries). Use Export instead."
L["Generating a test error..."] = "Generating a test error..."
L["This cannot be undone."] = "This cannot be undone."
L["Unsupported error report version. Ask the sender to update Sentinel."] = "Unsupported error report version. Ask the sender to update Sentinel."
L["Too many error reports from %s. Further reports ignored for now."] = "Too many error reports from %s. Further reports ignored for now."
L["Cycle Blizzard taintLog level (0-4). Output is written to taint.log."] = "Cycle Blizzard taintLog level (0-4). Output is written to taint.log."
