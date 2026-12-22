---@diagnostic disable: cast-local-type
-- /lib/ksh/readline.lua
-- It does the expected things, line editing, history, usual keybinds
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

local function chars(s)
	local t = {}
	local i = 0
	while true do
		i = i + 1
		local c = unicode.sub(s, i, i)
		if c == "" then return t end
		t[i] = c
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

local function cursor(session, columns, dir)
	if columns > 0 then
		session:write_str("\27[" .. columns .. dir)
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

	local function relPos(contentW)
		return math.floor(contentW / width) + 1, (contentW % width) + 1
	end

	local buf, pos = {}, 0
	local ctrlHeld, altHeld = false, false
	local cycle = {}
	local hIdx = nil
	local liveBuf = ""
	local undoText, undoPos, killRing
	local resultLine = nil
	local done = false

	local function invalidateCompletion()
		cycle.list = nil
		cycle.applied = nil
		cycle.dirQueue = nil
		cycle.dirQueueIdx = nil
		cycle.fileMode = nil
	end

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

	local function redrawLine()
		local prefixW = bufferWidth(1, pos)
		local suffixW = bufferWidth(pos + 1, #buf)
		local targetRow = relPos(promptW + prefixW)

		local out = {
			"\27[" .. anchorRow .. ";" .. anchorCol .. "H",
			"\27[J",
			prompt,
			table.concat(buf),
		}

		if suffixW > 0 then
			out[#out + 1] = "\27[" .. suffixW .. "D"
		end

		session:write_str(table.concat(out))
		anchorRow = session.tty.cy - (targetRow - 1)
	end

	-- I think this is how words get defined
	local WORD, NOT_WORD = "[A-Za-z0-9]", "[^A-Za-z0-9]"
	local SPACE = "%s"

	local function isWord(c) return c and c:match(WORD) end

	local function skipForward(i, pat)
		while i < #buf and buf[i + 1]:match(pat) do i = i + 1 end
		return i
	end

	local function skipBack(i, pat)
		while i > 0 and buf[i]:match(pat) do i = i - 1 end
		return i
	end

	local function wordEndForward(from)
		return skipForward(skipForward(from, NOT_WORD), WORD)
	end

	-- alt +ucf
	local function findWordEndForward()
		local s = skipForward(pos, NOT_WORD)
		if s >= #buf then return nil end
		return s, skipForward(s, WORD)
	end

	local function appendRange(dst, from, to)
		for k = from, to do dst[#dst + 1] = buf[k] end
		return dst
	end

	local function saveUndo()
		undoText = table.concat(buf)
		undoPos = pos
	end

	local function removeRange(from, to)
		for k = to, from + 1, -1 do table.remove(buf, k) end
	end

	local function resetHistoryNavigation()
		hIdx = nil
		liveBuf = table.concat(buf)
	end

	local function commitEdit()
		invalidateCompletion()
		resetHistoryNavigation()
		redrawLine()
	end

	local function killRange(from, to, kill)
		if to <= from then return end
		saveUndo()
		if kill ~= false then
			killRing = table.concat(buf, "", from + 1, to)
		end

		removeRange(from, to)
		pos = from
		commitEdit()
	end

	-- I might reuse buffer
	local function setBuffer(text, p)
		local t = chars(text)
		for k = #buf, 1, -1 do buf[k] = nil end
		for k, c in ipairs(t) do buf[k] = c end

		pos = p or #buf
		invalidateCompletion()
	end

	local function insertText(text)
		saveUndo()
		local t = chars(text)
		for i = #t, 1, -1 do table.insert(buf, pos + 1, t[i]) end
		pos = pos + #t

		invalidateCompletion()
		resetHistoryNavigation()
	end

	-- CTRL+_
	local function undo()
		if undoText == nil then return end
		local text, p = undoText, undoPos
		undoText, undoPos = nil, nil

		setBuffer(text, p)
		redrawLine()
	end

	local function replaceBuffer(text)
		saveUndo()
		setBuffer(text)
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
			setBuffer(liveBuf)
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
			invalidateCompletion()

			pos = pos - 1
			resetHistoryNavigation()
			if pos == #buf then
				if session.attributes.echo then
					session:write_str("\27[D \27[D")
				end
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
			commitEdit()
		end
	end

	-- Ctrl A, home
	local function handleHome()
		pos = 0
		invalidateCompletion()
		redrawLine()
	end

	-- Ctrl E, end
	local function handleEnd()
		pos = #buf
		invalidateCompletion()
		redrawLine()
	end

	-- Navigating around
	local function moveLeft()
		if pos > 0 then
			local ch = buf[pos]
			pos = pos - 1
			invalidateCompletion()
			cursor(session, displayWidth(ch), "D")
		end
	end

	local function moveRight()
		if pos < #buf then
			local ch = buf[pos + 1]
			pos = pos + 1
			invalidateCompletion()
			cursor(session, displayWidth(ch), "C")
		end
	end

	-- ALT+B/CTRL + arrowleft
	local function wordLeft()
		if pos > 0 then
			local start = skipBack(skipBack(pos, NOT_WORD), WORD)
			cursor(session, bufferWidth(start + 1, pos), "D")
			pos = start
			invalidateCompletion()
		end
	end

	-- ALT+F/CTRL + arrowright
	local function wordRight()
		if pos < #buf then
			local stop = wordEndForward(pos)
			cursor(session, bufferWidth(pos + 1, stop), "C")
			pos = stop
			invalidateCompletion()
		end
	end

	-- ALT+L / U / C
	local function mapWord(first, rest)
		local s, e = findWordEndForward()
		if not s or (rest and s >= e) then return end

		saveUndo()
		for k = s + 1, e do
			buf[k] = (rest and k == s + 1 and rest or first)(buf[k])
		end

		pos = e
		commitEdit()
	end

	-- I dont really use it but CTRL+T
	local function transposeChars()
		if #buf < 2 then return end

		local i = math.min(pos, #buf - 1)
		if i < 1 then return end

		saveUndo()
		buf[i], buf[i + 1] = buf[i + 1], buf[i]
		pos = i + 1
		commitEdit()
	end

	-- This is a big guy, ALT+T
	local function transposeWords()
		local e2
		if isWord(buf[pos]) and isWord(buf[pos + 1]) then
			-- in a word
			e2 = skipForward(pos, WORD)
		else
			local s = skipForward(pos, NOT_WORD)
			e2 = s < #buf and skipForward(s, WORD) or pos
		end

		-- Fix
		e2 = skipBack(e2, NOT_WORD)
		if e2 == 0 then return end

		local s2 = skipBack(e2, WORD)
		local e1 = skipBack(s2, NOT_WORD)
		if e1 == 0 then return end

		local s1 = skipBack(e1, WORD)

		saveUndo()

		local newSegment = {}
		appendRange(newSegment, s2 + 1, e2)
		appendRange(newSegment, e1 + 1, s2)
		appendRange(newSegment, s1 + 1, e1)

		removeRange(s1, e2)
		for k = 1, #newSegment do table.insert(buf, s1 + k, newSegment[k]) end

		pos = s1 + #newSegment
		commitEdit()
	end

	-- Ctrl D
	local function handleCtrlD()
		if #buf == 0 then
			finish(nil)
		else
			saveUndo()
			table.remove(buf, pos + 1)
			commitEdit()
		end
	end

	-- CTRL+Y
	local function paste()
		if killRing and killRing ~= "" then
			insertText(killRing)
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
		redrawLine()
	end

	-- Enter
	local function handleEnter()
		finish(table.concat(buf))
	end

	-- My life is easier
	local handlers = {
		[8] = handleBackspace,                                                   -- Backspace
		[127] = handleDelete,                                                    -- Delete
		[4] = handleCtrlD,                                                       -- Ctrl+D
		[23] = function() killRange(skipBack(skipBack(pos, SPACE), "[^%s]"), pos) end, -- Ctrl+W
		[11] = function() killRange(pos, #buf) end,                              -- Ctrl+K
		[21] = function() killRange(0, pos) end,                                 -- Ctrl+U
		[25] = paste,                                                            -- Ctrl+Y
		[31] = undo,                                                             -- Ctrl+_
		[20] = transposeChars,                                                   -- Ctrl+T
		[1] = handleHome,                                                        -- Ctrl+A / Home
		[5] = handleEnd,                                                         -- Ctrl+E / End
		[2] = moveLeft,                                                          -- Ctrl+B / Left
		[6] = moveRight,                                                         -- Ctrl+F / Right
		[16] = historyUp,                                                        -- Ctrl+P / Up
		[14] = historyDown,                                                      -- Ctrl+N / Down
		[9] = complete,                                                          -- Tab
		[12] = clearScreen,                                                      -- Ctrl+L
		[13] = handleEnter,                                                      -- Enter

		-- extended ones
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

	local ctrlHandlers = { -- Ctrl/Alt + arrow
		[203] = wordLeft,
		[205] = wordRight,
	}

	local altHandlers = {
		[102] = wordRight,                                                               -- Alt+F
		[98] = wordLeft,                                                                 -- Alt+B
		[100] = function() killRange(pos, wordEndForward(pos)) end,                      -- Alt+D
		[116] = transposeWords,                                                          -- Alt+T
		[92] = function() killRange(skipBack(pos, SPACE), skipForward(pos, SPACE), false) end, -- Alt+\
		[108] = function() mapWord(string.lower) end,                                    -- Alt+L
		[117] = function() mapWord(string.upper) end,                                    -- Alt+U
		[99] = function() mapWord(string.lower, string.upper) end,                       -- Alt+C
	}

	local disc = {}

	-- So glad tty handles this now
	function disc.onKeyDown(_, _, char, code)
		if done or session.attributes.xoff then return true end

		if char == 0 and code == 29 then
			ctrlHeld = true; return true
		end

		if char == 0 and code == 56 then
			altHeld = true; return true
		end

		if completionRequested then
			if not completion then
				completion = require("ksh.readline.completion")
			end
		elseif completion then
			package.loaded["ksh.readline.completion"] = nil
			completion = nil
			cycle.list = nil
		end

		if char == 0 then
			local modHandler = (ctrlHeld or altHeld) and ctrlHandlers[code]
			if modHandler then
				modHandler(); return true
			end

			local handler = handlers.keys[code]
			if handler then handler() end
			return true
		end

		if altHeld then
			local lower = char >= 65 and char <= 90 and char + 32 or char
			local handler = altHandlers[lower]
			if handler then
				handler(); return true
			end
		end

		local handler = handlers[char]
		if handler then
			handler(); return true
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
		insertText(ch)
		if pos == #buf then
			if session.attributes.echo then
				session:write_str(ch)
			end
		else
			redrawLine()
		end
		return true
	end

	function disc.onKeyUp(_, _, char, code)
		if code == 29 then
			ctrlHeld = false
		elseif code == 56 then
			altHeld = false
		end
		return true
	end

	function disc.onClipboard(_, _, text)
		if done then return true end

		-- OpenComputers clipboard handling is pure ass
		-- So no multi-line paste for you (WHY DOES IT ARRIVE AS SEPERATE EVENTS)
		text = text:gsub("\r\n", "\n"):gsub("\r", "\n")

		insertText(text)

		for i, c in ipairs(buf) do
			if c == "\n" then
				finish(table.concat(buf, "", 1, i - 1))
				return true
			end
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
