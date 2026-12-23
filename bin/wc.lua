-- /bin/wc.lua
-- not much to say really, alot is just copy paste code
local filesystem = require("filesystem")
local getopt = require("ksh.getopt")

local showLines = false
local showBytes = false
local showChars = false
local showWords = false

local args = { ... }

local stopLoop = false

process.self().setHandle(process.SIG.INT, function()
    stopLoop = true
end)

-- -c bytes -m chars -w words -l lines
for opt, val in getopt(args, "lcmwH", { ["help"] = "H" }) do
    if opt == "l" then
        showLines = true
    elseif opt == "c" then
        showBytes = true
    elseif opt == "m" then
        showChars = true
    elseif opt == "w" then
        showWords = true
    elseif opt == "H" then
        io.writeln("Usage: wc [-l] [-c] [-m] [-w] [FILE...]")
        io.writeln("Counts lines, bytes, characters, or words from stdin or FILE(s)")
        io.writeln("If no FILE is supplied, or FILE(s) is -, reads from stdin")
        io.writeln("  -l, count lines")
        io.writeln("  -c, count bytes")
        io.writeln("  -m, count characters")
        io.writeln("  -w, count words")
        io.writeln("Defaults to -clw")
        os.exit(0)
    elseif opt == "?" then
        io.writelnError("wc: unrecognized option '" .. tostring(val) .. "'")
        os.exit(1)
    end
end

if args[1] == "--" then
    table.remove(args, 1)
end

if not showLines and not showBytes and not showChars and not showWords then
    showLines = true
    showWords = true
    showBytes = true
end

-- hopefully(?) multi file support
local targets = {}
for _, arg in ipairs(args) do
    if arg ~= "-" then
        table.insert(targets, console.resolvePath(console.currPath(), console.stripQuotes(arg)))
    else
        table.insert(targets, "-")
    end
end

if #targets == 0 then
    table.insert(targets, "-")
end

-- Oh yeah utf8 lib
local hasUtf8, utf8lib = pcall(require, "utf8")
if not hasUtf8 and type(rawget(_G, "utf8")) == "table" then
    utf8lib, hasUtf8 = rawget(_G, "utf8"), true
end

local utf8len = (hasUtf8 and type(utf8lib) == "table" and utf8lib.len) or nil
local byte, sub = string.byte, string.sub

-- I kinda need to count characters... for counting characters
local function countChars(data, pending)
    local s = pending .. data

    if pending == "" and utf8len then
        local n = utf8len(s)
        if n then
            return n, ""
        end
    end

    local n = #s
    local chars = 0
    local i = 1
    local rest = ""

    while i <= n do
        local b = byte(s, i)
        local width
        local minSecond, maxSecond = 0x80, 0xBF

        if b < 0x80 then
            width = 1
        elseif b >= 0xC2 and b <= 0xDF then
            width = 2
        elseif b == 0xE0 then
            width, minSecond = 3, 0xA0
        elseif b >= 0xE1 and b <= 0xEC or b >= 0xEE and b <= 0xEF then
            width = 3
        elseif b == 0xED then
            width, maxSecond = 3, 0x9F
        elseif b == 0xF0 then
            width, minSecond = 4, 0x90
        elseif b >= 0xF1 and b <= 0xF3 then
            width = 4
        elseif b == 0xF4 then
            width, maxSecond = 4, 0x8F
        end

        if not width then
            i = i + 1
        elseif width == 1 then
            chars = chars + 1
            i = i + 1
        elseif i + width - 1 > n then
            -- incomplete
            local ok = true
            for j = i + 1, n do
                local c = byte(s, j)
                local lo = (j == i + 1) and minSecond or 0x80
                if c < lo or c > maxSecond then
                    ok = false
                    break
                end
            end

            if ok then
                rest = sub(s, i)
            end
            break
        else
            local c2 = byte(s, i + 1)
            local ok = c2 >= minSecond and c2 <= maxSecond
            if ok then
                for j = i + 2, i + width - 1 do
                    local c = byte(s, j)
                    if c < 0x80 or c > 0xBF then
                        ok = false
                        break
                    end
                end
            end

            if ok then
                chars = chars + 1
                i = i + width
            else
                i = i + 1
            end
        end
    end

    return chars, rest
