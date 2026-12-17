-- /bin/kmake
-- Builds bundles of thingies from /etc/kmake/

local filesystem = require("filesystem")
local parser     = require("luaparser")
local process    = require("process")
local getopt     = require("ksh.getopt")

local arglist    = args or {}
local configs, byName, chosen, targets, backups, readBuffer, progressBarBuffer, status

-- Give me my memory back!
local function exitCleanup(keepRestoreState)
    if not keepRestoreState then
        backups = nil
        readBuffer = nil
    end
    arglist = nil
    configs = nil
    byName = nil
    chosen = nil
    targets = nil
    progressBarBuffer = nil
    status = nil
    parser = nil
    package.loaded["luaparser"] = nil
end

local doGc = true

for opt, val in getopt(arglist, "f", {}) do
    if opt == "f" then
        doGc = false
    elseif opt == "?" then
        io.writelnError("kmake: unrecognized option '" .. tostring(val) .. "'")
        exitCleanup()
        os.exit(1)
    end
end

local CFG_DIR = "/etc/kmake"
readBuffer = {}

local function readFile(path)
    local handle, reason = io.open(path, "r")
    if not handle then return nil, reason end

    local chunks = readBuffer
    local n = 0
    while true do
        local chunk = handle:read(4096)
        if not chunk then break end

        n = n + 1
        chunks[n] = chunk
    end

    handle:close()
    local data = table.concat(chunks, "", 1, n)
    for i = 1, n do chunks[i] = nil end
    return data
end

local function writeFile(path, data)
    local handle, reason = io.open(path, "w")
    if not handle then return nil, reason end

    local ok, err = handle:write(data)
    handle:close()
    if not ok then return nil, err end
    return true
end

configs = {}

-- This is bad
if filesystem.exists(CFG_DIR) then
    for f in filesystem.list(CFG_DIR) do
        local raw = f:match("^(.+)%.kmake$")
        local path = filesystem.concat(CFG_DIR, f)
        if raw and not filesystem.isDirectory(path) then
            configs[#configs + 1] = {
                name = raw:match("^%d+_(.+)$") or raw,
                file = path,
            }
        end
    end
end

table.sort(configs, function(a, b) return a.file < b.file end)


-- Fix
local function loadConfig(entry)
    local src, reason = readFile(entry.file)
    if not src then
        return nil, "cannot open " .. entry.file .. ": " .. tostring(reason)
    end

    local ast, err = parser.parse(src, entry.file)
    parser.clearCaches()
    if not ast then
        return nil, "cannot parse " .. entry.file .. ": " .. tostring(err)
    end

    local cfg, cerr = parser.toValue(ast)
    parser.clearCaches()
    if not cfg then
        return nil, "cannot read config " .. entry.file .. ": " .. tostring(cerr)
    end

    if type(cfg.name) ~= "string" or type(cfg.bundle) ~= "string" or
        type(cfg.files) ~= "table" or type(cfg.minify) ~= "boolean" then
        return nil, "invalid config " .. entry.file
    end

    for _, path in ipairs(cfg.files) do
        if type(path) ~= "string" then
            return nil, "invalid file entry in " .. entry.file
        end
    end
    return cfg
end

byName = {}
for _, entry in ipairs(configs) do
    byName[entry.name] = entry
end

local makeAll = false
for _, a in ipairs(arglist) do
    if a == "all" then makeAll = true end
end

