-- /bin/msh.lua
-- I just stripped down ksh alot. thats it.
-- 99.999% of this is just copy pasted elsewhere

local filesystem = require("filesystem")
local io = polaris.io
local unicode = require("unicode")
local termio = require("termio") -- finally because event handlers SUCK
local readline = require("ksh.readline.readline")
-- Errors exist yay
local function writeRed(stream, ...)
    stream:write("\27[31m")
    stream:write(...)
    stream:write("\27[0m")
    if stream.flush then
        pcall(function() stream:flush() end)
    end
end

local tty = ctty

local function passthroughTTY(stream)
    if type(stream) ~= "table" then return false end
    return stream.isTTY == true or io.describeStream(stream).isatty == true
end

-- Pipeline stuff
local function readerPassthrough(reader)
    return {
        read = function(_, ...) return reader:read(...) end,
        readLine = function(_, ...) return reader:readLine(...) end,
        close = function() end,
        isTTY = passthroughTTY(reader),
    }
end

local function writerPassthrough(writer)
    return {
        write = function(_, ...) return writer:write(...) end,
        flush = function(_)
            if writer.flush then return writer:flush() end
            return true
        end,
        close = function() end,
        isTTY = passthroughTTY(writer),
    }
end

local interactive = process.describe(process.self().pid)[0].isatty or false

-- Ok fine. Il do it
local shellStates = {}
local shellState = {
    locals = {},      -- variables
    scriptArgs = nil, -- $0, $1, etc
    aliases = {},
    readonlys = {},
    currPath = "/",
    fgBusy = false, -- true while a foreground pipeline is actually going
    gid = process.GID.FG,
}

local function st()
    return shellStates[process.activeThread()] or shellState
end

-- yeah scripts shouldnt cause issues
local fatalScriptError = false

local function isRunningScript()
    return st().scriptArgs ~= nil
end

-- Variables that refuse to change their values
local function wasReadonly(name)
    writeRed(process.error(), "ksh: " .. name .. ": readonly variable", "\n")
end

-- This is cursed, il pull a mshell
local executeTokens, runScriptLines

local function drawPrompt()
    tty:write(st().currPath .. "> ")
    tty:flush()
end

-- Deal with signals
local signalPrompt = false
local prevOnSignal = tty.onSignal
tty.onSignal = function(_, sig)
    if shellUid then
        process.signalGroup(shellUid, process.GID.FG, sig)
    end
    if not shellState.fgBusy then
        drawPrompt()
        signalPrompt = true
    end
end

local function resolvePath(base, target)
    if not target or target == "" then
        return base
    end
    if target:sub(1, 1) ~= "/" then
        target = filesystem.concat(base, target)
    end
    return filesystem.canonical(target)
end

local function stripQuotes(s)
    if #s >= 2 then
        local a, b = s:sub(1, 1), s:sub(-1)
        if (a == '"' and b == '"') or (a == "'" and b == "'") then
            return s:sub(2, -2)
        end
    end
    return s
end

local runCommandString

local shellSyntax = {
    "&%d+",
    "%d+>>",
    "%d+>",
    ";",
    ">>",
    ">",
    "|",
}

