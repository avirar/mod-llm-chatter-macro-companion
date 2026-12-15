-- Macro Companion: conversation pane + macro canvas for the
-- mod-llm-chatter `.llmc` server side.
--
-- Client -> server: the proven `.llmc` chat-command channel
-- (SendChatMessage SAY; commands are consumed before broadcast,
-- so nothing leaks into world chat). The canvas rides along as
-- percent-encoded chunks (`.llmc companion canvasput`) whenever
-- it drifted from what the server last sent, so the LLM always
-- edits the player's real canvas, not a stale mirror.
-- Server -> client: hidden LANG_ADDON packets delivered as
-- CHAT_MSG_ADDON, wire format "LLMC\t<OP>~<payload>" mirroring
-- the module's MultiBot-bridge convention.
--
-- Editing model (like a coding harness): the LLM sees the canvas
-- as numbered lines and replies with structured edits (EDIT /
-- INSERT / DELETE) plus a prose answer; the server applies and
-- validates them, streams the edits back as opcodes, and closes
-- every turn with a full MACRO burst that reconciles the canvas.
--
-- Protocol and server requirements: see README.md in the repo
-- root. 3.3.5a API facts (ShowMacroFrame, HighlightText,
-- CHAT_MSG_ADDON args, GetNumLetters) were verified against the
-- client's own FrameXML, Blizzard_MacroUI and DBM-Core sources.

local ADDON_NAME = "MacroCompanion"
local PREFIX = "LLMC"
local PROTOCOL_VERSION = 2

local MAX_ASK_CHARS = 200
local MAX_CHUNK_CHARS = 200
local HISTORY_LIMIT = 60
local WRAP_WIDTH = 55
local LINE_HEIGHT = 13
local ENTRY_GAP = 5
local CHILD_WIDTH = 352

local KIND_COLORS = {
	you = "|cffffff00You: |r",
	assistant = "|cff66dd66",
	system = "|cff999999",
	note = "|cffffd166",
	error = "|cffff5555",
	edit = "|cff66ccff",
}

local history = {}
local historyFrames = {}
local historyContentHeight = 0
local macroMode = false
local canvasBurst = false
local canvasDirty = false
local applyingServerEdit = false
local frame

-- ---------------------------------------------------------------- utils