chosen = {}
if makeAll then
    for _, entry in ipairs(configs) do
        if entry.name ~= "all" then
            chosen[#chosen + 1] = entry
        end
    end
elseif #arglist == 0 then
    for i = 1, math.min(2, #configs) do
        chosen[#chosen + 1] = configs[i]
    end
else
    local seen = {}
    for _, a in ipairs(arglist) do
        if a ~= "all" and not seen[a] then
            seen[a] = true
            local entry = byName[a]
            if not entry then
                io.writelnError("kmake: no such config: " .. a)
                exitCleanup()
                os.exit(1)
            end
            chosen[#chosen + 1] = entry
        end
    end
end

targets = {}
for _, entry in ipairs(chosen) do
    local cfg, err = loadConfig(entry)
    if not cfg then
        io.writelnError("kmake: " .. err)
        exitCleanup()
        os.exit(1)
    end
    targets[#targets + 1] = cfg
end

backups = {}
for _, cfg in ipairs(targets) do
    local data, reason = readFile(cfg.bundle)
    if data then
        local bak = cfg.bundle .. ".bak"
        local ok, werr = writeFile(bak, data)
        if not ok then
            io.writelnError("kmake: cannot back up " .. cfg.bundle .. ": " .. tostring(werr))
            exitCleanup()
            os.exit(1)
        end
        backups[#backups + 1] = { bundle = cfg.bundle, bak = bak }
    end
end

local function runGc()
    if doGc == true then
        for _ = 1, 10 do
            computer.pullSignal(0)
        end
    end
end

if doGc == true then
    runGc()
else
    io.writeln("Skipping memory GC Trick for this run")
end

local ESC = "\27"

local function cursorUp(n)
    if n > 0 then io.write(ESC .. "[" .. n .. "A\r") end
end

local function cursorDown(n)
    if n > 0 then io.write(ESC .. "[" .. n .. "B\r") end
end

local function rewriteLine(text)
    io.write("\r" .. ESC .. "[K" .. text)
end

local STAGE_SYMBOLS = { "r", "p", "m", "w" }
local NUM_STAGES    = #STAGE_SYMBOLS

progressBarBuffer   = {}

local function progressBar(stage)
    local bar = progressBarBuffer
    for j = 1, NUM_STAGES do
        bar[j] = (j <= stage) and STAGE_SYMBOLS[j] or " "
    end
    return "[" .. table.concat(bar) .. "]"
end

local function printProgressBlock(items)
    for _, item in ipairs(items) do
        io.write("  " .. item.name .. ": " .. progressBar(item.stage) .. "\n")
    end
    io.flush()
end

local function updateProgressLine(items, idx, total)
    local linesUp = total - idx + 1
    cursorUp(linesUp)
    rewriteLine("  " .. items[idx].name .. ": " .. progressBar(items[idx].stage))
    cursorDown(linesUp - 1)
    io.write("\n")
    io.flush()
end

local function escape(s)
    local out = {}
    local n = 0
    local runStart = 1
    local len = #s

    for i = 1, len do
        local b = string.byte(s, i)
        local repl

        if b == 92 then
            repl = "\\\\"
        elseif b == 34 then
            repl = "\\\""
        elseif b == 10 then
            repl = "\\n"
        elseif b == 13 then
            repl = "\\r"
        elseif b == 9 then
            repl = "\\t"
        elseif b < 32 or b >= 127 then
            repl = string.format("\\%03d", b)
        end

        if repl then
            if runStart < i then
                n = n + 1
                out[n] = string.sub(s, runStart, i - 1)
            end
            n = n + 1
            out[n] = repl
            runStart = i + 1
        end
    end

    if runStart <= len then
        n = n + 1
        out[n] = string.sub(s, runStart, len)
    end

    return table.concat(out)
end

local function buildBundle(cfg)
    local out, err = io.open(cfg.bundle, "w")
    if not out then
        exitCleanup(true)
        error("cannot create " .. cfg.bundle .. ": " .. tostring(err), 0)
    end
    out:write("local bundle = {}\n")

    local items = {}
    for i, path in ipairs(cfg.files) do
        items[i] = {
            name = (filesystem.name(path):gsub("%.lua$", "")),
            stage = 0,
        }
    end

    io.write("Building " .. cfg.name .. ":\n")
    printProgressBlock(items)

    for idx, path in ipairs(cfg.files) do
        local name = items[idx].name
        local src, serr = readFile(path)
        if not src then
            out:close()
            exitCleanup(true)
            error("cannot open " .. path .. ": " .. tostring(serr), 0)
        end

        items[idx].stage = 1
        updateProgressLine(items, idx, #items)

        local ast, aerr = parser.parse(src, path)
        parser.clearCaches()
        runGc()
        src = nil

        if not ast then
            out:close()
            exitCleanup(true)
            error("cannot parse " .. name .. ": " .. tostring(aerr), 0)
        end

        items[idx].stage = 2
        updateProgressLine(items, idx, #items)

        if cfg.minify then
            parser.minify(ast)
            parser.clearCaches()
            runGc()
        end

        local result, rerr = parser.toLua(ast)
        parser.clearCaches()
        runGc()
        ast = nil

        if not result then
            out:close()
            exitCleanup(true)
            error("cannot minify " .. name .. ": " .. tostring(rerr), 0)
        end
        items[idx].stage = 3
        updateProgressLine(items, idx, #items)

        out:write("bundle[\"" .. escape(name) .. "\"] = \"" .. escape(result) .. "\"\n")
        result = nil
        items[idx].stage = 4
        updateProgressLine(items, idx, #items)
    end

    out:write("return bundle\n")
    out:close()
    io.write("  wrote " .. cfg.bundle .. " (" .. #cfg.files .. " files)\n")
    io.flush()
    return #cfg.files
end

local function readerPassthrough(reader)
    return {
        read = function(_, ...) return reader:read(...) end,
        readLine = function(_, ...) return reader:readLine(...) end,
        close = function() end,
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
    }
end

local waiterPid = process.activeThread()
local done = false
status = nil

local pid = process.spawn(function()
    io.writeln("KPS Kmake V0.2")
    local startTime = computer.uptime()
    local startClock = os.clock()
    local total = 0
    for _, cfg in ipairs(targets) do
        total = total + buildBundle(cfg)
    end

    io.writeln("kmake: done (" ..
        total ..
        " total)\nfinished in " ..
        tostring(computer.uptime() - startTime) .. " seconds\nused " ..
        tostring(os.clock() - startClock) .. " CPU exec time")
    io.flush()
end, {
    label = "kmake-build",
    onExit = function(success, reason)
        status = { success = success, reason = reason }
        done = true
        process.send(waiterPid, true)
    end,
})

process.create(pid,
    readerPassthrough(process.input()),
    writerPassthrough(process.output()),
    writerPassthrough(process.error()))

process.waitForInput()

local abrupt = true
if status and status.success == true then
    local reason = status.reason
    if reason == nil or reason == 0 then
        abrupt = false
    end
end

-- OOM
if abrupt then
    io.writelnError("kmake: build process 'kmake-build' exited abruptly: " ..
        tostring(status and status.reason or "unknown reason"))
    for _, backup in ipairs(backups) do
        local data, reason = readFile(backup.bak)
        if data then
            local ok, werr = writeFile(backup.bundle, data)
            if not ok then
                io.writelnError("kmake: cannot restore " .. backup.bundle .. ": " .. tostring(werr))
            end
        else
            io.writelnError("kmake: cannot read backup " .. backup.bak .. ": " .. tostring(reason))
        end
    end
    exitCleanup()
    os.exit(1)
end

exitCleanup()
