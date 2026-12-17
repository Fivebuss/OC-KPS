-- /lib/ksh/readline.lua
-- Just shoved my readline code into a module.
-- It does the usual stuff, line editing, history, usual keybinds
-- May be lacking

local unicode = require("unicode")
local process = require("process")

local readline = {}

-- So I dont need to spam loops and multi-instance works still
readline.__index = readline

local completion = nil
local completionRequested = false

-- It exists!
function readline.setCompletion(enabled)
	completionRequested = enabled and true or false
	if completionRequested then
		if not completion then
			completion = require("ksh.readline.completion")
		end
	else
		package.loaded["ksh.readline.completion"] = nil
		completion = nil
	end
end

function readline.reloadCompletion()
	if completion then
		completion.reload()
	end
end

local function defaultMaxLen()
	local v = polaris.config["ksh_history_length"]
	if type(v) == "number" and v > 0 then
		return math.floor(v)
	end

	return 16
end

local function utf8_chars(s)
	local i = 0
	return function()
		i = i + 1

		local c = unicode.sub(s, i, i)
		return c ~= "" and c or nil
	end
end

local function displayWidth(s)
	if unicode.wlen then
		return unicode.wlen(s)
	end
	if unicode.len then
		return unicode.len(s)
	end
	return #s
end

local function cursorLeft(session, columns)
	if columns > 0 then
		session:write_str("\27[" .. columns .. "D")
	end
end

local function cursorRight(session, columns)
	if columns > 0 then
		session:write_str("\27[" .. columns .. "C")
	end
end

function readline.new(session, opts)
	opts = opts or {}
	local self = setmetatable({}, readline)

	self.session = session
	self.prompt = opts.prompt or "> "
	self.history = opts.history or { entries = {}, maxLen = defaultMaxLen() }

	return self
end

function readline:promptString()
	if type(self.prompt) == "function" then
		return tostring(self.prompt() or "")
	end
	return tostring(self.prompt)
end

