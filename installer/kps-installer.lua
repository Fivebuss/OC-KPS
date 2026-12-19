---@diagnostic disable
-- I finally got around to doing it

local io = require("io")
local component = require("component")
local computer = require("computer")
local fs = require("filesystem")
local term = require("term")

local wait = os.sleep
local stderr = _G.io.stderr
local args = { ... }

local skip = args[1] == "-s"
local bypass = args[1] == "-b"

local iw = function(input)
    io.write(input .. "\n")
end

local function checkICard()
    local ok, result = pcall(component.getPrimary, "internet")
    return ok and result or false
end

local card = checkICard()
if not card then
    stderr:write("Installation failed: This program needs an internet card to run\n")
    os.exit(1)
end

local function ask(prompt)
    iw(prompt)
    local result = io.read()

    if string.lower(result) == "y"
        or string.lower(result) == "yes" then
        return true
    end

    return false
end

-- Finally latest commit
local REPO = "Fivebuss/OC-KPS"
local BRANCH = "main"
local MINIMAL_BRANCH = "installer-things"
local VERSION = "0.6"
local KVERSION = "0.8"
local IVERSION = "0.3"

term.clear()
iw("Welcome to the Kinda-Posix-System Installer")
iw("KPS Version " .. VERSION)
iw("Kernel Version " .. KVERSION)
iw("Installer Version " .. IVERSION)
iw("===========================================")

-- Stolen from openos
local targets = {}
local rootfs = fs.get("/")
local tmpAddress = computer.tmpAddress()
local comps = component.list("filesystem")
local devices = {}

for dev, path in fs.mounts() do
    if comps[dev.address] then
        local known = devices[dev]
        devices[dev] = known and #known < #path and known or path
    end
end

local devfs = fs.get("/dev")
devices[devfs] = nil
devices[rootfs] = nil

for dev, path in pairs(devices) do
    local address = dev.address

    if not dev.isReadOnly() and address ~= tmpAddress and dev.spaceTotal() <= 4194304 then
        table.insert(targets, {
            dev = dev,
            path = path,
            address = address
        })
    end
end

local target

if #targets == 0 then
    iw("Installation failed: No valid installation targets found")
    os.exit(1)
elseif #targets == 1 then
    target = targets[1]
else
    iw("Available install targets:")
    for i, entry in ipairs(targets) do
        iw(i .. ": " .. entry.address .. " (" .. entry.path .. ")")
    end

    iw("Select a target number:")
    local choice = tonumber(io.read())

    if choice and targets[choice] then
        target = targets[choice]
    else
        iw("Invalid selection")
        os.exit(1)
    end
end

iw("Selected install target: " .. target.address)
iw("Mount path: " .. target.path)
iw("Installer: Stage 1 checks")

local isMinimal = ask("Minimal install? [Y/N]")

local branch
if isMinimal then
    iw("Minimal install selected")
    branch = MINIMAL_BRANCH
else
    iw("Full install selected")
    iw("You will need to setup networking yourself")
    branch = BRANCH
end

local blacklist = {
    ["/LICENSE"]                     = true,
    ["/LICENSEINFO.md"]              = true,
    ["/README.md"]                   = true,
    ["/.luarc.json"]                 = true,
    ["/.gitignore"]                  = true,
    ["/installer/kps-installer.lua"] = true,
}