-- I shoved all quoting together
local function scanQuoted(value, onChar)
    local quotes = {
        { "'", "'", true },
        { '"', '"' },
    }

    local frames = {}
    local escaped = false

    for i = 1, unicode.len(value) do
        local char = unicode.sub(value, i, i)
        local top = frames[#frames]
        local qhere = top and top.q or nil
        local unquoted = (#frames == 0)

        if escaped then
            escaped = false
            onChar(char, qhere, unquoted, "escaped")
        elseif char == "\\" and (not qhere or not qhere[3]) then
            escaped = true
        elseif qhere and qhere[2] == char then
            onChar(char, qhere, unquoted, "close")
            table.remove(frames)
        elseif qhere then
            onChar(char, qhere, unquoted, nil)
        else
            local rec
            for k = 1, #quotes do
                if quotes[k][1] == char then
                    rec = quotes[k]
                    break
                end
            end

            if rec then
                onChar(char, qhere, unquoted, "open")
                frames[#frames + 1] = { q = rec, pos = i }
            else
                onChar(char, qhere, unquoted, nil)
            end
        end
    end

    if #frames > 0 then
        return nil, "unclosed quote at index " .. frames[1].pos
    end

    return true
end

local function tokenize(value)
    local words = {}
    local buf = {}
    local mask = {}

    local function emit(ch, unquoted)
        buf[#buf + 1] = ch
        mask[#mask + 1] = unquoted
    end

    local function flushWord()
        if #buf > 0 then
            words[#words + 1] = { text = table.concat(buf), mask = mask }
            buf = {}
            mask = {}
        end
    end

    local commented = false
    local lastWasBoundary = true -- #

    local ok, err = scanQuoted(value, function(char, qhere, unquoted, event)
        if commented then return end

        if unquoted and event == nil and char == "#" and lastWasBoundary then
            commented = true
            return
        end

        if event == "escaped" then
            if (qhere and not qhere[3]) or
                char == "$" or char == "{" or char == "}" or char == "," then
                emit("\\", unquoted)
            end
            emit(char, unquoted)
            lastWasBoundary = false
        elseif event == "open" or event == "close" then
            -- aaaaaa
            emit(char, false)
            lastWasBoundary = false
        elseif unquoted and string.find(char, "%s") then
            flushWord()
            lastWasBoundary = true
        elseif unquoted and char == ";" then
            emit(char, unquoted)
            lastWasBoundary = true
        else
            emit(char, unquoted)
            lastWasBoundary = false
        end
    end)

    if not ok then
        return nil, err
    end

    flushWord()

    local tokens = {}

    for _, word in ipairs(words) do
        local source = word.text
        local quoted = word.mask
        local seg = {}
        local segLen = 0

        local function flushSeg()
            if segLen > 0 then
                tokens[#tokens + 1] = table.concat(seg)
                seg = {}
                segLen = 0
            end
        end

        local i = 1
        while i <= #source do
            local matched
            if quoted[i] then
                local bestS, bestLen
                for d = 1, #shellSyntax do
                    local s, e = source:find(shellSyntax[d], i)
                    if s and (not bestS or s < bestS or (s == bestS and (e - s) > bestLen)) then
                        bestS, bestLen = s, e - s
                        matched = e
                    end
                end
                if bestS ~= i then matched = nil end
            end

            if matched then
                flushSeg()
                tokens[#tokens + 1] = source:sub(i, matched)
                i = matched + 1
            else
                seg[#seg + 1] = source:sub(i, i)
                segLen = segLen + 1
                i = i + 1
            end
        end

        flushSeg()
    end

    return tokens
end

-- Hmmm
local function lookupVar(name, getenv)
    if st().scriptArgs then
        if name == "0" then return st().scriptArgs[1] or "" end
        local num = tonumber(name)
        if num then return st().scriptArgs[num + 1] or "" end
        if name == "#" then return tostring(math.max(0, #st().scriptArgs - 1)) end
        if name == "@" or name == "*" then
            local t = {}
            for i = 2, #st().scriptArgs do t[#t + 1] = st().scriptArgs[i] end
            return table.concat(t, " ")
        end
    end
    local v = st().locals[name]
    if v ~= nil then return v end
    return getenv(name)
end

-- Gross.

-- I cheat here so I dont expand badly. Who cares, you wont see it anyway (hopefully)
local function zoneMark(s, quoted)
    if quoted or #s == 0 then
        return s
    end
    return "\002" .. s .. "\003"
end

-- Fine il seperate them
local function protectEscapedDollar(str)
    return str:gsub("\\%$", "\000ESCAPED_DOLLAR\000")
end

-- Give me regex please I dont want to do this
local function restoreEscapedDollar(str)
    return str:gsub("%zESCAPED_DOLLAR%z", "$")
end

local function simpleExpandVars(str, getenv, quoted)
    local out = str:gsub("%$%{([%a_][%w_]*)%}", function(body)
        return zoneMark(lookupVar(body, getenv) or "", quoted)
    end)
    out = out:gsub("%$%$", function() return zoneMark(tostring(shellPid or 0), quoted) end)
    out = out:gsub("%$([%d]+)", function(num)
        return zoneMark(lookupVar(num, getenv) or "", quoted)
    end)
    out = out:gsub("%$([#@*0])", function(sym)
        return zoneMark(lookupVar(sym, getenv) or "", quoted)
    end)
    out = out:gsub("%$([%a_][%w_]*)", function(name)
        return zoneMark(lookupVar(name, getenv) or "", quoted)
    end)
    out = out:gsub("%$%(([%a_][%w_]*)%)", function(name)
        return zoneMark(lookupVar(name, getenv) or "", quoted)
    end)
    return out
end

-- Fine il do it again...
-- And again apparently. Can you keep something for me?
local function expandToken(w, getenv, keepMarkers)
    local segs = {}
    local cur = { kind = "raw", txt = "" }

    local function flush()
        if #cur.txt > 0 or cur.kind ~= "raw" then
            segs[#segs + 1] = cur
        end
        cur = { kind = "raw", txt = "" }
    end

    -- please dont crash please dont crash
    local _, err = scanQuoted(w, function(char, qhere, unquoted, event)
        if event == "escaped" then
            cur.txt = cur.txt .. char
        elseif event == "open" then
            if qhere then
                cur.txt = cur.txt .. char
            else
                flush()
                cur = { kind = char, txt = "" }
            end
        elseif event == "close" then
            flush()
        else
            cur.txt = cur.txt .. char
        end
    end)
    flush()

    -- Even MORE quote stuff. I forgot about these...
    local result = ""
    for _, seg in ipairs(segs) do
        if seg.kind == "'" then
            local txt = seg.txt
            if txt == "" and #segs > 1 then
                txt = "'"
            end
            result = result .. "\004" .. txt .. "\005"
        elseif seg.kind == '"' then
            local inner = protectEscapedDollar(seg.txt)
            inner = inner:gsub("\\([`\"\\])", "%1")
            local expanded = simpleExpandVars(inner, getenv, true)
            result = result .. "\004" .. restoreEscapedDollar(expanded) .. "\005"
        else
            local inner = protectEscapedDollar(seg.txt:gsub("\\(.)", "\006%1\007"))
            local expanded = restoreEscapedDollar(simpleExpandVars(inner, getenv, false))

            if expanded == "~" or expanded:sub(1, 2) == "~/" then
                local home = getenv("HOME") or "/"
                expanded = home .. expanded:sub(2)
            end
            result = result .. expanded
        end
    end

    if not keepMarkers then
        result = result:gsub("\006(.)\007", "%1")
        result = (result:gsub("[\001\002\003\004\005\006\007]", ""))
    end

    return result
end

-- Wildcard shenanigans are in shell for once
local function expandWildcard(str)
    if not (str:find("*") or str:find("?")) then
        return { str }
    end

    local dirPrefix, pat
    if str:find("/") then
        dirPrefix = filesystem.path(str)
        pat = filesystem.name(str)
    else
        dirPrefix = ""
        pat = str
    end

    local searchDir = (dirPrefix == "") and st().currPath or resolvePath(st().currPath, dirPrefix)
    if not filesystem.exists(searchDir) or not filesystem.isDirectory(searchDir) then
        return { str }
    end

    -- I do not know why the carrot is called pat.
    -- Not my code anyway but its nice
    local luaPat = "^"
    do
        local esc = false
        for idx = 1, #pat do
            local c = pat:sub(idx, idx)
            if c == "\001" then
                esc = true
            elseif esc then
                esc = false
                if c:match("%W") then
                    luaPat = luaPat .. "%" .. c
                else
                    luaPat = luaPat .. c
                end
            elseif c == "\\" then
                esc = true
            elseif c == "*" then
                luaPat = luaPat .. ".*"
            elseif c == "?" then
                luaPat = luaPat .. "."
            elseif c:match("%W") then
                luaPat = luaPat .. "%" .. c
            else
                luaPat = luaPat .. c
            end
        end
    end
    luaPat = luaPat .. "$"

    local patStartsWithDot = (pat:sub(1, 1) == ".")
    local matches = {}

    for entry in filesystem.list(searchDir) do
        local name = filesystem.canonical(entry)
        if name ~= "." and name ~= ".." then
            local isHidden = (name:sub(1, 1) == ".")
            if not isHidden or patStartsWithDot then
                if name:match(luaPat) then
                    local fullMatch
                    if dirPrefix == "/" then
                        fullMatch = "/" .. name
                    elseif dirPrefix ~= "" then
                        fullMatch = dirPrefix .. name
                    else
                        fullMatch = name
                    end

                    table.insert(matches, fullMatch)
                end
            end
        end
    end

    if #matches == 0 then
        return { str }
    end

    table.sort(matches)
    return matches
end

local function parseSegment(words, getenv)
    if #words == 0 then
        return nil, "empty command"
    end

    -- Alias expansion but not subshells
    local maxDepth = 10
    while maxDepth > 0 and type(words[1]) == "string" and st().aliases[words[1]] do
        maxDepth = maxDepth - 1
        local aliasVal = st().aliases[words[1]]
        local aliasWords, err = tokenize(aliasVal)
        if not aliasWords then return nil, err end
        local newWords = {}
        for _, w in ipairs(aliasWords) do newWords[#newWords + 1] = w end
        for k = 2, #words do newWords[#newWords + 1] = words[k] end
        words = newWords
    end

    local args = {}
    local redirects = { stdinFile = nil, stdoutFile = nil, appendOut = false }
    local i = 1

    local function dealWithToken(w)
        local isQuoted = (#w >= 2) and
            ((w:sub(1, 1) == '"' and w:sub(-1) == '"') or (w:sub(1, 1) == "'" and w:sub(-1) == "'"))

        if isQuoted and w:sub(1, 1) == '"' and w:sub(2, -2) == "$@" then
            local sa = st().scriptArgs
            if not sa then
                return {}
            end

            local t = {}
            for i = 2, #sa do
                t[#t + 1] = sa[i]
            end

            return t
        end

        -- expand first though
        local braceParts = { w }
        local out = {}

        local ifs = lookupVar("IFS", getenv) or " \t\n"
        local ifsSet = {}
        if #ifs > 0 then
            for b = 1, #ifs do
                ifsSet[ifs:byte(b)] = true
            end
        end

        for _, part in ipairs(braceParts) do
            local marked = expandToken(part, getenv, true)

            -- deal with spaces
            local fields = {}
            local buf = {}
            local inZone, litGuard, quotedField = 0, false, false
            local function flushField()
                local txt = table.concat(buf)
                if #txt > 0 or quotedField then
                    fields[#fields + 1] = txt
                end

                buf = {}
                quotedField = false
            end
            for ci = 1, #marked do
                local ch = marked:sub(ci, ci)
                if ch == "\002" then
                    -- And now my marker thingies pay off
                    inZone = inZone + 1
                elseif ch == "\003" then
                    inZone = inZone - 1
                elseif ch == "\004" then
                    quotedField = true
                    buf[#buf + 1] = ch
                elseif ch == "\005" then
                    buf[#buf + 1] = ch
                elseif ch == "\006" then
                    litGuard = true
                    buf[#buf + 1] = ch
                elseif ch == "\007" then
                    litGuard = false
                    buf[#buf + 1] = ch
                elseif inZone > 0 and not litGuard and ifsSet[ch:byte()] then
                    flushField()
                else
                    buf[#buf + 1] = ch
                end
            end
            flushField()

            for _, field in ipairs(fields) do
                field = field:gsub("\006(.)\007", "%1")
                if field:find("\004", 1, true) then
                    -- glob is a weird name
                    local shielded = {}
                    local inQ = false
                    for g = 1, #field do
                        local ch = field:sub(g, g)
                        if ch == "\004" then
                            inQ = true
                        elseif ch == "\005" then
                            inQ = false
                        elseif ch == "\002" or ch == "\003" then
                        elseif inQ and (ch == "*" or ch == "?") then
                            shielded[#shielded + 1] = "\001" .. ch
                        else
                            shielded[#shielded + 1] = ch
                        end
                    end
                    -- quotes continue to bug me
                    for _, m in ipairs(expandWildcard(table.concat(shielded))) do
                        out[#out + 1] = (m:gsub("\001", ""):gsub("[\001\002\003\004\005\006\007]", ""))
                    end
                else
                    field = (field:gsub("[\001\002\003\004\005\006\007]", ""))
                    for _, m in ipairs(expandWildcard(field)) do
                        out[#out + 1] = m
                    end
                end
            end
        end
        return out
    end


    while i <= #words do
        local w = words[i]
        if w == ">" then
            if type(words[i + 1]) ~= "string" then return nil, "missing filename after >" end
            redirects.stdoutFile = dealWithToken(words[i + 1])[1]
            redirects.appendOut = false
            i = i + 2
        elseif w == ">>" then
            if type(words[i + 1]) ~= "string" then return nil, "missing filename after >>" end
            redirects.stdoutFile = dealWithToken(words[i + 1])[1]
            redirects.appendOut = true
            i = i + 2
        else
            -- &N> &N>> &N< and N> N>> N< fd this is not even a finished list
            local fd, op = w:match("^&(%d+)(>>?)$")
            if not fd then fd, op = w:match("^&(%d+)(<)$") end
            if not fd then fd, op = w:match("^(%d+)(>>?)$") end
            if not fd then fd, op = w:match("^(%d+)(<)$") end

            if fd then
                fd = tonumber(fd)
                if type(words[i + 1]) ~= "string" then return nil, "missing filename after " .. w end
                local rawTarget = words[i + 1]
                -- &N works for real
                local aliasFd = rawTarget:match("^&(%d+)$")

                if aliasFd then
                    aliasFd = tonumber(aliasFd)
                    redirects.fdAliases = redirects.fdAliases or {}
                    redirects.fdAliases[#redirects.fdAliases + 1] = { dst = fd, src = aliasFd }
                else
                    local target = dealWithToken(rawTarget)[1]
                    if fd == 0 or op == "<" then
                        redirects.stdinFile = target
                    elseif fd == 1 then
                        redirects.stdoutFile = target
                        redirects.appendOut = (op == ">>")
                    elseif fd == 2 then
                        redirects.stderrFile = target
                        redirects.appendStderr = (op == ">>")
                    end
                end
                i = i + 2
            else
                local expandedList = dealWithToken(w)
                for _, item in ipairs(expandedList) do
                    args[#args + 1] = item
                end

                i = i + 1
            end
        end
    end

    if #args == 0 then
        return nil, "empty command"
    end

    return { args = args, redirects = redirects }
end

local builtins = {}

-- args[1] is back to being normal
local function argv(segArgs)
    local out = {}
    for i = 2, #segArgs do
        out[i - 1] = segArgs[i]
    end

    return out
end

-- So we can support redirection
local function fdStream(fd)
    return setmetatable({}, {
        __index = function(_, key)
            return function(_, ...)
                local desc = process.stream(fd)
                return desc[key](desc, ...)
            end
        end,
    })
end

-- error reason: path
local function ioErr(reason, path)
    return tostring(reason) .. ": " .. path
end

-- Where should they go?
local function ownStdin()
    local shellIO = st().io
    if shellIO and shellIO.stdin then
        return readerPassthrough(shellIO.stdin)
    end
    if shellStates[process.activeThread()] then
        return readerPassthrough(process.input())
    end
    return readerPassthrough(tty.reader)
end

local function ownStdout()
    local shellIO = st().io
    if shellIO and shellIO.stdout then
        return writerPassthrough(shellIO.stdout)
    end
    if shellStates[process.activeThread()] then
        return writerPassthrough(process.output())
    end
    return writerPassthrough(tty)
end

local function ownStderr()
    local shellIO = st().io
    if shellIO and shellIO.stderr then
        return writerPassthrough(shellIO.stderr)
    end
    if shellStates[process.activeThread()] then
        return writerPassthrough(process.error())
    end
    return writerPassthrough(tty)
end

local function closeStreams(streams)
    if not streams then return end
    local seen = {}
    for _, stream in ipairs(streams) do
        if not seen[stream] then
            seen[stream] = true
            pcall(function()
                if stream.close then stream:close() end
            end)
        end
    end
end

-- Decides fd0/1/2 or tty
local function makeStreams(inPipe, outPipe, redirects)
    local stdin, stdout, stderr
    local owned = {}

    local function fail(err)
        closeStreams(owned)
        return nil, nil, nil, err
    end

    if redirects.stdinFile then
        local full = resolvePath(st().currPath, redirects.stdinFile)
        if not filesystem.exists(full) then
            return fail(ioErr("no such file or directory", redirects.stdinFile))
        end
        if filesystem.isDirectory(full) then
            return fail(ioErr("is a directory", redirects.stdinFile))
        end

        local stream, reason = io.open(full, "r")
        if not stream then return fail(ioErr(reason, redirects.stdinFile)) end
        stdin = stream
        owned[#owned + 1] = stream
    else
        stdin = inPipe or ownStdin()
    end

    if redirects.stdoutFile then
        local full = resolvePath(st().currPath, redirects.stdoutFile)
        if filesystem.isDirectory(full) then
            return fail(ioErr("is a directory", redirects.stdoutFile))
        end

        local stream, reason = io.open(full, redirects.appendOut and "a" or "w")
        if not stream then return fail(ioErr(reason, redirects.stdoutFile)) end
        stdout = stream
        owned[#owned + 1] = stream
    else
        stdout = outPipe or ownStdout()
    end

    if redirects.stderrFile then
        local full = resolvePath(st().currPath, redirects.stderrFile)
        if filesystem.isDirectory(full) then
            return fail(ioErr("is a directory", redirects.stderrFile))
        end

        local stream, reason = io.open(full, redirects.appendStderr and "a" or "w")
        if not stream then return fail(ioErr(reason, redirects.stderrFile)) end
        stderr = stream
        owned[#owned + 1] = stream
    else
        stderr = ownStderr()
    end

    -- Yay fd aliasing
    if redirects.fdAliases then
        local resolved = { [0] = stdin, [1] = stdout, [2] = stderr }
        for _, alias in ipairs(redirects.fdAliases) do
            local stream = resolved[alias.src]
            if not stream then
                return fail("bad file descriptor: &" .. alias.src)
            end
            resolved[alias.dst] = stream
            if alias.dst == 0 then
                stdin = stream
            elseif alias.dst == 1 then
                stdout = stream
            elseif alias.dst == 2 then
                stderr = stream
            end
        end
    end

    return stdin, stdout, stderr, nil, owned
end

-- Now with $PATH
local function resolveCommand(name, getenv)
    -- Direct path
    if name:find("/") then
        local full = resolvePath(st().currPath, name)
        if filesystem.exists(full) and not filesystem.isDirectory(full) then
            return full
        end

        if filesystem.exists(full .. ".lua") and not filesystem.isDirectory(full .. ".lua") then
            return full .. ".lua"
        end
        return nil
    end

    -- Lookup by PATH
    local pathStr = lookupVar("PATH", getenv)
    if not pathStr or pathStr == "" then
        pathStr = "/usr/bin:/bin:/sbin"
    end

    -- Keep looking
    for dir in pathStr:gmatch("[^:]+") do
        local searchDir = resolvePath(st().currPath, dir)
        local candidate = filesystem.concat(searchDir, name)

        if filesystem.exists(candidate) and not filesystem.isDirectory(candidate) then
            return candidate
        end

        if filesystem.exists(candidate .. ".lua") and not filesystem.isDirectory(candidate .. ".lua") then
            return candidate .. ".lua"
        end
    end

    return nil
end

-- Runs pipeline
local function runPipeline(parsedSegments, tempAssigns, getenv)
    local segCount = #parsedSegments
    local pipes = {}
    for i = 1, segCount - 1 do
        pipes[i] = io.newPipe(polaris.scheduler, 2048)
    end

    local remaining = segCount
    local waiterPid = process.self().pid
    local spawnedAny = false
    local pids = {}

    local spawnPwd = st().currPath
    local spawnGid = st().gid

    local function detachAll()
        if tty.attach then
            for _, pid in ipairs(pids) do
                tty:detach(pid)
            end
        end
    end

    local function segmentDone(inPipe, outPipe)
        if outPipe then outPipe:close() end
        if inPipe then inPipe:closeRead() end
        remaining = remaining - 1
        if remaining <= 0 then
            detachAll()
            -- I hate double draw bug. Go away.
            if spawnedAny then
                process.send(waiterPid, true)
            end
        end
    end

    local tempEnvValues
    if tempAssigns then
        tempEnvValues = {}
        for _, a in ipairs(tempAssigns) do
            tempEnvValues[a.name] = st().locals[a.name]
        end
    end

    local function spawnSegment(segIdx)
        local seg = parsedSegments[segIdx]
        local inPipe = pipes[segIdx - 1]
        local outPipe = pipes[segIdx]
        local cmdName = seg.args and seg.args[1]
        local builtin = builtins[cmdName]
        local resolved = not builtin and resolveCommand(cmdName, getenv)

        if not builtin and not resolved then
            writeRed(process.error(), "ksh: command not found: " .. tostring(cmdName), "\n")
            if isRunningScript() then fatalScriptError = true end
            segmentDone(inPipe, outPipe)
        else
            local stdin, stdout, stderr, err, owned = makeStreams(inPipe, outPipe, seg.redirects)

            if err then
                writeRed(process.error(), "ksh: " .. err, "\n")
                segmentDone(inPipe, outPipe)
            else
                spawnedAny = true

                if builtin then
                    -- I support stdio for builtins better now, yes you can io.flush just fine
                    local savedIO = st().io
                    st().io = { stdin = stdin, stdout = stdout, stderr = stderr }
                    local okB, builtinErr = xpcall(function()
                        builtins[cmdName](argv(seg.args), ownStdin(), ownStdout(), ownStderr())
                    end, debug.traceback)
                    st().io = savedIO

                    pcall(function()
                        if stdout.flush then stdout:flush() end
                    end)
                    closeStreams(owned)

                    if not okB then
                        writeRed(process.error(), tostring(builtinErr), "\n")
                    end
                    segmentDone(inPipe, outPipe)
                else
                    local pid
                    pid = process.spawn(function()
                        local parentState = st()
                        shellStates[process.activeThread()] = {
                            locals = setmetatable({}, { __index = parentState.locals }),
                            scriptArgs = parentState.scriptArgs,
                            aliases = setmetatable({}, { __index = parentState.aliases }),
                            readonlys = setmetatable({}, { __index = parentState.readonlys }),
                            currPath = parentState.currPath,
                            fgBusy = false,
                            gid = spawnGid,
                        }
                        local env = polaris.env.current()
                        env.console = {
                            resolvePath = resolvePath,
                            currPath = function() return spawnPwd end,
                            stripQuotes = stripQuotes,
                            execute = function(command)
                                return runCommandString(command, false)
                            end,
                        }
                        env.os.execute = env.console.execute
                        env.args = argv(seg.args)
                        env.ctty =
                            tty -- current tty, I am too lazy to deal with /dev/tty* bs and this is far easier for me
                        env.setenv("PWD", spawnPwd)
                        if segIdx == 1 and tempEnvValues then
                            for name, value in pairs(tempEnvValues) do
                                env.setenv(name, value)
                            end
                        end
                        -- Errors? Why
                        env.io = {
                            write = function(...) return process.write(...) end,
                            writeln = function(...)
                                process.write(...); return process.write("\n")
                            end,
                            writeError = function(...) return process.writeError(...) end,
                            writelnError = function(...)
                                process.writeError(...); return process.writeError("\n")
                            end,
                            read = function(...) return process.input():read(...) end,
                            readline = function(...) return process.input():readLine(...) end,
                            flush = function() return process.output():flush() end,

                            -- this works now magically. mmmmkay
                            open = function(...) return io.open(...) end,

                            -- Hey look, actual stream objects
                            stdin = fdStream(0),
                            stdout = fdStream(1),
                            stderr = fdStream(2),
                        }

                        local ok, err = xpcall(function()
                            local src, reason = filesystem.open(resolved, "r")
                            if not src then error(reason or "cannot open", 0) end
                            local chunks = {}
                            while true do
                                local chunk = src:read(math.huge)
                                if not chunk then break end
                                chunks[#chunks + 1] = chunk
                            end
                            src:close()

                            local fn, loadErr = env.load(table.concat(chunks), "=" .. resolved, "bt")
                            if not fn then error(loadErr, 0) end
                            return fn(table.unpack(seg.args, 2))
                        end, debug.traceback)

                        if not ok then
                            process.error():write("\27[31m", tostring(err), "\n\27[0m")
                            process.exit()
                        end
                    end, {
                        cmd = resolved,
                        label = seg.args[1],
                        gid = spawnGid,
                        ppid = shellPid,
                        onExit = function()
                            -- Go away fd table
                            process.destroy(pid)
                            shellStates[pid] = nil
                            segmentDone(inPipe, outPipe)
                        end,
                    })

                    process.create(pid, stdin, stdout, stderr)
                    pids[#pids + 1] = pid
                    if tty.attach then
                        tty:attach(pid)
                    end
                end
            end
        end
    end

    for segIdx = 1, segCount do
        spawnSegment(segIdx)
    end

    -- Deal with this weirdness
    if spawnedAny and remaining > 0 then
        st().fgBusy = true
        -- Yes, I loop here because multiple SIGCHLDs can arrive. Lazy I know. no, I will not queue signals as promised. Go away
        while remaining > 0 do
            process.waitForInput()
        end
    end

    if spawnedAny then
        detachAll()
        st().fgBusy = false
        tty:flush()
        -- Arrgghh double draw
        if tty.cx > 1 then
            tty:write("\n")
        end
    end
end

-- Shell builtins are sane

function builtins.exit(_, _, stdout)
    if interactive then
        stdout:write("exit\n")
    end
    if not st().inCommandString then
        tty.onSignal = prevOnSignal
        process.exit()
    end
end

function builtins.setcomp(args, _, stdout, stderr)
    local readline = require("ksh.readline.readline")
    if #args == 0 then
        stdout:write("Usage: setcomp true|false\n")
        return
    end
    
    local val = args[1]
    if val == "true" then
        readline.setCompletion(true)
        stdout:write("completion enabled\n")
    elseif val == "false" then
        readline.setCompletion(false)
        stdout:write("completion disabled\n")
    else
        stderr:write("setcomp: invalid argument: " .. val .. "\n")
        stderr:write("Usage: setcomp true|false\n")
    end
end

function builtins.clear()
    tty:clear()
end

function builtins.cd(args, _, _, _)
    local env = polaris.env.current()

    local target = args[1] or env.getenv("HOME") or "/"
    local full = resolvePath(st().currPath, target)
    if not filesystem.exists(full) then
        writeRed(process.error(), "cd: no such directory: " .. target, "\n")
        return
    end

    if not filesystem.isDirectory(full) then
        writeRed(process.error(), "cd: not a directory: " .. target, "\n")
        return
    end
    st().currPath = full
end

-- Echo echo echo...
builtins["echo"] = function(args, stdin, stdout, stderr)
    local noNewline = false
    local interpretEscapes = false
    local words = {}

    local i = 1

    -- No need for getopt
    while i <= #args do
        local arg = args[i]

        if arg == "-n" then
            noNewline = true
        elseif arg == "-e" then
            interpretEscapes = true
        elseif arg == "-ne" or arg == "-en" then
            noNewline = true
            interpretEscapes = true
        elseif arg == "--" then
            i = i + 1
            while i <= #args do
                words[#words + 1] = args[i]
                i = i + 1
            end
            break
        else
            words[#words + 1] = arg
        end

        i = i + 1
    end

    local line = table.concat(words, " ")

    if interpretEscapes then
        -- Some basic stuff
        local escapes = {
            ["\\"] = "\\",
            ["a"] = "\7",
            ["b"] = "\b",
            ["f"] = "\f",
            ["n"] = "\n",
            ["r"] = "\r",
            ["t"] = "\t",
            ["v"] = "\v",
            ["e"] = "\27",
            ["E"] = "\27",
        }

        line = line:gsub("\\([\\abefnrtvE])", function(c)
            return escapes[c]
        end)

        -- \xNN hex (WHY WOULD YOU USE THIS)
        line = line:gsub("\\x(%x%x)", function(hex)
            local n = tonumber(hex, 16)
            return n and string.char(n) or ("\x00" .. hex)
        end)

        -- \uNNNN unicode
        line = line:gsub("\\u(%x%x%x%x)", function(hex)
            local n = tonumber(hex, 16)
            return n and unicode.char(n) or ("\\u" .. hex)
        end)

        -- \UNNNNNNNN more unicode
        line = line:gsub("\\U(%x%x%x%x%x%x%x%x)", function(hex)
            local n = tonumber(hex, 16)
            return n and unicode.char(n) or ("\\U" .. hex)
        end)

        -- \0NNN octal
        line = line:gsub("\\0(%d%d?%d?)", function(octal)
            local n = tonumber(octal, 8)
            return n and string.char(n) or ("\0" .. octal)
        end)
    end

    stdout:write(line)

    if not noNewline then
        stdout:write("\n")
    else
        stdout:flush()
    end
end

builtins["pwd"] = function(args, stdin, stdout, stderr)
    stdout:write(st().currPath, "\n")
end

-- I just support luas. Who cares about security when you can just run it as code...
builtins["date"] = function(args, stdin, stdout, stderr)
    for _, a in ipairs(args or {}) do
        if a == "--help" then
            stdout:write("Usage: date [FORMAT] [EPOCH SECONDS]\n")
            stdout:write("Display the current date and time\n")
            stdout:write("  FORMAT  lua string format (default: \"%a %b %d %I:%M:%S %p IGST %Y\")\n")
            stdout:write("  EPOCH   optional, seconds to format\n")
            return
        end
    end
    if #args == 0 then
        stdout:write(os.date("%a %b %d %I:%M:%S %p" .. " IGST " .. "%Y"), "\n")
    else
        args[1] = args[1]:gsub("^+", "")
        local ok, result = pcall(os.date, args[1], args[2] and tonumber(args[2]))
        if not ok then
            stderr:write("ksh: date: " .. tostring(result) .. "\n")
            return
        end

        stdout:write(result, "\n")
    end
end

-- hey local variable, congratulations on migrating
builtins["export"] = function(args, stdin, stdout, stderr)
    local env = polaris.env.current()

    if #args == 0 then
        for k, v in pairs(env.getall()) do
            stdout:write(k .. "=" .. tostring(v), "\n")
        end
        return
    end

    for _, arg in ipairs(args) do
        local name, value = arg:match("^([%a_][%w_]*)=(.*)$")
        if name then
            if st().readonlys[name] then
                wasReadonly(name)
            else
                st().locals[name] = nil
                env.setenv(name, value)
            end
        else
            env.setenv(arg, st().locals[arg] or env.getenv(arg))
            st().locals[arg] = nil
        end
    end
end

-- goodbye variable
builtins["unset"] = function(args, stdin, stdout, stderr)
    local env = polaris.env.current()
    for _, name in ipairs(args) do
        if st().readonlys[name] then
            writeRed(process.error(), "ksh: unset: " .. name .. ": cannot unset: readonly variable", "\n")
        else
            st().locals[name] = nil
            env.setenv(name, nil)
        end
    end
end

-- set hopefully works
builtins["set"] = function(args, stdin, stdout, stderr)
    if #args == 0 then
        local env = polaris.env.current()
        local seen = {}
        for k, v in pairs(env.getall()) do
            stdout:write(k .. "=" .. tostring(v), "\n")
            seen[k] = true
        end
        for k, v in pairs(st().locals) do
            if not seen[k] then
                stdout:write(k .. "=" .. tostring(v), "\n")
            end
        end
        return
    end

    -- How about you position these arguements set?
    if args[1] == "--" then
        local zero = st().scriptArgs and st().scriptArgs[1] or ""
        local new = { zero }

        for i = 2, #args do
            new[i] = args[i]
        end

        st().scriptArgs = new
        return
    end

    for _, arg in ipairs(args) do
        local name, value = arg:match("^([%a_][%w_]*)=(.*)$")
        if name then
            if st().readonlys[name] then
                wasReadonly(name)
            else
                st().locals[name] = value
            end
        end
    end
end

-- omg aliasing finally
builtins["alias"] = function(args, stdin, stdout, stderr)
    if #args == 0 then
        for k, v in pairs(st().aliases) do
            stdout:write("alias " .. k .. "='" .. v .. "'\n")
        end
        return
    end

    for _, arg in ipairs(args) do
        local name, val = arg:match("^([%w_%.%-]+)=(.*)$")
        if name then
            st().aliases[name] = stripQuotes(val)
        else
            if st().aliases[arg] then
                stdout:write("alias " .. arg .. "='" .. st().aliases[arg] .. "'\n")
            else
                writeRed(process.error(), "alias: " .. arg .. ": not found\n")
                return
            end
        end
    end
end

builtins["unalias"] = function(args, stdin, stdout, stderr)
    for _, arg in ipairs(args) do
        st().aliases[arg] = nil
    end
end

builtins["type"] = function(args, stdin, stdout, stderr)
    if #args == 0 then
        return
    end

    local env = polaris.env.current()
    for _, name in ipairs(args) do
        if st().aliases[name] then
            stdout:write(name .. " is an alias for " .. st().aliases[name] .. "\n")
        elseif builtins[name] then
            stdout:write(name .. " is a shell builtin\n")
        else
            local cmdPath = resolveCommand(name, env.getenv)
            if cmdPath then
                stdout:write(name .. " is " .. cmdPath .. "\n")
            else
                stderr:write("ksh: type: " .. name .. ": not found\n")
            end
        end
    end
end

-- which? winch? witch
builtins["which"] = function(args, stdin, stdout, stderr)
    if #args == 0 then
        stderr:write("ksh: which: no command specified\n")
        return
    end

    local env = polaris.env.current()
    for _, name in ipairs(args) do
        local cmdPath = resolveCommand(name, env.getenv)
        if cmdPath then
            stdout:write(cmdPath .. "\n")
        else
            stderr:write("ksh: which: " .. name .. ": not found\n")
        end
    end
end


builtins["kill"] = function(args, stdin, stdout, stderr)
    local sigNum = 2
    local targets = {}
    local i = 1

    -- Whoops -SIG was broken
    local function resolveSignal(tok)
        if not tok then
            return nil
        end

        local n = tonumber(tok)
        if n then
            if process.SIG[n] then
                return n
            end
            return nil
        end

        tok = tok:upper()

        if tok:sub(1, 3) == "SIG" then
            tok = tok:sub(4)
        end

        local n = process.SIG[tok]
        if type(n) == "number" then
            return n
        end

        for num, name in pairs(process.SIG) do
            if type(num) == "number"
                and type(name) == "string"
                and name:upper() == tok then
                return num
            end
        end

        return nil
    end

    -- kill -l
    if args[1] == "-l" then
        local nums = {}

        for n, name in pairs(process.SIG) do
            if type(n) == "number" and type(name) == "string" then
                nums[#nums + 1] = n
            end
        end

        table.sort(nums)

        for _, n in ipairs(nums) do
            stdout:write(process.SIG[n] .. " ")
        end
        stdout:write("\n")
        return
    end

    while i <= #args do
        local a = args[i]

        if a == "--" then
            i = i + 1
            while i <= #args do
                targets[#targets + 1] = args[i]
                i = i + 1
            end
            break
        elseif a == "-s" or a == "-n" then
            i = i + 1
            local tok = args[i]

            if not tok then
                stderr:write("kill: " .. a .. " requires an argument\n")
                return
            end

            local n = resolveSignal(tok)

            if not n then
                stderr:write("kill: unknown signal: " .. tok .. "\n")
                return
            end

            sigNum = n
        elseif a:sub(1, 1) == "-" and #a > 1 then
            local tok = a:sub(2)
            local n = resolveSignal(tok)

            if not n then
                stderr:write("kill: unknown signal: " .. tok .. "\n")
                return
            end

            sigNum = n
        else
            targets[#targets + 1] = a
        end

        i = i + 1
    end

    if #targets == 0 then
        stderr:write("kill: usage: kill [-s sig|-n num|-SIG] pid ...\n")
        return
    end

    for _, t in ipairs(targets) do
        local pid = tonumber(t)

        if not pid then
            stderr:write("kill: invalid pid: " .. t .. "\n")
        elseif not process.exists(pid) then
            stderr:write("kill: no such process: " .. t .. "\n")
        else
            local sent = process.signal(pid, sigNum)

            if not sent then
                stderr:write("kill: operation not permitted for pid: " .. t .. "\n")
            end
        end
    end
end


builtins["read"] = function(args, stdin, stdout, stderr)
    for _, a in ipairs(args or {}) do
        if a == "--help" then
            stdout:write("Usage: read [-r] [-s] [NAME..]\n")
            stdout:write("Read a line from stdin into variable(s)\n")
            stdout:write("  -r  do not treat backslashes as escape characters\n")
            stdout:write("  -s  silent mode (dont echo)\n")
            stdout:write("  [NAME] Defaults to $REPLY\n")
            return
        end
    end
    local raw = false
    local silent = false
    local varNames = {}

    local i = 1
    while i <= #args do
        local a = args[i]
        if a == "-r" then
            raw = true
        elseif a == "-s" then
            silent = true
        elseif a == "-rs" or a == "-sr" then
            raw = true
            silent = true
        elseif a:sub(1, 1) == "-" then
            stderr:write("ksh: read: " .. a .. ": invalid option\n")
            return
        else
            varNames[#varNames + 1] = a
        end
        i = i + 1
    end

    if #varNames == 0 then
        varNames[1] = "REPLY"
    end

    -- -s
    local prevEcho
    if silent then
        prevEcho = tty.attributes.echo
        tty.attributes.echo = false
    end

    local line = stdin:readLine()
    if line == nil then
        return
    end
    line = line:gsub("\n$", "")

    if silent then
        tty.attributes.echo = prevEcho
        --tty:write("\n")
        tty:flush()
    end

    -- -r
    if not raw then
        line = line:gsub("\\\n", "")
        line = line:gsub("\\(.)", "%1")
    end

    local env = polaris.env.current()

    if #varNames == 1 then
        if st().readonlys[varNames[1]] then
            wasReadonly(varNames[1])
            return
        end

        st().locals[varNames[1]] = line
        env.setenv(varNames[1], line)
    else
        local parts = {}
        for word in line:gmatch("%S+") do
            parts[#parts + 1] = word
        end

        for idx, name in ipairs(varNames) do
            local value = (idx < #varNames) and (parts[idx] or "") or table.concat(parts, " ", idx)
            if st().readonlys[name] then
                wasReadonly(name)
            else
                st().locals[name] = value
                env.setenv(name, value)
            end
        end
        return
    end
end

-- The input

-- Mmmm lists, returns them
local function splitAssignments(words)
    local assigns = {}
    local i = 1
    while words[i] do
        if type(words[i]) ~= "string" then break end
        local word = stripQuotes(words[i])
        local name, value = word:match("^([%a_][%w_]*)=(.*)$")
        if name then value = stripQuotes(value) end
        if not name then break end
        -- Cheap
        if value == "" and type(words[i + 1]) == "string"
            and words[i + 1]:sub(1, 2) == "$(" then
            value = words[i + 1]
            i = i + 1
        end
        assigns[#assigns + 1] = { name = name, value = value }
        i = i + 1
    end

    local rest = {}
    for j = i, #words do
        rest[#rest + 1] = words[j]
    end

    return assigns, rest
end

-- Everything but && and ;
local function runCommandGroupInner(words, getenv)
    local assigns, rest = splitAssignments(words)

    if #assigns > 0 and #rest == 0 then
        for _, a in ipairs(assigns) do
            local value = expandToken(a.value, getenv)
            if st().readonlys[a.name] then
                wasReadonly(a.name)
            else
                st().locals[a.name] = value
            end
        end
        return
    end

    local saved
    local savedNames
    if #assigns > 0 then
        saved = {}
        savedNames = {}
        for _, a in ipairs(assigns) do
            if st().readonlys[a.name] then
                -- Frozen. The command still runs, just without the temp copy
                wasReadonly(a.name)
            else
                saved[a.name] = st().locals[a.name]
                savedNames[#savedNames + 1] = a.name
                st().locals[a.name] = expandToken(a.value, getenv)
            end
        end
        words = rest
    end


    local function restoreLocals()
        if not savedNames then return end
        for _, name in ipairs(savedNames) do
            st().locals[name] = saved[name]
        end
    end

    local pipeGroups, current = {}, {}
    for _, tok in ipairs(words) do
        if tok == "|" then
            pipeGroups[#pipeGroups + 1] = current
            current = {}
        else
            current[#current + 1] = tok
        end
    end
    pipeGroups[#pipeGroups + 1] = current

    local parsed = {}

    for _, segTokens in ipairs(pipeGroups) do
        local seg, err = parseSegment(segTokens, getenv)
        if not seg then
            writeRed(process.error(), "ksh: syntax error: " .. tostring(err), "\n")
            if isRunningScript() then fatalScriptError = true end
            restoreLocals()
            return
        end
        parsed[#parsed + 1] = seg
    end

    -- Shell process has builtins except a ( list ) is always a subshell
    local first = parsed[1].args and parsed[1].args[1]

    if #parsed == 1 and first and builtins[first] then
        local seg = parsed[1]

        local stdin, stdout, stderr, err = makeStreams(nil, nil, seg.redirects)

        if err then
            writeRed(process.error(), "ksh: " .. err, "\n")
            restoreLocals()
            return
        end

        -- I likely dont need this anymore now that builtins go through write as usual
        local ok, builtinErr = xpcall(
            function()
                return builtins[first](
                    argv(seg.args),
                    stdin,
                    stdout,
                    stderr
                )
            end,
            debug.traceback
        )

        -- Cleanup time
        local closedSet = {}
        local safelyClose = function(stream)
            if stream and not closedSet[stream] then
                closedSet[stream] = true
                pcall(function() stream:close() end)
            end
        end
        safelyClose(stdin)
        safelyClose(stdout)
        safelyClose(stderr)

        if not ok then
            writeRed(process.error(), tostring(builtinErr), "\n")
        end

        restoreLocals()
        return
    end

    runPipeline(parsed, saved and assigns, getenv)
    restoreLocals()
end

executeTokens = function(rawTokens, getenv)
    local parts = {}
    local cur = {}
    for _, tok in ipairs(rawTokens) do
        if tok == ";" then
            if #cur == 0 then
                writeRed(process.error(), "ksh: syntax error near '" .. tok .. "'", "\n")
                return
            end
            parts[#parts + 1] = cur
            cur = {}
        else
            cur[#cur + 1] = tok
        end
    end

    if #cur > 0 then
        parts[#parts + 1] = cur
    end

    for _, part in ipairs(parts) do
        runCommandGroupInner(part, getenv)
    end
end

local function executeLine(line, getenv)
    line = line:gsub("[\r\n]+$", "")
    if line:match("^%s*$") then return end

    local tokens, err = tokenize(line)
    if not tokens then
        writeRed(process.error(), "ksh: syntax error: " .. tostring(err), "\n")
        if isRunningScript() then fatalScriptError = true end
        return
    end
    if #tokens == 0 then return end

    executeTokens(tokens, getenv)
end

runCommandString = function(command, wantOutput)
    if type(command) ~= "string" or #command == 0 then
        return false
    end

    local tokens = tokenize(command)
    if not tokens or #tokens == 0 then
        return false
    end

    local env = polaris.env.current()
    local savedIO = st().io
    local output = {}
    local stdin = ownStdin()
    local stdout = wantOutput and {
        write = function(_, ...)
            for i = 1, select("#", ...) do
                output[#output + 1] = tostring(select(i, ...))
            end
        end,
        flush = function() end,
        close = function() end,
    } or ownStdout()
    local stderr = ownStderr()

    st().io = { stdin = stdin, stdout = stdout, stderr = stderr }
    st().inCommandString = true
    local ok, err = xpcall(function()
        executeTokens(tokens, env.getenv)
    end, debug.traceback)
    st().inCommandString = nil
    st().io = savedIO

    if not ok then
        writeRed(process.error(), tostring(err), "\n")
    end

    if wantOutput then
        return table.concat(output)
    end
    return true
end

-- I am lazy so we just natively source stuff
local function sourceFile(path, getenv)
    local full = resolvePath(st().currPath, path)
    if not filesystem.exists(full) then return end
    if filesystem.isDirectory(full) then
        writeRed(process.error(), "ksh: " .. ioErr("is a directory", path), "\n")
        return
    end

    local f, reason = io.open(full, "r")
    if not f then
        writeRed(process.error(), "ksh: " .. ioErr(reason, path), "\n")
        return
    end

    local buf = {}
    while true do
        local chunk = f:read(math.huge)
        if not chunk then break end
        buf[#buf + 1] = chunk
    end

    f:close()
    for line in table.concat(buf):gmatch("[^\n]+") do
        executeLine(line, getenv)
    end
end

-- Scripts always go here
runScriptLines = function(full, getenv)
    local f, reason = io.open(full, "r")
    if not f then
        error(ioErr(reason, full), 0)
    end

    local buf = {}
    while true do
        local chunk = f:read(math.huge)
        if not chunk then break end
        buf[#buf + 1] = chunk
    end

    f:close()
    for line in table.concat(buf):gmatch("[^\n]+") do
        if fatalScriptError then break end
        executeLine(line, getenv)
    end
end

-- Run and go die
local function runScript(path, getenv)
    fatalScriptError = false
    local full = resolvePath(st().currPath, path)
    if not filesystem.exists(full) then
        writeRed(process.error(), "ksh: " .. ioErr("no such file or directory", path), "\n")
        process.exit()
    end

    if filesystem.isDirectory(full) then
        writeRed(process.error(), "ksh: " .. ioErr("is a directory", path), "\n")
        process.exit()
    end

    runScriptLines(full, getenv)
    process.exit()
end

builtins["source"] = function(args, stdin, stdout, stderr)
    if #args == 0 then return end
    sourceFile(args[1], polaris.env.current().getenv)
end

-- This is so much easier. Readline stuff below
local termioSession = termio.open({ kind = "tty", tty = tty })
local lineEditor = readline.new(termioSession, {
    prompt = function() return st().currPath .. "> " end,
})

-- Loop. I hate this.
local shellUid
local shellPid

local function shellLoop()
    local env = polaris.env.current()
    -- We know our uid
    shellUid = process.self().uid
    env.setenv("PWD", st().currPath)
    if not env.getenv("PATH") then
        env.setenv("PATH", "/usr/bin:/bin:/sbin")
    end

    -- Non-interactive script execution
    local scriptPath = env.args and env.args[1]
    if scriptPath then
        st().scriptArgs = env.args
        runScript(scriptPath, env.getenv)
        return
    end

    --tty:clear()
    sourceFile("/etc/.mshrc", env.getenv)

    while true do
        -- We kinda need input to always work back in the shell, so we can hopefully fix problems
        tty.attributes["xoff"] = false

        -- Fix doubledraw?
        local promptDrawn = signalPrompt
        signalPrompt = false

        local line = lineEditor:read(promptDrawn)

        if not line then
            if interactive then
                tty:write("exit\n")
            end
            tty:flush()
            return
        end

        -- I hope nothing comes back
        if process.isSignal(line) then
        else
            env.setenv("PWD", st().currPath)
            executeLine(line, env.getenv)
        end
    end
end

shellPid = process.self().pid
process.setHandle("HUP", function()
    drawPrompt()
end)
 
local ok, err = pcall(shellLoop)
tty.onSignal = prevOnSignal
if not ok then
    error(err, 0)
end
