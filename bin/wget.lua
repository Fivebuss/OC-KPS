-- /bin/wget.lua
-- Basic ass wget but it works good enough for now
local component = require("component")
local computer = require("computer")
local fs = require("filesystem")
local getopt = require("ksh.getopt")

local chunkSize = 8192
local connectTimeout = 15 -- Isnt this standard?
local readTimeout = 30

local args = { ... }

local logArg = nil
local outArg = nil
local quiet = false
local showProgress = false

local stopLoop = false

process.self().setHandle(process.SIG.INT, function()
    stopLoop = true
end)

local function printUsage()
    io.writeln("Usage: wget [-o LOG|-] [-O FILE|-] [-q] [--show-progress] URL")
    io.writeln("Downloads a file from URL")
    io.writeln("  -o LOG          log messages to LOG, - for stdout")
    io.writeln("  -O FILE         save the document to FILE, - for stdout")
    io.writeln("  -q              quiet, no messages")
    io.writeln("  --show-progress show a progress indicator while downloading")
    os.exit(0)
end

for opt, val in getopt(args, "o:O:qpH", { ["help"] = "H", ["show-progress"] = "p" }) do
    if opt == "o" then
        logArg = val
    elseif opt == "O" then
        outArg = val
    elseif opt == "q" then
        quiet = true
    elseif opt == "p" then
        showProgress = true
    elseif opt == "H" then
        printUsage()
    elseif opt == "?" then
        io.writelnError("wget: unrecognized option '" .. tostring(val) .. "'")
        os.exit(1)
    elseif opt == ":" then
        io.writelnError("wget: option '" .. tostring(val) .. "' requires an argument")
        os.exit(1)
    end
end

if args[1] == "--" then
    table.remove(args, 1)
end

if #args < 1 then
    io.writelnError("wget: missing URL")
    os.exit(1)
elseif #args > 1 then
    io.writelnError("wget: only one URL is supported")
    os.exit(1)
end

local url = args[1]
local progress = showProgress and not quiet

local function defaultName(target)
    local path = target:gsub("^%a[%w+%.%-]*://", "")
    path = path:gsub("[?#].*$", "")
    local name = path:match("/([^/]*)$")
    if not name or name == "" or path:sub(-1) == "/" then
        return "index.html"
    end
    return name
end

local outGiven = outArg ~= nil
local outTarget = outGiven and console.stripQuotes(outArg) or nil
local outToStdout = outTarget == "-"
local outPath
if outToStdout then
    outPath = "-"
elseif outGiven then
    outPath = console.resolvePath(console.currPath(), outTarget)
else
    outPath = console.resolvePath(console.currPath(), defaultName(url))
end


-- Helpful
local logHandle = nil
local logToStdout = false
if logArg then
    logArg = console.stripQuotes(logArg)
    if logArg == "-" then
        logToStdout = true
    else
        local logPath = console.resolvePath(console.currPath(), logArg)
        local err
        logHandle, err = io.open(logPath, "wb")
        if not logHandle then
            io.writelnError("wget: cannot open log file '" .. logPath .. "': " .. tostring(err))
            os.exit(1)
        end
    end
end

local function logMsg(msg)
    if logToStdout then
        io.write(msg .. "\n")
        io.flush()
    elseif logHandle then
        logHandle:write(msg .. "\n")
    elseif not quiet then
        io.stderr:write(msg .. "\n")
    end
end

local function writeProgress(str)
    if outToStdout then
        io.stderr:write(str)
        io.stderr:flush()
    else
        io.write(str)
        io.flush()
    end
end

local card, cardErr = nil, nil
do
    local ok, proxy = pcall(component.getPrimary, "internet")
    if ok and proxy then
        if proxy.isHttpEnabled and not proxy.isHttpEnabled() then
            cardErr = "HTTP is disabled on the internet card"
        else
            card = proxy
        end
    else
        cardErr = "no internet card available"
    end
end

if not card then
    logMsg("wget: " .. cardErr)
    if logHandle then
        logHandle:close()
    end
    os.exit(1)
end

local function fetch(target, path, output)
    local h, e = card.request(target)
    if not h then
        return nil, e or "request failed"
    end

    local start = computer.uptime()

    -- This isnt a good solution
    while true do
        if stopLoop then
            h.close()
            return nil, "interrupted"
        end

        local ok, reason = h.finishConnect()
        if ok then break end

        if reason then
            h.close()
            return nil, reason
        end

        if computer.uptime() - start > connectTimeout then
            h.close()
            return nil, "connection timed out"
        end

        process.sleep(0.05)
    end

    logMsg("Established connection")

    local status, message = h.response()
    if not status or status < 200 or status >= 300 then
        h.close()
        return nil, "HTTP error: " .. tostring(status) .. (message and (" " .. tostring(message)) or "")
    end

    logMsg("Saving to: '" .. path .. "'")

    local f = output
    if not f then
        local err
        f, err = io.open(path, "wb")
        if not f then
            h.close()
            return nil, err or "cannot open output file"
        end
    end

    if progress then
        writeProgress("[")
    end

    local total = 0
    start = computer.uptime()

    -- Finally download it
    while true do
        if stopLoop then
            h.close()
            f:close()
            return nil, "interrupted"
        end

        local d, reason = h.read(chunkSize)

        if d == nil then
            if reason then
                h.close()
                f:close()
                return nil, reason
            end
            break
        end

        if #d > 0 then
            f:write(d)
            total = total + #d

            if progress then
                writeProgress(":")
            end

            start = computer.uptime()
            coroutine.yield()
        else
            if computer.uptime() - start > readTimeout then
                h.close()
                f:close()
                return nil, "read timed out"
            end

            process.sleep(0.05)
        end
    end

    h.close()
    f:close()

    if progress then
        writeProgress("]\n")
    end

    logMsg("'" .. path .. "' saved [" .. total .. "]")
    return true
end

-- Stupid name
local output = nil
if outToStdout then
    output = {
        write = function(_, data)
            io.write(data)
            return io.flush()
        end,
        close = function()
            return true
        end,
    }
end

local ok, err = fetch(url, outPath, output)

if not ok then
    logMsg("wget: " .. tostring(err))
    if logHandle then
        logHandle:close()
    end
    if not outGiven and err ~= "interrupted" then
        fs.remove(outPath)
    end
    os.exit(err == "interrupted" and 130 or 1)
end

if logHandle then
    logHandle:close()
end

os.exit(0)
