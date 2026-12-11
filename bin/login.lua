-- /bin/login.lua
-- Multi-user time! yay
-- We can just ripoff inittty lol

local process = polaris.process
local io = require("io")
local users = require("users")
local gpu = ...
local loginShell

local tty = polaris.console.openTTY({
    gpu   = gpu,
    owner = process.self() and process.self().pid,
})

local isDebug = false

-- mmmm braille trick
tty:setCursorShape("invert")
tty.disabled.Z = true
tty.disabled.C = true
tty.disabled.D = true

if not isDebug then
    tty:clear()
end

local function launch(path, label, user, uid, args)
    local waiterPid = process.self().pid
    local sessionPid
    local sessionTty
    args = args or {}
    polaris.analytics.addEvent("kshlaunch-" .. uid)

    sessionPid = process.spawn(function()
        local env = polaris.env.current()

        env.home = "/home/" .. user
        env.setenv("USER", user)
        env.setenv("HOME", env.home)
        env.gpu = gpu
        env.ctty = sessionTty
        env.args = args
        dofile(path, table.unpack(args))
    end, {
        cmd = path,
        label = label,
        ppid = waiterPid,
        gid = process.GID.USER,
        uid = uid,

        onExit = function(success, reason)
            if polaris.config["debug"] == true then
                computer.beep(2000)
                computer.beep(2000)
                polaris.log(tostring(success) .. " " .. tostring(reason))
            end

            sessionTty:setCursor(false)
            sessionTty:clear()
            sessionTty:detach(sessionPid)
            sessionTty:close()
            process.destroy(sessionPid)

            if not success then
                polaris.log(reason)
                polaris.panic()
            end

            process.send(waiterPid, true)
        end,
    })

    sessionTty = polaris.console.openTTY({
        gpu   = gpu,
        owner = sessionPid,
    })
    sessionTty:setCursorShape("underline")

    process.create(sessionPid, sessionTty.reader, sessionTty, sessionTty)

    if sessionTty.attach then
        sessionTty:attach(sessionPid)
    end

    -- I forgot to just wait until ksh dies lmao
    process.waitForInput()

    return sessionPid
end

local function loginLoop()
    tty:clear()
    tty:write("KPS v" .. polaris.version.os .. " Login\ntty bound to GPU " .. tostring(gpu) .. "\n")
    if _VERSION == "Lua 5.3" then
        tty:write(
            "Lua 5.3 system detected, reccomend switch to 5.4 if available\nMemory usage will be higher!\n")
    end

    local stdin = process.input()

    while true do
        tty:write("login: ")
        tty:flush()

        local line = stdin:readLine()
        line = line:gsub("[\r\n]", "")

        if line == "" then
            tty:clear()
        elseif line == "?proc" then
            local info = process.self()
            local keys = {}

            for key in pairs(info) do
                keys[#keys + 1] = key
            end

            table.sort(keys)

            for _, key in ipairs(keys) do
                tty:write(tostring(key), ": ", tostring(info[key]), "\n")
            end
        elseif line == "?mem" then
            for _ = 1, 10 do
                computer.pullSignal(0)
            end
            local total = computer.totalMemory()
            local free = computer.freeMemory()
            local used = total - free

            tty:write(string.format("%s free of %s total, %s used\n",
                free, total, used))
        elseif not users.exists(line) then
            tty:write("User '" .. line .. "' does not exist\n")
        else
            --tty:write("Found user " .. line .. "!\n")
            local uid = users.lookup(line)
            --tty:write("Found user id " .. uid)

            tty:clear()
            tty:write("Loading /bin/ksh.lua as UID " .. uid)
            tty:flush()
            tty:clear()
            tty:close()
            process.closeAll(loginShell)

            launch("/bin/ksh.lua", "ksh", line, uid)

            -- I will just assume tty wont change lol
            tty = polaris.console.openTTY({
                gpu   = gpu,
                owner = process.self().pid,
            })

            tty:setCursorShape("invert")
            tty.disabled.Z = true
            tty.disabled.C = true
            tty.disabled.D = true

            process.create(process.self().pid, tty.reader, tty, tty)

            -- Own it
            if tty.attach then
                tty:attach(process.self().pid)
            end

            stdin = process.input()

            -- And the login loop lives again
            tty:clear()
            tty:write("KPS v" .. polaris.version.os .. " Login\ntty bound to GPU " .. tostring(gpu) .. "\n")
        end
    end
end

loginShell = process.spawn(loginLoop, {
    cmd = "/bin/login.lua",
    label = ("logind-" .. tostring(gpu)):sub(1, 10),
    gid = process.GID.USER,
    onExit = function(success, reason)
        if not success then
            local trace = debug.traceback(reason)
            for line in trace:gmatch("[^\r\n]+") do
                polaris.log(line)
            end
        end
        process.destroy(loginShell)
    end,
})

-- stdin isnt used really
process.create(loginShell, tty.reader, tty, tty)

-- Register this thread as the "owner" of the tty
if tty.attach then
    tty:attach(loginShell)
end