end

local function newCounter()
    return {
        lines = 0,
        words = 0,
        bytes = 0,
        chars = 0,
        pending = "",
        inWord = false,
    }
end

local function countData(counter, data)
    if #data == 0 then return end

    counter.bytes = counter.bytes + #data

    local _, lines = data:gsub("\n", "")
    counter.lines = counter.lines + lines

    local _, runs = data:gsub("%S+", "")
    if counter.inWord and sub(data, 1, 1):match("%S") then
        runs = runs - 1
    end

    counter.words = counter.words + math.max(0, runs)
    counter.inWord = sub(data, -1):match("%S") ~= nil

    local chars, pending = countChars(data, counter.pending)
    counter.chars = counter.chars + chars
    counter.pending = pending
end

-- Its different for performance reasons mostly
local function processStdin()
    local counter = newCounter()

    local stdinInfo = require("io").describeStream(io.stdin)

    if stdinInfo.kind == "pipe" then
        local chunkSize = 4096
        local chunkCount = 0
        local chunk = io.stdin:read(chunkSize)

        while chunk and not stopLoop do
            countData(counter, chunk)

            chunkCount = chunkCount + 1
            if chunkCount % 4 == 0 then
                coroutine.yield()
            end

            chunk = io.stdin:read(chunkSize)
        end
    else
        local lineCount = 0
        while not stopLoop do
            local line, _, noNewline = io.read("l")
            if not line then break end

            local data = noNewline and line or (line .. "\n")
            countData(counter, data)

            lineCount = lineCount + 1
            if lineCount % 64 == 0 then
                coroutine.yield()
            end
        end
    end

    return counter.lines, counter.words, counter.bytes, counter.chars
end

-- See above. Performance
local function processFile(target)
    if not filesystem.exists(target) then
        io.writelnError("wc: " .. target .. ": No such file or directory")
        return nil, nil, nil, nil
    end

    if filesystem.isDirectory(target) then
        io.writelnError("wc: " .. target .. ": Is a directory")
        return nil, nil, nil, nil
    end

    local handle, reason = io.open(target, "rb")
    if not handle then
        io.writelnError("wc: " .. target .. ": " .. tostring(reason))
        return nil, nil, nil, nil
    end

    local counter = newCounter()

    local chunkSize = 4096
    local chunkCount = 0
    local chunk = handle:read(chunkSize)

    while chunk and not stopLoop do
        countData(counter, chunk)

        chunkCount = chunkCount + 1
        if chunkCount % 4 == 0 then
            coroutine.yield()
        end

        chunk = handle:read(chunkSize)
    end

    handle:close()

    return counter.lines, counter.words, counter.bytes, counter.chars
end

-- total but louder
local grandTotalLines = 0
local grandTotalWords = 0
local grandTotalBytes = 0
local grandTotalChars = 0
local fileCount = 0

-- Do the thing
for _, target in ipairs(targets) do
    local lines, words, bytes, chars
    if target == "-" then
        lines, words, bytes, chars = processStdin()
    else
        lines, words, bytes, chars = processFile(target)
    end

    if stopLoop then
        os.exit(130)
    end

    if lines then
        local output = ""
        if showLines then output = output .. string.format("%8d", lines) end
        if showWords then output = output .. string.format("%8d", words) end
        if showChars then output = output .. string.format("%8d", chars) end
        if showBytes then output = output .. string.format("%8d", bytes) end
        if target ~= "-" then
            output = output .. " " .. target
        end
        io.writeln(output)

        grandTotalLines = grandTotalLines + lines
        grandTotalWords = grandTotalWords + words
        grandTotalBytes = grandTotalBytes + bytes
        grandTotalChars = grandTotalChars + chars
        fileCount = fileCount + 1
    end

    coroutine.yield()
end

if stopLoop then
    os.exit(130)
end

if fileCount > 1 then
    local output = ""
    if showLines then output = output .. string.format("%8d", grandTotalLines) end
    if showWords then output = output .. string.format("%8d", grandTotalWords) end
    if showChars then output = output .. string.format("%8d", grandTotalChars) end
    if showBytes then output = output .. string.format("%8d", grandTotalBytes) end
    output = output .. " total"
    io.writeln(output)
end
