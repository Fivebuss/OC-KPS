-- /bin/tail.lua
local filesystem = require("filesystem")

local FAST_SEEK_MODE = true
local DEFAULT_LINES = 10
local READ_CHUNK_SIZE = 4096
local YIELD_CHUNKS = 16
local YIELD_LINES = 32

local modeLines = true
local modeCount = DEFAULT_LINES
local fileArgs = {}
local stopLoop = false
local follow = false

process.self().setHandle(process.SIG.INT, function()
    stopLoop = true
end)

-- Support -n and -c
local function parseCount(value, option, original)
    local n = tonumber(value)

    if not n or n < 0 or n == math.huge or n ~= n then
        io.writelnError(
            "tail: invalid number of " .. option .. ": '" ..
            tostring(original) .. "'"
        )
        os.exit(1)
    end

    return math.floor(n)
end

local function setMode(option, value)
    if option == "-n" then
        modeLines = true
        modeCount = parseCount(value, "lines", value)
    elseif option == "-c" then
        modeLines = false
        modeCount = parseCount(value, "bytes", value)
    elseif option == "-f" then
        follow = true
    end
end

for _, a in ipairs(args) do
    if a == "--help" then
        io.writeln("Usage: tail [-f] [-n N] [-c N] [FILE...]")
        io.writeln("Outputs the last N bytes or lines of FILE(s)")
        io.writeln("If no FILE is given, or if FILE is -, in which case it will tail until EOF")
        io.writeln("  -f, follow file updates")
        io.writeln("  -n N, number of lines to output")
        io.writeln("  -c N, number of bytes to output")
        io.writeln("tail -- ; skips parsing options entirely (So filenames can start with -)")
        os.exit(0)
    end
end

local i = 1