if not skip and not bypass then
    -- Fancy
    iw("Checking hardware...")

    local codeMessages = {
        ["1"]  = "Unsupported CPU Architecture (Switch to Lua 5.4 or 5.3)",
        ["2w"] = "Tier 2 CPU will be slow",
        ["2e"] = "Tier 2 CPU Required",
        ["3w"] = "Limited Memory",
        ["3e"] = "Too little memory (Needs 2xTier 2 minimum)",
        ["4w"] = "# of Screens and # of GPUs do not match",
        ["4e"] = "Tier 2 GPU Required",
        ["5e"] = "Target disk has too little space",
        ["6w"] = "APUs may have limited color and resolution",
    }

    local function resolveCode(code, isError)
        local key = tostring(code) .. (isError and "e" or "w")
        if code == 1 then key = "1" end
        return codeMessages[key] or ("Unknown code: " .. tostring(code))
    end

    local function resolveCodes(warnStr, errStr)
        local results = {}

        if errStr ~= "0" then
            for digit in tostring(errStr):gmatch("%d") do
                table.insert(results, "[ERROR " .. digit .. "] " .. resolveCode(tonumber(digit), true))
            end
        end

        if warnStr ~= "0" then
            for digit in tostring(warnStr):gmatch("%d") do
                table.insert(results, "[WARN  " .. digit .. "] " .. resolveCode(tonumber(digit), false))
            end
        end

        return results
    end

    local function checkHardware(target)
        local warnings = {}
        local errors = {}

        local info = component.computer.getDeviceInfo()
        local arch = computer.getArchitecture()
        local clock
        local isAPU = false

        -- "clock" return is cursed on apus
        for addr, item in pairs(info) do
            if type(item) == "table" and item.class == "processor" then
                isAPU = item.description == "APU"
                local rawClock = tostring(item.clock or "")
                clock = tonumber(rawClock:match("^([^+]+)"))
                break
            end
        end

        if isAPU then
            table.insert(warnings, 6)
        end

        if arch ~= "Lua 5.3" and arch ~= "Lua 5.4" then -- Why on lua 5.2?
            table.insert(errors, 1)
        end

        -- Jank way of getting tier
        if clock then
            if clock < 1000 then
                table.insert(errors, 2)
            elseif clock < 1500 then
                table.insert(warnings, 2)
            end
        end

        local mem = computer.totalMemory()
        if mem <= 786431 then
            table.insert(errors, 3)
        elseif mem < 1048576 then
            table.insert(warnings, 3)
        end

        local gpuCount = 0
        local screenCount = 0

        for _ in component.list("screen") do
            screenCount = screenCount + 1
        end

        -- multi-gpu stuff
        for addr, _ in component.list("gpu") do
            gpuCount = gpuCount + 1
            local proxy = component.proxy(addr)
            local depth = proxy.maxDepth(4)
            if depth == nil or depth < 4 then
                if not table.concat(errors):find("4") then
                    table.insert(errors, 4)
                end
            end
        end

        if gpuCount ~= screenCount then
            table.insert(warnings, 4)
        end

        if target then
            local proxy = target.dev
            local threshold = isMinimal and 786432 or 2097152
            if proxy and proxy.spaceTotal() < threshold then
                table.insert(errors, 5)
            end
        end

        local warnOut = #warnings > 0 and table.concat(warnings) or "0"
        local errOut  = #errors > 0 and table.concat(errors) or "0"
        local failed  = #errors > 0

        return warnOut, errOut, failed
    end

    local warn, err, failed = checkHardware(target)

    if failed then
        stderr:write("Hardware check had errors:\n")

        for _, message in ipairs(resolveCodes(warn, err)) do
            stderr:write(message .. "\n")
        end
        stderr:write("Installation failed: hardware check failed\nRunning with -b will skip hardware check\n")

        os.exit(1)
    elseif warn ~= "0" then
        iw("Hardware check had warnings:")

        for _, message in ipairs(resolveCodes(warn, err)) do
            iw(message)
        end

        iw("Continue with installation? [Y/N]")
        local answer = io.read()

        if answer ~= "y" and answer ~= "Y"
            and answer ~= "Yes" and answer ~= "yes" then
            stderr:write("Installation failed: aborted\n")
            os.exit(1)
        end
    end
end

if not skip then
    os.execute("mkdir /tmp/installer")
end

-- Wget by itself is ass
local function wget(url, path, quiet)
    local c = component.internet
    local h, e = c.request(url)

    if not h then
        return nil, e
    end

    -- Connection timeout: 15 seconds
    local start = computer.uptime()

    while true do
        local ok, reason = h.finishConnect()

        if ok then break end

        if reason then
            h.close()
            return nil, reason
        end

        if computer.uptime() - start > 15 then
            h.close()
            return nil, "Connection timed out"
        end

        wait(0.05)
    end

    local s = h.response()

    if not s or s < 200 or s >= 300 then
        h.close()
        return nil, "HTTP error: " .. tostring(s)
    end

    local f, err = io.open(path, "wb")

    if not f then
        h.close()
        return nil, err or "File error"
    end

    if not quiet then io.write("[") end
    start = computer.uptime()

    while true do
        local d, reason = h.read(8192)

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
            if not quiet then io.write(":") end
            start = computer.uptime()
        else
            if computer.uptime() - start > 30 then
                h.close()
                f:close()
                return nil, "Read timed out"
            end

            wait(0.05)
        end
    end

    h.close()
    f:close()

    if not quiet then io.write("]\n") end
    return true
end

-- Current commit
local function resolveBranchCommit(branch)
    local url = "https://api.github.com/repos/" .. REPO .. "/git/refs/heads/" .. branch
    local path = "/tmp/installer/ref.json"

    local ok, err = wget(url, path, true)
    if not ok then
        return nil, err
    end

    local f, ferr = io.open(path, "r")
    if not f then
        return nil, ferr or "File error"
    end

    local raw = f:read("*a")
    f:close()

    local sha = raw:match('"sha"%s*:%s*"(.-)"')
    if not sha then
        return nil, "could not parse commit from response"
    end

    return sha
end

if bypass then
    iw("Skipping hardware check")
end

local proxy = target.dev
if proxy.spaceUsed() > 512 then
    if not ask("Warning: " .. target.path .. " is not empty. Proceed?") then
        stderr:write("Installation failed: aborted\n")
        os.exit(1)
    end
end

-- I finally download it...