-- I wont do persistent history. No point
function readline:push(line)
	if line == nil or line == "" then return end

	local h = self.history.entries
	if h[#h] == line then return end

	local max = self.history.maxLen or 16
	if max <= 0 then return end

	if #h >= max then
		table.remove(h, 1)
	end

	h[#h + 1] = line
end

function readline:read(skipPromptDraw)
	local session = self.session

	if not session.setDiscipline then
		if not skipPromptDraw and session.write_str then
			session:write_str(self:promptString())
		end

		if session.flush then session:flush() end
		if session.clearInput then session:clearInput() end
		if session.readLine then
			return session:readLine()
		end

		return nil
	end

	local prompt = self:promptString()

	-- Fix multi-line
	local width, _ = session:getSize()
	if type(width) ~= "number" or width <= 0 then
		width = 80
	end
	local promptW = displayWidth(prompt)

	local curRelRow = 1
	local curRelCol = 1

	local function relPos(contentW)
		return math.floor(contentW / width) + 1, (contentW % width) + 1
	end

	local buf = {}
	local pos = 0
	local cycle = {}
	local hIdx = nil
	local liveBuf = ""

	local resultLine = nil
	local done = false

	local function bufferWidth(from, to)
		local w = 0
		for i = from, to do
			w = w + displayWidth(buf[i])
		end
		return w
	end

	-- aaaaaaa screen scroll broke it. Fixed finally
	local anchorRow, anchorCol
	if skipPromptDraw then
		anchorRow = session.tty.cy - (relPos(promptW) - 1)
		anchorCol = 1
	else
		anchorRow = session.tty.cy
		anchorCol = session.tty.cx
		session:write_str(prompt)
		if session.flush then session:flush() end
	end

	curRelRow, curRelCol = relPos(promptW)

	local function redrawLine()
		local line = table.concat(buf)
		local prefixW = bufferWidth(1, pos)
		local suffixW = bufferWidth(pos + 1, #buf)
		local contentW = promptW + prefixW
		local targetRow, targetCol = relPos(contentW)

		local out = {
			"\27[" .. anchorRow .. ";" .. anchorCol .. "H",
			"\27[J",
			prompt,
			line,
		}

		if suffixW > 0 then
			out[#out + 1] = "\27[" .. suffixW .. "D"
		end

		session:write_str(table.concat(out))
		anchorRow = session.tty.cy - (targetRow - 1)
		curRelRow, curRelCol = targetRow, targetCol
	end

	local undoText
	local undoPos
	local killRing

	local function saveUndo()
		undoText = table.concat(buf)
		undoPos = pos
	end

	-- Cut
	local function killRange(from, to)
		if to <= from then return end
		killRing = table.concat(buf, "", from + 1, to)
		for i = to, from + 1, -1 do table.remove(buf, i) end
		pos = from
		redrawLine()
	end

	-- CTRL+_
	local function undo()
		if undoText == nil then return end
		local text = undoText
		local p = undoPos
		undoText = nil
		undoPos = nil
		buf = {}
		for c in utf8_chars(text) do buf[#buf + 1] = c end
		pos = p
		redrawLine()
	end

	local function resetHistoryNavigation()
		hIdx = nil
		liveBuf = table.concat(buf)
	end

	local function replaceBuffer(text)
		saveUndo()
		buf = {}
		for c in utf8_chars(text) do
			buf[#buf + 1] = c
		end

		pos = #buf
	end

	local function historyUp()
		local h = self.history.entries
		if #h == 0 then return end

		if hIdx == nil then
			liveBuf = table.concat(buf)
			hIdx = #h
		else
			hIdx = math.max(1, hIdx - 1)
		end

		replaceBuffer(h[hIdx])
		redrawLine()
	end

	local function historyDown()
		local h = self.history.entries
		if hIdx == nil then return end

		if hIdx >= #h then
			hIdx = nil
			saveUndo()
			buf = {}
			for c in utf8_chars(liveBuf) do
				buf[#buf + 1] = c
			end
			pos = #buf
		else
			hIdx = hIdx + 1
			replaceBuffer(h[hIdx])
		end

		redrawLine()
	end

	-- nil/eof mess
	local function finish(line, newline)
		resultLine = line
		done = true
		if newline ~= false then
			session:write_str("\n")
		end
	end

	-- Backspace
	local function handleBackspace()
		if pos > 0 then
			saveUndo()
			table.remove(buf, pos)
			pos = pos - 1
			resetHistoryNavigation()
			if pos == #buf then
				if session.attributes.echo then
					session:write_str("\27[D \27[D")
				end
				curRelRow, curRelCol = relPos(promptW + bufferWidth(1, pos))
			else
				redrawLine()
			end
		end
	end

	-- Delete
	local function handleDelete()
		if pos < #buf then
			saveUndo()
			table.remove(buf, pos + 1)
			resetHistoryNavigation()
			redrawLine()
		end
	end

	-- Ctrl A, home
	local function handleHome()
		pos = 0
		redrawLine()
	end

	-- Ctrl E, end
	local function handleEnd()
		pos = #buf
		redrawLine()
	end

	-- Navigating around
	local function moveLeft()
		if pos > 0 then
			local ch = buf[pos]
			pos = pos - 1
			cursorLeft(session, displayWidth(ch))
			curRelRow, curRelCol = relPos(promptW + bufferWidth(1, pos))
		end
	end

	local function moveRight()
		if pos < #buf then
			local ch = buf[pos + 1]
			pos = pos + 1
			cursorRight(session, displayWidth(ch))
			curRelRow, curRelCol = relPos(promptW + bufferWidth(1, pos))
		end
	end

	-- Ctrl D
	local function handleCtrlD()
		if #buf == 0 then
			finish(nil)
		else
			saveUndo()
			table.remove(buf, pos + 1)
			resetHistoryNavigation()
			redrawLine()
		end
	end

	-- CTRL+W
	local function killWord()
		local start = pos
		while start > 0 and buf[start]:match("[A-Za-z]") do
			start = start - 1
		end
		if start < pos then
			saveUndo()
			killRange(start, pos)
			resetHistoryNavigation()
		end
	end

	-- CTRL+K
	local function killToEnd()
		if pos < #buf then
			saveUndo()
			killRange(pos, #buf)
			resetHistoryNavigation()
		end
	end

	-- CTRL+U
	local function killToStart()
		if pos > 0 then
			saveUndo()
			killRange(0, pos)
			resetHistoryNavigation()
		end
	end

	-- CTRL+Y
	local function paste()
		if killRing and killRing ~= "" then
			saveUndo()
			local pasted = {}
			for c in utf8_chars(killRing) do pasted[#pasted + 1] = c end
			for i = #pasted, 1, -1 do table.insert(buf, pos + 1, pasted[i]) end

			pos = pos + #pasted
			resetHistoryNavigation()
			redrawLine()
		end
	end

	-- Who is this? Send it
	local function complete()
		if completion then
			saveUndo()
			local newPos = completion.complete(buf, pos, cycle)
			if newPos then
				pos = newPos
				redrawLine()
			else
				undoText = nil
				undoPos = nil
			end
		end
	end

	-- Ctrl L, finally it was bugging me
	local function clearScreen()
		session.tty:clear()
		session:write_str(prompt)
		anchorRow, anchorCol = 1, 1
		curRelRow, curRelCol = relPos(promptW)
		redrawLine()
	end

	-- Enter
	local function handleEnter()
		finish(table.concat(buf))
	end

	-- My life is easier
	local handlers = {
		editing = {
			[8] = handleBackspace,
			[127] = handleDelete,
			[4] = handleCtrlD,
			[23] = killWord,
			[11] = killToEnd,
			[21] = killToStart,
			[25] = paste,
			[31] = undo,
		},

		navigation = {
			[1] = handleHome,
			[5] = handleEnd,
			[2] = moveLeft,
			[6] = moveRight,
			[16] = historyUp,
			[14] = historyDown,
		},

		commands = {
			[9] = complete,
			[12] = clearScreen,
			[13] = handleEnter,
		},

		keys = {
			[200] = historyUp,
			[208] = historyDown,
			[203] = moveLeft,
			[205] = moveRight,
			[211] = handleDelete,
			[199] = handleHome,
			[207] = handleEnd,
		},
	}

	local disc = {}

	function disc.onKeyDown(_, _, char, code)
		if done then return true end
		if session.attributes.xoff then return true end

		if completionRequested then
			if not completion then
				completion = require("ksh.readline.completion")
			end
		else
			if completion then
				package.loaded["ksh.readline.completion"] = nil
				completion = nil
				cycle.list = nil
			end
		end

		if char == 0 then
			local handler = handlers.keys[code]
			if handler then handler() end
			return true
		end

		local handler = handlers.editing[char] or handlers.navigation[char] or handlers.commands[char]
		if handler then
			handler()
			return true
		end

		if char < 32 then
			finish("", false)
			return false
		end

		-- Hey look invalid characters cant happen (in theory)
		if char < 0 or char > 0x10FFFF or (char >= 0xD800 and char <= 0xDFFF) then
			return true
		end

		local ch = (char > 255 and unicode.char or string.char)(char)
		saveUndo()
		table.insert(buf, pos + 1, ch)
		pos = pos + 1
		resetHistoryNavigation()

		if pos == #buf then
			if session.attributes.echo then
				session:write_str(ch)
			end
			curRelRow, curRelCol = relPos(promptW + bufferWidth(1, pos))
		else
			redrawLine()
		end
		return true
	end

	function disc.onClipboard(_, _, text)
		if done then return true end

		-- OpenComputers clipboard handling is pure ass
		-- So no multi-line paste for you (WHY DOES IT ARRIVE AS SEPERATE EVENTS)
		text = text:gsub("\r\n", "\n"):gsub("\r", "\n")

		local pasted = {}
		for c in utf8_chars(text) do
			pasted[#pasted + 1] = c
		end

		saveUndo()
		for i = #pasted, 1, -1 do
			table.insert(buf, pos + 1, pasted[i])
		end

		pos = pos + #pasted
		resetHistoryNavigation()

		local lineEnd = nil
		for i, c in ipairs(buf) do
			if c == "\n" then
				lineEnd = i
				break
			end
		end

		if lineEnd then
			finish(table.concat(buf, "", 1, lineEnd - 1))
			return true
		end

		redrawLine()
		return true
	end

	-- Fix flickering
	local prevDisc = nil
	if session.setDiscipline then
		prevDisc = session.tty.discipline
	end

	session:setDiscipline(disc)

	-- This is a better solution
	while not done do
		process.yield()
	end

	session:removeDiscipline()
	if prevDisc then
		session:setDiscipline(prevDisc)
	end

	if resultLine == nil then return nil end
	self:push(resultLine)
	return resultLine
end

return readline
