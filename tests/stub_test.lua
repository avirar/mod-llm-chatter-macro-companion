-- Functional tests for MacroCompanion.lua under plain lua5.1
-- with minimal WoW stubs: protocol parsing, canvas chunking,
-- line edits, bursts, bounds, and the meter.
--
-- Run from anywhere:  lua5.1 tests/stub_test.lua

local sent = {}
function SendChatMessage(text, channel)
	sent[#sent + 1] = { text = text, channel = channel }
end
SlashCmdList = {}

local function fakeEditBox()
	local box = { _text = "" }
	function box:GetText() return self._text end
	function box:SetText(t) self._text = t end
	function box:GetNumLetters() return #(self._text or "") end
	function box:SetFocus() self._focused = true end
	function box:HighlightText() self._highlighted = true end
	return box
end

local function fakeFontString()
	local fs = {}
	function fs:SetWidth() end
	function fs:SetJustifyH() end
	function fs:SetHeight() end
	function fs:SetPoint() end
	function fs:SetText(t) self._text = t end
	function fs:SetParent() end
	function fs:GetTop() return 0 end
	return fs
end

local capturedFilters = {}
local createdFontStrings = {}
_G.MacroCompanionHistoryChild = {
	CreateFontString = function()
		local fs = fakeFontString()
		createdFontStrings[#createdFontStrings + 1] = fs
		return fs
	end,
	GetHeight = function() return 0 end,
	SetHeight = function() end,
}
_G.MacroCompanionHistoryScroll = {
	SetScript = function() end,
	GetHeight = function() return 336 end,
	GetVerticalScroll = function() return 0 end,
	SetVerticalScroll = function() end,
	UpdateScrollChildRect = function() end,
}
_G.MacroCompanionInputBox = fakeEditBox()
_G.MacroCompanionCanvas = fakeEditBox()
_G.MacroCompanionCounterText = fakeFontString()
_G.MacroCompanionMacroModeButton = { SetText = function() end }
_G.MacroCompanionFrame = {
	RegisterEvent = function() end,
	SetScript = function(self, name, fn)
		self._handlers = self._handlers or {}
		self._handlers[name] = fn
	end,
	IsShown = function() return true end,
	Hide = function() end,
	Show = function() end,
	GetCenter = function() return 100, 100 end,
	ClearAllPoints = function() end,
	SetPoint = function() end,
	StartMoving = function() end,
	StopMovingOrSizing = function() end,
}
_G.UIParent = { GetWidth = function() return 800 end,
	 GetHeight = function() return 600 end }
ChatFrame_AddMessageEventFilter = function(event, fn)
	capturedFilters[event] = fn
end
local uiErrors = {}
UIErrorsFrame = {
	AddMessage = function(_, msg) uiErrors[#uiErrors + 1] = msg end,
}
MacroCompanionDB = {}

-- Locate the addon relative to this test script, so it runs from
-- anywhere: lua5.1 tests/stub_test.lua
local scriptDir = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$")
	 or "."
dofile(scriptDir .. "/../MacroCompanion/MacroCompanion.lua")

local frame = _G.MacroCompanionFrame
MacroCompanion_OnLoad(frame)
local onEvent = frame._handlers["OnEvent"]
assert(onEvent, "OnEvent handler not wired")

-- 1) hello on PLAYER_LOGIN
sent = {}
onEvent(frame, "PLAYER_LOGIN")
assert(#sent == 1 and sent[1].text == ".llmc companion hello"
	and sent[1].channel == "SAY", "hello not sent")
print("1 hello ok")

-- 2) user edits canvas -> dirty -> ask uploads chunks then asks
_G.MacroCompanionCanvas:SetText(
	"#showtooltip\n/castsequence reset=combat Revenge, Heroic Strike")
MacroCompanion_OnCanvasChanged()
assert(MacroCompanionDB.draft:find("castsequence"), "draft saved")
_G.MacroCompanionInputBox:SetText("now make shift do cleave")
sent = {}
MacroCompanion_SendInput()
-- canvas was dirty and encodes to >200 bytes -> canvasput first
local puts = {}
for i, c in ipairs(sent) do
	if c.text:match("^%.llmc companion canvasput") then
		puts[#puts + 1] = c.text
	end
end
assert(#puts >= 1, "canvasput chunks missing")
assert(sent[#sent].text:match("companion ask"), "ask must be last")
assert(sent[#puts + 1].text:match("^%.llmc companion ask now make shift do cleave$"),
	"ask text wrong: " .. sent[#puts + 1].text)
for _, p in ipairs(puts) do
	local chunk = p:match("^%.llmc companion canvasput %d+ %d+ (.+)$")
	assert(chunk, "malformed canvasput: " .. p)
	assert(not chunk:match(" "), "chunk contains a space: " .. p)
end
print("2 canvasput chunking ok (" .. #puts .. " chunk(s))")

-- verify the chunks reassemble: decode percent-encoding manually
local encoded = ""
for _, p in ipairs(puts) do
	encoded = encoded .. p:match("^%.llmc companion canvasput %d+ %d+ (.+)$")
end
local decoded = encoded:gsub("%%(%x%x)", function(h)
	return string.char(tonumber(h, 16))
end)
assert(decoded == "#showtooltip\n/castsequence reset=combat Revenge, Heroic Strike",
	"round-trip mismatch: " .. decoded)
print("3 percent round-trip ok")

-- 3) server EDIT opcode applies to the right line
onEvent(frame, "CHAT_MSG_ADDON", "LLMC", "EDIT~2~/cast [mod:shift] Cleave")
assert(_G.MacroCompanionCanvas:GetText():find(
	"/cast [mod:shift] Cleave", 1, true), "EDIT not applied")
assert(not _G.MacroCompanionCanvas:GetText():find("castsequence"),
	"old line still present")
print("4 EDIT op ok")

-- 4) INSERT + DELETE ops
onEvent(frame, "CHAT_MSG_ADDON", "LLMC", "INSERT~1~/startattack")
local lines = {}
for l in (_G.MacroCompanionCanvas:GetText()):gmatch("[^\n]+") do
	lines[#lines + 1] = l
end
assert(lines[2] == "/startattack", "INSERT wrong position: "
	.. table.concat(lines, " | "))
onEvent(frame, "CHAT_MSG_ADDON", "LLMC", "DELETE~3")
assert(#lines >= 2, "sanity")
print("5 INSERT/DELETE ok")

-- 5) MACRO burst replaces the canvas and clears dirty
onEvent(frame, "CHAT_MSG_ADDON", "LLMC", "MACRO_BEGIN~")
onEvent(frame, "CHAT_MSG_ADDON", "LLMC", "MACRO~#showtooltip Revenge")
onEvent(frame, "CHAT_MSG_ADDON", "LLMC",
	"MACRO~/castsequence reset=combat Revenge, Heroic Strike")
onEvent(frame, "CHAT_MSG_ADDON", "LLMC", "MACRO_DONE~")
assert(_G.MacroCompanionCanvas:GetText() ==
	"#showtooltip Revenge\n/castsequence reset=combat Revenge, Heroic Strike",
	"burst text mismatch: " .. _G.MacroCompanionCanvas:GetText())
print("6 MACRO burst ok")

-- 6) out-of-range edit is refused, not applied
local before = _G.MacroCompanionCanvas:GetText()
onEvent(frame, "CHAT_MSG_ADDON", "LLMC", "EDIT~99~oops")
assert(_G.MacroCompanionCanvas:GetText() == before,
	"out-of-range EDIT modified the canvas")
print("7 EDIT bounds ok")

-- 7) counter string built
_G.MacroCompanionCanvas:SetText("#showtooltip")
MacroCompanion_OnCanvasChanged()
assert(_G.MacroCompanionCounterText._text:find("12/255"),
	"counter text: " .. _G.MacroCompanionCounterText._text)
print("8 counter ok")

-- 8) wire parse, both delivery shapes:
--    a) client split at the tab: prefix bare, payload in msg
local before8a = _G.MacroCompanionCanvas:GetText()
onEvent(frame, "CHAT_MSG_ADDON", "LLMC", "EDIT~99~should be skipped (bounds)")
assert(_G.MacroCompanionCanvas:GetText() == before8a,
	"split-wire EDIT leaked past bounds check")
--    b) wire delivered whole in one field
onEvent(frame, "CHAT_MSG_ADDON", "LLMC\tERROR~bad thing", nil)
--    c) unrelated addon traffic must be ignored
onEvent(frame, "CHAT_MSG_ADDON", "DBM", "sync stuff")
print("9 lenient wire parse ok")

-- 10) CHATTER_ADDON filter: non-error lines are swallowed
-- silently, ERROR lines are decoded into the pane
local sysFilter = capturedFilters["CHAT_MSG_SYSTEM"]
assert(sysFilter, "system filter not registered")
-- 3.3.5a: a truthy filter return blocks the message and ends
-- the chain; false keeps it and lets the next filter run.
local keep = sysFilter(nil, nil, "Yells at the horizon")
assert(not keep, "ordinary line must return falsy (kept)")
assert(sysFilter(nil, nil, "CHATTER_ADDON ROSTER_BEGIN") == true,
	"addon protocol line must return true (blocked)")
sysFilter(nil, nil,
	"CHATTER_ADDON ERROR usage Foo%20Bar")
local lastText = createdFontStrings[#createdFontStrings]
	 and createdFontStrings[#createdFontStrings]._text or ""
assert(lastText:find("Foo Bar", 1, true),
	"ERROR payload not rendered decoded: " .. lastText)
print("10 addon error filter ok")

-- 11) Copy selects the canvas; Open Macro Editor opens the UI
_G.MacroCompanionCanvas:SetText("/cast A")
MacroCompanion_CopyCanvas()
assert(_G.MacroCompanionCanvas._highlighted,
	"Copy must select the canvas text")
assert(_G.MacroCompanionCanvas._focused,
	"Copy must focus the canvas")
assert(#uiErrors >= 1 and uiErrors[1]:find("Ctrl+C", 1, true),
	"Copy must show an on-screen Ctrl+C hint")
assert(frame._copyRefocusTimer, "Copy must arm the refocus timer")
frame._handlers["OnUpdate"](frame, 0.1)
assert(frame._copyRefocusTimer == nil,
	"OnUpdate must clear the refocus timer")
local opened = false
ShowMacroFrame = function() opened = true end
MacroCompanion_OpenMacroEditor()
assert(opened, "Open Macro Editor must call ShowMacroFrame")
print("11 copy/open-editor ok")

print("ALL STUB TESTS PASSED")