local function trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Naive word wrap: 3.3.5 FontStrings do not wrap on their own.
local function wrapText(text, width)
	local out = {}
	for para in text:gmatch("[^\n]+") do
		local line = ""
		for word in para:gmatch("%S+") do
			if line == "" then
				line = word
			elseif #line + 1 + #word <= width then
				line = line .. " " .. word
			else
				out[#out + 1] = line
				line = word
			end
		end
		out[#out + 1] = line
	end
	if #out == 0 then
		out[1] = ""
	end
	return out
end

local function escapePipes(text)
	return (text:gsub("|", "||"))
end

-- Percent-encode everything outside [A-Za-z0-9]: chunks stay
-- space-free (tokenize-safe) and the server's PercentDecode
-- reassembles them byte-exact after the chunk join.
local function percentEncode(text)
	return (text:gsub("([^%w])", function(c)
		return string.format("%%%02x", string.byte(c))
	end))
end

local function splitLines(text)
	local out = {}
	local pos = 1
	while true do
		local nl = text:find("\n", pos, true)
		if not nl then
			out[#out + 1] = text:sub(pos)
			break
		end
		out[#out + 1] = text:sub(pos, nl - 1)
		pos = nl + 1
	end
	if #out == 0 then
		out[1] = ""
	end
	return out
end

local function setCanvasText(text)
	applyingServerEdit = true
	_G.MacroCompanionCanvas:SetText(text)
	applyingServerEdit = false
	MacroCompanion_OnCanvasChanged()
end

-- ------------------------------------------------------------ history

local function historyChild()
	return _G.MacroCompanionHistoryChild
end

local function historyScroll()
	return _G.MacroCompanionHistoryScroll
end

local function renderEntry(entry, yOffset)
	local color = KIND_COLORS[entry.kind] or KIND_COLORS.system
	local visual = wrapText(entry.text, WRAP_WIDTH)
	local y = yOffset
	for _, line in ipairs(visual) do
		local fs = historyChild():CreateFontString(
			nil, "ARTWORK", "GameFontHighlightSmall")
		fs:SetWidth(CHILD_WIDTH)
		fs:SetJustifyH("LEFT")
		fs:SetHeight(LINE_HEIGHT)
		fs:SetPoint("TOPLEFT", 0, -y)
		fs:SetText(color .. escapePipes(line))
		historyFrames[#historyFrames + 1] = fs
		y = y + LINE_HEIGHT
	end
	return y + ENTRY_GAP
end

local function updateHistoryScroll(autoScroll)
	local child = historyChild()
	local scroll = historyScroll()
	if not child or not scroll then
		return
	end
	child:SetHeight(historyContentHeight)
	if scroll.UpdateScrollChildRect then
		scroll:UpdateScrollChildRect()
	end
	if autoScroll and scroll.SetVerticalScroll then
		local visible = scroll:GetHeight()
		if historyContentHeight > visible then
			scroll:SetVerticalScroll(
				historyContentHeight - visible)
		else
			scroll:SetVerticalScroll(0)
		end
	end
end

local function rebuildHistory()
	for _, fs in ipairs(historyFrames) do
		fs:SetParent(nil)
	end
	historyFrames = {}
	historyContentHeight = 0
	for _, entry in ipairs(history) do
		historyContentHeight =
			renderEntry(entry, historyContentHeight)
	end
	updateHistoryScroll(false)
end

local function pruneHistory()
	if #history <= HISTORY_LIMIT then
		return
	end
	local drop = #history - HISTORY_LIMIT
	local kept = {}
	for i = drop + 1, #history do
		kept[#kept + 1] = history[i]
	end
	history = kept
	rebuildHistory()
end

function MacroCompanion_AddHistory(text, kind)
	text = trim(tostring(text or ""))
	if text == "" then
		return
	end
	history[#history + 1] = { text = text, kind = kind or "system" }
	historyContentHeight =
		renderEntry(history[#history], historyContentHeight)
	updateHistoryScroll(true)
	pruneHistory()
end

function MacroCompanion_HistoryWheel(self, delta)
	if not self.SetVerticalScroll then
		return
	end
	local child = historyChild()
	if not child then
		return
	end
	local step = 24
	if delta and delta < 0 then
		step = -step
	end
	local offset = self:GetVerticalScroll() or 0
	offset = offset - step
	local maxOffset = child:GetHeight() - self:GetHeight()
	if maxOffset < 0 then
		maxOffset = 0
	end
	if offset < 0 then
		offset = 0
	end
	if offset > maxOffset then
		offset = maxOffset
	end
	self:SetVerticalScroll(offset)
end

-- ------------------------------------------------------------- protocol

-- The client may split the wire at the first tab (prefix field
-- "LLMC", msg field "OP~payload") or deliver it whole
-- (msg "LLMC\tOP~payload", whatever the prefix field holds).
-- Resolve both shapes; ignore anything else.
local function wireRest(s)
	if type(s) ~= "string" then
		return nil
	end
	local t = s:gsub("^%s+", "")
	if t:sub(1, #PREFIX) ~= PREFIX then
		return nil
	end
	return (t:sub(#PREFIX + 1):gsub("^[\t ]+", ""))
end

local function extractWire(a, b)
	local ra = wireRest(a)
	if ra then
		if ra ~= "" then
			return ra
		end
		-- prefix field is exactly the prefix: the payload
		-- follows in the message field.
		if type(b) == "string" and b ~= "" then
			return b
		end
	end
	local rb = wireRest(b)
	if rb and rb ~= "" then
		return rb
	end
	return nil
end

-- Canvas edits from the server, applied line-by-line like the
-- LLM's harness would. Every mutation is logged so the player
-- sees what changed.
local function applyEdit(lineNo, newText)
	local canvas = _G.MacroCompanionCanvas
	local lines = splitLines(canvas:GetText() or "")
	if lineNo < 1 or lineNo > #lines then
		MacroCompanion_AddHistory(string.format(
			"Edit skipped: line %d does not exist (%d lines).",
			lineNo, #lines), "note")
		return
	end
	lines[lineNo] = newText
	setCanvasText(table.concat(lines, "\n"))
	MacroCompanion_AddHistory(string.format(
		"Edited line %d: %s", lineNo, newText), "edit")
end

local function applyInsert(afterNo, newText)
	local canvas = _G.MacroCompanionCanvas
	local lines = splitLines(canvas:GetText() or "")
	if afterNo < 0 or afterNo > #lines then
		MacroCompanion_AddHistory(string.format(
			"Insert skipped: after line %d does not exist (%d lines).",
			afterNo, #lines), "note")
		return
	end
	table.insert(lines, afterNo + 1, newText)
	setCanvasText(table.concat(lines, "\n"))
	MacroCompanion_AddHistory(string.format(
		"Inserted after line %d: %s", afterNo, newText),
		"edit")
end

local function applyDelete(lineNo)
	local canvas = _G.MacroCompanionCanvas
	local lines = splitLines(canvas:GetText() or "")
	if lineNo < 1 or lineNo > #lines then
		MacroCompanion_AddHistory(string.format(
			"Delete skipped: line %d does not exist (%d lines).",
			lineNo, #lines), "note")
		return
	end
	local removed = table.remove(lines, lineNo)
	setCanvasText(table.concat(lines, "\n"))
	MacroCompanion_AddHistory(string.format(
		"Deleted line %d: %s", lineNo, removed), "edit")
end

local function handleOpcode(op, payload)
	if op == "HELLO" then
		MacroCompanion_AddHistory(
			"Connected to the server macro assistant (protocol "
			.. PROTOCOL_VERSION .. ").", "system")
	elseif op == "ASK_REPLY" then
		MacroCompanion_AddHistory(payload, "assistant")
	elseif op == "EDIT" then
		local lineNo, newText = payload:match("^(%d+)~(.*)$")
		if lineNo then
			applyEdit(tonumber(lineNo), newText)
		else
			MacroCompanion_AddHistory(
				"Malformed EDIT payload: " .. payload, "error")
		end
	elseif op == "INSERT" then
		local afterNo, newText = payload:match("^(%d+)~(.*)$")
		if afterNo then
			applyInsert(tonumber(afterNo), newText)
		else
			MacroCompanion_AddHistory(
				"Malformed INSERT payload: " .. payload, "error")
		end
	elseif op == "DELETE" then
		local lineNo = tonumber(payload)
		if lineNo then
			applyDelete(lineNo)
		else
			MacroCompanion_AddHistory(
				"Malformed DELETE payload: " .. payload,
				"error")
		end
	elseif op == "MACRO_BEGIN" then
		canvasBurst = true
		setCanvasText("")
	elseif op == "MACRO" then
		local canvas = _G.MacroCompanionCanvas
		local current = canvas:GetText() or ""
		if not canvasBurst then
			canvasBurst = true
			current = ""
		end
		applyingServerEdit = true
		canvas:SetText(current == "" and payload
			or current .. "\n" .. payload)
		applyingServerEdit = false
		MacroCompanion_OnCanvasChanged()
	elseif op == "MACRO_DONE" then
		canvasBurst = false
		canvasDirty = false
		MacroCompanion_OnCanvasChanged()
		MacroCompanion_AddHistory(
			"Canvas reconciled - edit it, then Copy and paste into a macro.",
			"system")
	elseif op == "MACRO_NOTE" then
		MacroCompanion_AddHistory(payload, "note")
	elseif op == "ERROR" then
		MacroCompanion_AddHistory(payload, "error")
	else
		MacroCompanion_AddHistory(
			"Unhandled LLMC message: " .. op
			.. (payload ~= "" and (" ~ " .. payload) or ""),
			"system")
	end
end

local function OnChatMsgAddon(self, event, prefix, msg)
	local rest = extractWire(prefix, msg)
	if not rest then
		return
	end
	local op, payload = rest:match("^([^~]+)~?(.*)$")
	if not op or op == "" then
		return
	end
	handleOpcode(op, payload or "")
end

-- The existing CHATTER_ADDON protocol speaks as visible system
-- lines. This addon does not implement that UI, so it swallows
-- the lines to keep chat clean; a real Chatter Companion filter
-- would behave the same way and the two can coexist. Exception:
-- ERROR lines belong to whoever typed the .llmc command — they
-- are decoded into the conversation pane instead of vanishing.
--
-- 3.3.5a filter contract (ChatFrame.lua: a filter that returns
-- truthy BLOCKS the message and ends the filter chain, so later
-- filters — other addons' system-message capture — never run;
-- returning false keeps it and lets the chain continue). Only
-- CHATTER_ADDON lines return true; every other message returns
-- false so the rest of the chain (AzerothAdmin, etc.) still sees
-- it.
--
-- Defensive on purpose: scan every string argument instead of
-- assuming one layout, because the filter call shape of
-- CHAT_MSG_SYSTEM differs between the Blizzard pipeline and
-- chat replacements (ElvUI is in the active addon set).
local function percentDecode(text)
	return (text:gsub("%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end))
end

local function filterChatterAddonLines(...)
	for i = 1, select("#", ...) do
		local a = select(i, ...)
		if type(a) == "string"
			and a:find("CHATTER_ADDON", 1, true) == 1 then
			local _, _, payload =
				a:find("^CHATTER_ADDON ERROR %w+ (.+)$")
			if payload then
				MacroCompanion_AddHistory(
					percentDecode(payload), "error")
			end
			return true
		end
	end
	return false
end

-- ------------------------------------------------------------- canvas

-- Upload the canvas whenever it drifted from what the server
-- last sent, so the LLM edits the player's real lines. Percent
-- encoded, chunked like the module's existing put protocol.
local function uploadCanvasIfNeeded()
	local canvas = _G.MacroCompanionCanvas
	local text = canvas:GetText() or ""
	if not canvasDirty or trim(text) == "" then
		return
	end
	local encoded = percentEncode(text)
	local total = math.ceil(#encoded / MAX_CHUNK_CHARS)
	for i = 0, total - 1 do
		local chunk = encoded:sub(
			i * MAX_CHUNK_CHARS + 1,
			(i + 1) * MAX_CHUNK_CHARS)
		SendChatMessage(string.format(
			".llmc companion canvasput %d %d %s",
			i + 1, total, chunk), "SAY")
	end
	canvasDirty = false
end

function MacroCompanion_OnCanvasChanged()
	local canvas = _G.MacroCompanionCanvas
	local text = canvas:GetText() or ""
	if MacroCompanionDB then
		MacroCompanionDB.draft = text
	end
	if not applyingServerEdit then
		canvasDirty = true
	end
	local n = 0
	if text ~= "" then
		n = canvas.GetNumLetters and canvas:GetNumLetters()
			or #text
	end
	local lines = 0
	if text ~= "" then
		lines = select(2, text:gsub("\n", "")) + 1
	end
	local counter = _G.MacroCompanionCounterText
	if not counter then
		return
	end
	local suffix = ""
	local r, g, b = 0.3, 0.9, 0.3
	if n >= 255 then
		suffix = "  LIMIT"
		r, g, b = 1.0, 0.35, 0.35
	elseif n >= 200 then
		r, g, b = 1.0, 0.8, 0.2
	end
	counter:SetText(string.format(
		"|cff%02x%02x%02x%d/255 - %d line%s%s|r",
		math.floor(r * 255), math.floor(g * 255),
		math.floor(b * 255), n, lines,
		lines == 1 and "" or "s", suffix))
end

function MacroCompanion_ClearCanvas()
	setCanvasText("")
	canvasDirty = false
	if MacroCompanionDB then
		MacroCompanionDB.draft = ""
	end
end

function MacroCompanion_OpenMacroEditor()
	-- ShowMacroFrame() is the client's own entry point (the main
	-- menu Macros button calls it): it loads Blizzard_MacroUI on
	-- demand and shows the panel.
	if ShowMacroFrame then
		ShowMacroFrame()
	elseif MacroFrame_Show then
		MacroFrame_Show()
	end
	MacroCompanion_AddHistory(
		"Macro editor opened - create or edit a macro, "
		.. "then paste with Ctrl+V.", "system")
end

-- 3.3.5a exposes no clipboard API to addons: the client copies
-- an edit box's highlighted text to the system clipboard only from
-- its key handler (Ctrl+C / Ctrl+X / Ctrl+Insert / Shift+Delete).
-- So Copy focuses the canvas and selects everything; one Ctrl+C
-- completes the copy. Focus/selection are re-asserted on the next
-- frame because the button's mouse-up can move focus after OnClick.
function MacroCompanion_CopyCanvas()
	local canvas = _G.MacroCompanionCanvas
	local text = canvas:GetText() or ""
	if trim(text) == "" then
		MacroCompanion_AddHistory(
			"Canvas is empty - nothing to copy.", "error")
		return
	end
	local function selectAll()
		canvas:SetFocus()
		canvas:HighlightText(0, -1)
	end
	selectAll()
	if _G.MacroCompanionFrame then
		_G.MacroCompanionFrame._copyRefocusTimer = 0.05
	end
	if UIErrorsFrame then
		UIErrorsFrame:AddMessage(
			"Macro canvas selected - press Ctrl+C to copy",
			1, 0.82, 0, 2)
	end
	MacroCompanion_AddHistory(
		"Canvas selected - press Ctrl+C to copy (WoW 3.3.5a has "
		.. "no direct clipboard API), then paste into a macro "
		.. "with Ctrl+V.", "system")
end

function MacroCompanion_OnUpdate(self, elapsed)
	if self._copyRefocusTimer then
		self._copyRefocusTimer =
			self._copyRefocusTimer - elapsed
		if self._copyRefocusTimer <= 0 then
			self._copyRefocusTimer = nil
			local canvas = _G.MacroCompanionCanvas
			if canvas then
				canvas:SetFocus()
				canvas:HighlightText(0, -1)
			end
		end
	end
end

-- ------------------------------------------------------------ input

function MacroCompanion_SendInput()
	local input = _G.MacroCompanionInputBox
	local text = trim(input:GetText() or "")
	if text == "" then
		return
	end
	if #text > MAX_ASK_CHARS then
		text = text:sub(1, MAX_ASK_CHARS)
		MacroCompanion_AddHistory(
			"Request truncated to " .. MAX_ASK_CHARS
			.. " characters (the 3.3.5 client caps chat lines).",
			"note")
	end
	input:SetText("")
	MacroCompanion_AddHistory(text, "you")
	if macroMode then
		-- Direct .llmc macro generation; the canvas upload is
		-- irrelevant to that pipeline.
		SendChatMessage(".llmc macro " .. text, "SAY")
		return
	end
	uploadCanvasIfNeeded()
	SendChatMessage(".llmc companion ask " .. text, "SAY")
end

function MacroCompanion_OnMacroModeClick(self)
	macroMode = not macroMode
	self:SetText("Macro mode: " .. (macroMode and "ON" or "OFF"))
	MacroCompanion_AddHistory(
		macroMode
		and "Macro mode ON: sends a fresh .llmc macro request; the result arrives as visible system lines (that path works without any addon)."
		or "Macro mode OFF: sends via .llmc companion ask; answers ride hidden packets into this pane.",
		"system")
end

-- ------------------------------------------------------------- layout

local function savePosition()
	if not frame then
		return
	end
	local x, y = frame:GetCenter()
	if x and y then
		MacroCompanionDB.x = x
		MacroCompanionDB.y = y
	end
end

local function restorePosition()
	if not frame or not MacroCompanionDB.x then
		return
	end
	frame:ClearAllPoints()
	frame:SetPoint("CENTER", UIParent, "CENTER",
		MacroCompanionDB.x - UIParent:GetWidth() / 2,
		MacroCompanionDB.y - UIParent:GetHeight() / 2)
end

function MacroCompanion_OnHide()
	savePosition()
end

-- -------------------------------------------------------------- setup

local function toggleWindow()
	if frame:IsShown() then
		frame:Hide()
	else
		restorePosition()
		frame:Show()
		_G.MacroCompanionInputBox:SetFocus()
	end
end

SLASH_MACROCOMPANION1 = "/macrocompanion"
SLASH_MACROCOMPANION2 = "/llmc"
SlashCmdList["MACROCOMPANION"] = function(msg)
	msg = trim(msg or ""):lower()
	if msg == "clear" then
		MacroCompanion_ClearCanvas()
		MacroCompanion_AddHistory("Canvas cleared.", "system")
	elseif msg == "help" then
		MacroCompanion_AddHistory(
			"/llmc toggles this window. Type a macro request or a "
			.. "refinement ('now make shift do cleave'); the LLM "
			.. "edits the canvas line by line. Macro mode ON "
			.. "sends a fresh .llmc macro request instead. The "
			.. "canvas holds up to 255 characters, the 3.3.5a "
			.. "macro limit. Copy selects it for Ctrl+C; Open "
			.. "Macro Editor opens the Macros window to paste "
			.. "into. Escape clears the input, and closes the "
			.. "window when it is empty.", "system")
	else
		toggleWindow()
	end
end

function MacroCompanion_OnLoad(self)
	frame = self
	MacroCompanionDB = MacroCompanionDB or {}

	self:RegisterEvent("ADDON_LOADED")
	self:RegisterEvent("PLAYER_LOGIN")
	self:RegisterEvent("CHAT_MSG_ADDON")
	self:SetScript("OnEvent", function(self, event, ...)
		if event == "ADDON_LOADED" then
			local addon = ...
			if addon ~= ADDON_NAME then
				return
			end
			if MacroCompanionDB.draft
				and MacroCompanionDB.draft ~= "" then
				applyingServerEdit = true
				_G.MacroCompanionCanvas:SetText(
					MacroCompanionDB.draft)
				applyingServerEdit = false
				canvasDirty = true
			end
			MacroCompanion_OnCanvasChanged()
			restorePosition()
		elseif event == "PLAYER_LOGIN" then
			MacroCompanion_AddHistory(
				"Welcome! Describe the macro you want, e.g. "
				.. "'warrior macro: revenge into heroic strike, "
				.. "resets after combat'. Refine it afterwards - "
				.. "the LLM edits the canvas line by line.",
				"system")
			SendChatMessage(".llmc companion hello", "SAY")
		elseif event == "CHAT_MSG_ADDON" then
			OnChatMsgAddon(self, event, ...)
		end
	end)

	self:SetScript("OnUpdate", MacroCompanion_OnUpdate)

	local scroll = _G.MacroCompanionHistoryScroll
	if scroll then
		scroll:SetScript("OnMouseWheel",
			MacroCompanion_HistoryWheel)
	end

	if ChatFrame_AddMessageEventFilter then
		ChatFrame_AddMessageEventFilter(
			"CHAT_MSG_SYSTEM", filterChatterAddonLines)
	end
end