while i <= #args do
    local a = args[i]

    if a == "--" then
        for j = i + 1, #args do
            fileArgs[#fileArgs + 1] = args[j]
        end
        break
    elseif a == "-f" then
        follow = true
    elseif a == "-n" or a == "-c" then
        i = i + 1

        if i > #args then
            io.writelnError("tail: option requires an argument -- " .. a)
            os.exit(1)
        end

        setMode(a, args[i])
    elseif a:sub(1, 2) == "-n" or a:sub(1, 2) == "-c" then
        local option = a:sub(1, 2)
        setMode(option, a:sub(3))
    elseif a:sub(1, 1) == "-" and a ~= "-" then
        io.writelnError("tail: unknown option: " .. a)
        os.exit(1)
    else
        fileArgs[#fileArgs + 1] = a
    end

    i = i + 1
end

local function printHeader(name)
    io.write("==> " .. name .. " <==\n")
    io.flush()
end

local function yield()
    coroutine.yield()
    return stopLoop
end

-- Oh boy! Lets do the funny seek thing
local function trySeek(handle, whence, offset)
    if type(handle.seek) ~= "function" then
        return nil
    end

    local ok, pos = pcall(handle.seek, handle, whence, offset)

    if not ok or type(pos) ~= "number" or pos ~= pos or pos == math.huge then
        return nil
    end

    return pos
end

local function getFileSize(handle)
    return trySeek(handle, "end", 0)
end

local function seekTailBytesHandle(handle, size, count)
    if count == 0 or size == 0 then
        return true
    end

    local take = math.min(size, count)
    local pos = trySeek(handle, "end", -take)

    if pos ~= size - take then
        return false
    end

    local remaining = size - pos
    local chunkCount = 0

    while remaining > 0 and not stopLoop do
        local chunk = handle:read(math.min(READ_CHUNK_SIZE, remaining))

        if not chunk or #chunk == 0 then
            break
        end

        if not io.write(chunk) then
            break
        end

        remaining = remaining - #chunk
        chunkCount = chunkCount + 1

        if remaining > 0 and chunkCount % YIELD_CHUNKS == 0 and yield() then
            break
        end
    end

    return true
end

-- Fast?
local function seekTailLinesHandle(handle, size, count)
    if count == 0 or size == 0 then
        return true
    end

    local fromEnd = 0
    local blocks = {}
    local newlineCount = 0
    local chunkCount = 0
    local endsWithNewline = nil

    while fromEnd < size and not stopLoop do
        local blockSize = math.min(READ_CHUNK_SIZE, size - fromEnd)
        local nextEnd = fromEnd + blockSize

        if trySeek(handle, "end", -nextEnd) ~= size - nextEnd then
            return false
        end

        local block = ""

        while #block < blockSize do
            local piece = handle:read(blockSize - #block)

            if not piece or #piece == 0 then
                return false
            end

            block = block .. piece
        end

        fromEnd = nextEnd
        blocks[#blocks + 1] = block
        newlineCount = newlineCount + select(2, block:gsub("\n", ""))
        chunkCount = chunkCount + 1

        if endsWithNewline == nil then
            endsWithNewline = block:sub(-1) == "\n"
        end

        local needed = count + (endsWithNewline and 1 or 0)

        if newlineCount >= needed then
            break
        end

        if chunkCount % YIELD_CHUNKS == 0 and yield() then
            return true
        end
    end

    if stopLoop then
        return true
    end

    local parts = {}

    -- Whoops forgot
    for j = #blocks, 1, -1 do
        parts[#parts + 1] = blocks[j]
    end

    local suffix = table.concat(parts)
    local needed = count + (endsWithNewline and 1 or 0)
    local startIdx = 1

    if newlineCount >= needed then
        local found = 0

        for p = #suffix, 1, -1 do
            if suffix:byte(p) == 10 then
                found = found + 1

                if found == needed then
                    startIdx = p + 1
                    break
                end
            end
        end
    end

    io.write(suffix:sub(startIdx))
    return true
end

-- This is problematic as a really bigass line can cause issues but its fine
local function tailLinesHandle(handle, count)
    if count == 0 then
        return
    end

    local lines = {}
    local total = 0
    local lineCount = 0

    local function saveLine(line)
        total = total + 1
        lines[((total - 1) % count) + 1] = line
    end

    local readLine

    if handle.readLine then
        readLine = function()
            return handle:readLine()
        end
    else
        local buffer = ""
        local eof = false

        readLine = function()
            while true do
                local newline = buffer:find("\n", 1, true)

                if newline then
                    local line = buffer:sub(1, newline)
                    buffer = buffer:sub(newline + 1)
                    return line
                end

                if eof then
                    if #buffer == 0 then
                        return nil
                    end

                    local line = buffer
                    buffer = ""
                    return line
                end

                local chunk = handle:read(READ_CHUNK_SIZE)

                if not chunk or #chunk == 0 then
                    eof = true
                else
                    buffer = buffer .. chunk
                end
            end
        end
    end

    while not stopLoop do
        local line = readLine()

        if not line then
            break
        end

        saveLine(line)
        lineCount = lineCount + 1

        if lineCount % YIELD_LINES == 0 and yield() then
            break
        end
    end

    local first = math.max(1, total - count + 1)

    for index = first, total do
        local line = lines[((index - 1) % count) + 1]

        if line and not io.write(line) then
            break
        end
    end
end

local function tailBytesHandle(handle, count)
    if count == 0 then
        return
    end

    local chunks = {}
    local totalBytes = 0
    local firstChunk = 1
    local lastChunk = 0
    local chunkCount = 0

    while not stopLoop do
        local chunk = handle:read(READ_CHUNK_SIZE)

        if not chunk or #chunk == 0 then
            break
        end

        lastChunk = lastChunk + 1
        chunks[lastChunk] = chunk
        totalBytes = totalBytes + #chunk

        while totalBytes > count and firstChunk <= lastChunk do
            local excess = totalBytes - count
            local first = chunks[firstChunk]

            if #first <= excess then
                totalBytes = totalBytes - #first
                chunks[firstChunk] = nil
                firstChunk = firstChunk + 1
            else
                chunks[firstChunk] = first:sub(excess + 1)
                totalBytes = count
            end
        end

        chunkCount = chunkCount + 1

        if chunkCount % YIELD_CHUNKS == 0 and yield() then
            break
        end
    end

    for j = firstChunk, lastChunk do
        local chunk = chunks[j]

        if chunk and not io.write(chunk) then
            break
        end
    end
end

local function processStdin()
    if modeLines then
        local lines = {}
        local nextLine = 1
        local lineCount = 0

        while not stopLoop do
            local line, _, noNewline = io.read("l")

            if not line then
                break
            end

            local output = noNewline and line or (line .. "\n")

            if modeCount > 0 then
                lines[#lines + 1] = output

                if #lines - nextLine + 1 > modeCount then
                    lines[nextLine] = nil
                    nextLine = nextLine + 1
                end
            end

            lineCount = lineCount + 1

            if lineCount % YIELD_LINES == 0 and yield() then
                break
            end
        end

        for j = nextLine, #lines do
            if lines[j] and not io.write(lines[j]) then
                break
            end
        end
    else
        local chunks = {}
        local totalBytes = 0
        local firstChunk = 1
        local lastChunk = 0
        local chunkCount = 0

        while not stopLoop do
            local chunk = io.read(READ_CHUNK_SIZE)

            if not chunk or #chunk == 0 then
                break
            end

            lastChunk = lastChunk + 1
            chunks[lastChunk] = chunk
            totalBytes = totalBytes + #chunk

            -- Chunks cause issues sometimes tbh
            while totalBytes > modeCount and firstChunk <= lastChunk do
                local excess = totalBytes - modeCount
                local first = chunks[firstChunk]

                if #first <= excess then
                    totalBytes = totalBytes - #first
                    chunks[firstChunk] = nil
                    firstChunk = firstChunk + 1
                else
                    chunks[firstChunk] = first:sub(excess + 1)
                    totalBytes = modeCount
                end
            end

            chunkCount = chunkCount + 1

            if chunkCount % YIELD_CHUNKS == 0 and yield() then
                break
            end
        end

        for j = firstChunk, lastChunk do
            if chunks[j] and not io.write(chunks[j]) then
                break
            end
        end
    end

    io.flush()
end

-- This gave me weird issues
local function processFile(rawArg)
    if rawArg == "-" then
        processStdin()
        return true
    end

    local target = console and console.stripQuotes(rawArg) or rawArg
    local fullPath = console
        and console.resolvePath(console.currPath(), target)
        or target

    if filesystem.isDirectory(fullPath) then
        io.writelnError("tail: " .. rawArg .. ": Is a directory")
        return false
    end

    local handle, reason = io.open(fullPath, "rb")

    if not handle then
        handle, reason = io.open(fullPath, "r")
    end

    if not handle then
        io.writelnError(
            "tail: " .. rawArg .. ": Cannot open file: " ..
            tostring(reason)
        )
        return false
    end

    local ok, err = pcall(function()
        local fast = false

        if FAST_SEEK_MODE and modeCount > 0 then
            local size = getFileSize(handle)

            if size then
                if modeLines then
                    fast = seekTailLinesHandle(handle, size, modeCount)
                else
                    fast = seekTailBytesHandle(handle, size, modeCount)
                end
            end
        end

        -- please work
        if not fast then
            if trySeek(handle, "set", 0) == 0 then
                if modeLines then
                    tailLinesHandle(handle, modeCount)
                else
                    tailBytesHandle(handle, modeCount)
                end
            else
                local fallback, fallbackReason = io.open(fullPath, "rb")
                    or io.open(fullPath, "r")

                if fallback then
                    if modeLines then
                        tailLinesHandle(fallback, modeCount)
                    else
                        tailBytesHandle(fallback, modeCount)
                    end

                    fallback:close()
                else
                    io.writelnError(
                        "tail: " .. rawArg .. ": Cannot open file: " ..
                        tostring(fallbackReason)
                    )
                end
            end
        end

        io.flush()

        -- Yay you can follow
        if follow and not stopLoop and rawArg ~= "-" then
            while not stopLoop do
                local ok, added = polaris.call("watch", fullPath)
                if not ok then break end

                local f = io.open(fullPath, "rb") or io.open(fullPath, "r")
                if not f then break end

                f:seek("end", -(added or 0))
                local data = f:read(added)
                if data then
                    io.write(data)
                    io.flush()
                end
                f:close()
            end
        end
    end)

    handle:close()

    if not ok then
        error(err, 0)
    end

    return true
end

if #fileArgs == 0 then
    processStdin()
else
    local hasError = false
    local multiFile = #fileArgs > 1

    for _, arg in ipairs(fileArgs) do
        if stopLoop then
            break
        end

        if multiFile then
            local label = arg == "-" and "standard input" or arg
            printHeader(label)
        end

        if not processFile(arg) then
            hasError = true
        end

        if multiFile then
            io.write("\n")
            io.flush()
        end
    end

    if hasError then
        os.exit(1)
    end
end
