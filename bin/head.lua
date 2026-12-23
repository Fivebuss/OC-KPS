-- /bin/head.lua
local filesystem = require("filesystem")

local DEFAULT_LINES = 10
local READ_CHUNK_SIZE = 4096
local YIELD_CHUNKS = 16
local YIELD_LINES = 32

local modeLines = true
local modeCount = DEFAULT_LINES
local fileArgs = {}

local stopLoop = false

process.self().setHandle(process.SIG.INT, function()
    stopLoop = true
end)


-- il support -n and -c
local function parseCount(value, option, original)
    local n = tonumber(value)

    if not n or n < 0 or n == math.huge or n ~= n then
        io.writelnError(
            "head: invalid number of " .. option .. ": '" ..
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
    else
        modeLines = false
        modeCount = parseCount(value, "bytes", value)
    end
end

for _, a in ipairs(args) do
    if a == "--help" then
        io.writeln("Usage: head [-n N] [-c N] [FILE...]")
        io.writeln("Displays the first N lines or bytes of FILE or stdin")
        io.writeln("If no FILE is given, or FILE is -, defaults to stdin")
        io.writeln("  -n N, number of lines to output")
        io.writeln("  -c N, number of bytes to output")
        io.writeln("head -- ; skips parsing options entirely (So filenames can start with -)")
        os.exit(0)
    end
end

local i = 1
local argCount = #args

while i <= argCount do
    local a = args[i]

    if a == "--" then
        for j = i + 1, argCount do
            fileArgs[#fileArgs + 1] = args[j]
        end
        break
    elseif a == "-n" or a == "-c" then
        i = i + 1

        if i > argCount then
            io.writelnError("head: option requires an argument -- " .. a)
            os.exit(1)
        end

        setMode(a, args[i])
    elseif a:sub(1, 2) == "-n" or a:sub(1, 2) == "-c" then
        setMode(a:sub(1, 2), a:sub(3))
    elseif a:sub(1, 1) == "-" then
        io.writelnError("head: unknown option: " .. a)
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

local function headBytesHandle(handle, remaining)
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
end

local function lineReader(handle)
    local buffer = ""
    local pos = 1
    local eof = false
    local parts = {}
    local partCount = 0

    return function()
        while true do
            local newline = buffer:find("\n", pos, true)

            if newline then
                local first = buffer:sub(pos, newline)
                pos = newline + 1

                if partCount == 0 then
                    return first
                end

                partCount = partCount + 1
                parts[partCount] = first

                local line = table.concat(parts, "", 1, partCount)
                partCount = 0

                return line
            end

            if pos <= #buffer then
                partCount = partCount + 1
                parts[partCount] = buffer:sub(pos)
            end

            buffer = ""
            pos = 1

            if eof then
                if partCount == 0 then
                    return nil
                end

                local line = table.concat(parts, "", 1, partCount)
                partCount = 0

                return line
            end

            local chunk = handle:read(READ_CHUNK_SIZE)

            if not chunk or #chunk == 0 then
                eof = true
            else
                buffer = chunk
            end
        end
    end
end

local function linesHandle(handle, remaining)
    local readLine

    if handle.readLine then
        readLine = function()
            return handle:readLine()
        end
    else
        readLine = lineReader(handle)
    end

    local lineCount = 0

    while remaining > 0 and not stopLoop do
        local line = readLine()

        if not line then
            break
        end

        if not io.write(line) then
            break
        end

        remaining = remaining - 1
        lineCount = lineCount + 1

        if remaining > 0 and lineCount % YIELD_LINES == 0 and yield() then
            break
        end
    end
end

local function processStdin()
    local remaining = modeCount

    if modeLines then
        local lines = {}
        local lineCount = 0

        while remaining > 0 and not stopLoop do
            local line, _, noNewline = io.read("l")

            if not line then
                break
            end

            lines[#lines + 1] =
                noNewline and line or (line .. "\n")

            remaining = remaining - 1
            lineCount = lineCount + 1

            if remaining > 0 and lineCount % YIELD_LINES == 0 and yield() then
                break
            end
        end

        if #lines > 0 then
            io.write(table.concat(lines))
        end
    else
        local chunkCount = 0

        while remaining > 0 and not stopLoop do
            local chunk = io.read(math.min(READ_CHUNK_SIZE, remaining))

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
    end

    io.flush()
end

-- File support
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
        io.writelnError("head: " .. rawArg .. ": Is a directory")
        return false
    end

    local handle, reason = io.open(fullPath, "rb")

    if not handle then
        handle, reason = io.open(fullPath, "r")
    end

    if not handle then
        io.writelnError(
            "head: " .. rawArg .. ": Cannot open file: " ..
            tostring(reason)
        )
        return false
    end

    local ok, err = pcall(function()
        if modeLines then
            linesHandle(handle, modeCount)
        else
            headBytesHandle(handle, modeCount)
        end

        io.flush()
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
