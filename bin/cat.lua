-- /bin/cat.lua
local getopt = require("ksh.getopt")

local byte, char, sub = string.byte, string.char, string.sub

local chunkSize = 4096
local stopLoop = false

local showNonprinting = false
local showEnds = false
local showTabs = false
local displayActive = false

-- mmm handlers
process.self().setHandle(process.SIG.INT, function()
    stopLoop = true
end)

local ctrlMap = {}
for b = 0, 31 do
    ctrlMap[b] = "^" .. char(b + 64)
end
ctrlMap[127] = "^?"

-- Conv to the style we want
local function escapeData(data)
    local out = {}
    local last = 1
    local n = #data

    for i = 1, n do
        local b = byte(data, i)
        local rep

        if b == 10 and showEnds then
            rep = "$\n"
        elseif b == 9 and showTabs then
            rep = "^I"
        elseif showNonprinting then
            if b >= 128 then
                local low = b - 128
                rep = "M-" .. (ctrlMap[low] or char(low))
            elseif b < 32 or b == 127 then
                rep = ctrlMap[b]
            end
        end

        if rep then
            out[#out + 1] = sub(data, last, i - 1)
            out[#out + 1] = rep
            last = i + 1
        end
    end

    if last == 1 then
        return data
    end

    out[#out + 1] = sub(data, last)
    return table.concat(out)
end

-- I hope pipes work again
local function chunkRead(reader)
    local count = 0

    while not stopLoop do
        local chunk = reader:read(chunkSize)
        if not chunk then break end

        if displayActive then
            chunk = escapeData(chunk)
        end

        local ok = io.write(chunk)
        if not ok then break end

        count = count + #chunk

        if count >= 2048 then
            count = 0
            coroutine.yield()
        end
    end
end

-- interactive
local function readStdin()
    while true do
        -- "L" keeps the exact line ending (\r\n, \n, or none at EOF)
        local line = io.read("L")
        if not line or stopLoop then break end

        if displayActive then
            line = escapeData(line)
        end

        if not io.write(line) then break end
        if not io.flush() then break end

        coroutine.yield()
    end
end

local function processTarget(rawArg)
    -- '-' is stdin
    if rawArg == "-" then
        readStdin()
        return true
    end

    local target = console and console.stripQuotes(rawArg) or rawArg
    local fullPath = console and console.resolvePath(console.currPath(), target) or target

    local handle, reason = io.open(fullPath, "rb")
    if not handle then
        handle, reason = io.open(fullPath, "r")
    end

    if not handle then
        if reason == "is a directory" then
            io.writelnError("cat: " .. rawArg .. ": Is a directory")
        elseif reason == "file not found" or reason == "no such file or directory" then
            io.writelnError("cat: " .. rawArg .. ": No such file or directory")
        else
            io.writelnError("cat: " .. rawArg .. ": Cannot open file: " .. tostring(reason))
        end
        return false
    end

    chunkRead(handle)
    handle:close()
    return true
end

-- Begin
local args = { ... }
local fileArgs = {}
local helpRequested = false

local longopts = {
    ["show-nonprinting"] = "v",
    ["show-ends"] = "E",
    ["show-tabs"] = "T",
    ["show-all"] = "A",
    ["help"] = "h",
}

for opt, val in getopt(args, "vEeTtAh", longopts) do
    if opt == "v" then
        showNonprinting = true
    elseif opt == "E" then
        showEnds = true
    elseif opt == "e" then
        showNonprinting, showEnds = true, true
    elseif opt == "T" then
        showTabs = true
    elseif opt == "t" then
        showNonprinting, showTabs = true, true
    elseif opt == "A" then
        showNonprinting, showEnds, showTabs = true, true, true
    elseif opt == "h" then
        helpRequested = true
    elseif opt == "?" then
        io.writelnError("cat: unrecognized option '" .. tostring(val) .. "'")
        os.exit(1)
    end
end

if args[1] == "--" then
    table.remove(args, 1)
end

for _, a in ipairs(args) do
    fileArgs[#fileArgs + 1] = a
end

displayActive = showNonprinting or showEnds or showTabs

if helpRequested then
    io.writeln("Usage: cat [-vETeA] [FILE]...")
    io.writeln("Concatenates files to stdout")
    io.writeln("\nWith no FILE(s), or when FILE is -, reads from stdin")
    io.writeln("  -v, --show-nonprinting, use ^ and M- notation, except for LFD and TAB")
    io.writeln("  -E, --show-ends, display $ at end of each line")
    io.writeln("  -T, --show-tabs, display TAB characters as ^I")
    io.writeln("  -e, equivalent to -vE")
    io.writeln("  -t, equivalent to -vT")
    io.writeln("  -A, --show-all, equivalent to -vET")
    os.exit(0)
end

if #fileArgs == 0 then
    readStdin()
else
    local hasError = false
    for _, arg in ipairs(fileArgs) do
        if not processTarget(arg) then
            hasError = true
        end
    end

    if hasError then
        os.exit(1)
    end
end