local function parseManifestNames(raw)
    local names = {}
    local total = 0

    local tree = raw:match('"tree"%s*:%s*%[(.*)%]')
    if not tree then
        return nil, "invalid GitHub tree response"
    end

    for obj in tree:gmatch("{(.-)}") do
        local path = obj:match('"path"%s*:%s*"(.-)"')
        local typ = obj:match('"type"%s*:%s*"(.-)"')
        local size = obj:match('"size"%s*:%s*(%d+)')

        if path and typ == "blob" then
            names[#names + 1] = "/" .. path

            if size then
                total = total + tonumber(size)
            end
        end
    end

    return names, total
end

local function mkdirs(path)
    local dir = path:match("^(.*)/[^/]+$")
    if not dir or dir == "" then return end
    if not fs.exists(dir) then
        fs.makeDirectory(dir)
    end
end

-- This thing actually downloads, imagine that
local function downloadOS(targetPath, blacklist, commit)
    -- Jsdelivr, you failed me
    local CDN = "https://raw.githubusercontent.com/" .. REPO .. "/" .. commit
    local FLAT = "https://api.github.com/repos/" .. REPO .. "/git/trees/" .. commit .. "?recursive=1"
    local MANIFEST = "/tmp/installer/manifest.json"

    iw("Downloading OS tree...")
    local ok, err = wget(FLAT, MANIFEST)
    if not ok then
        stderr:write("Installation failed: could not fetch manifest: " .. tostring(err) .. "\n")
        os.exit(1)
    end

    local mf = io.open(MANIFEST, "r")
    if not mf then
        stderr:write("Installation failed: cannot open manifest\n")
        os.exit(1)
    end
    local raw = mf:read("*a")
    mf:close()

    local names, repoSize = parseManifestNames(raw)

    if not names then
        stderr:write("Installation failed: " .. tostring(repoSize) .. "\n")
        os.exit(1)
    end

    if raw:find('"truncated"%s*:%s*true') then
        stderr:write("Installation failed: GitHub returned a truncated tree\n")
        os.exit(1)
    end

    iw("Manifest: " .. #names .. " files found")
    iw("Estimated disk usage: " .. repoSize .. " bytes")

    local skipped = 0
    local done    = 0
    local failed  = 0
    local total   = #names

    -- The actual thing. I dont know what happens if it interrupts mid-download tbh
    for index, name in ipairs(names) do
        local skip_file = blacklist[name]
        local counter = " (" .. index .. "/" .. total .. ")"

        if skip_file then
            skipped = skipped + 1
        else
            local rel  = name:sub(2)
            local dest = targetPath .. "/" .. rel
            local url  = CDN .. "/" .. rel

            io.write(">" .. counter .. " get  " .. name .. " ")
            mkdirs(dest)

            local ok2, err2 = wget(url, dest)
            if ok2 then
                done = done + 1
            else
                io.write("  WARN: " .. tostring(err2) .. "\n")
                failed = failed + 1
            end
        end
    end

    iw("Download complete: " .. done .. " files, " .. skipped .. " skipped, " .. failed .. " failed")
end

iw("Fetching version for '" .. branch .. "'...")
local commit, resolveErr = resolveBranchCommit(branch)

if not commit then
    stderr:write("Installation failed: could not resolve latest commit: " .. tostring(resolveErr) .. "\n")
    os.exit(1)
end

iw("Latest commit: " .. commit)

iw("Ready to install KPS!")
iw("CTRL+ALT+C to abort\nInstalling in")

for i = 1, 5 do
    io.write(6 - i .. "...")
    wait(1)
end

term.clear()
iw("Installer: Stage 2 Install OS")
iw("isMinimal: " .. tostring(isMinimal) .. "\n")
iw("Installing KPS@" .. commit)
iw("-------------------------------------------------------")

if not skip then downloadOS(target.path, blacklist, commit) end

iw("KPS Has been installed to " .. target.path)
iw("Installer: Stage 3 post-setup")

component.invoke(target.address, "setLabel", "KPS " .. VERSION)

local used = target.dev.spaceUsed()
local total = target.dev.spaceTotal()
local free = total - used

local usedKB = math.floor(used / 1024)
local totalKB = math.floor(total / 1024)
local freeKB = math.floor(free / 1024)

iw("Disk usage:")
iw(string.format("%d KB / %d KB used; %d KB free", usedKB, totalKB, freeKB))


if ask("Edit kernel config? [Y/N]") then
    os.execute("edit " .. target.path .. "/boot/polaris/kconfig.cfg")
end

local reboot
if ask("Boot into KPS now? [Y/N]") then reboot = true end
iw("Thanks for installing KPS! -Fivebuss")

if reboot then
    iw("\n\nConfiguring next boot target...")
    computer.setBootAddress(target.address)
    iw("Bye")
    computer.shutdown(1)
else
    iw("Remember to remove the openOS disk or rebooting may not do anything!")
    iw("Bye")
end