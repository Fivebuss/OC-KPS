-- /sys/kernel/syscall.lua
-- Polaris syscalls
local computer = require("computer")
local event = require("event")

local w, h = polaris.gpu.getResolution()

local y = 1
--local w, h = 0, 0

local function status(msg)
    msg = tostring(msg)

    polaris.gpu.set(1, y, msg)

    if y == h then
        polaris.gpu.copy(1, 2, w, h - 1, 0, -1)
        polaris.gpu.fill(1, h, w, 1, " ")
    else
        y = y + 1
    end
end

local function prepareHalt(signal, keepUid)
    -- Hey guys, prepare to die
    status("prepareHalt()")
    status("Terminating services")
    event.push(tostring(signal))
    polaris.services.halt()

    local selfUid = polaris.scheduler.activeThread()
    local kernelUid = polaris.scheduler.kernelProcess
    local keep = keepUid or selfUid

    -- Send out INT
    status("Terminating processes")
    local scheduler = polaris.scheduler
    for _, info in ipairs(scheduler.list()) do
        local uid = info.cid
        if uid ~= kernelUid and uid ~= keep then
            scheduler.signal(uid, scheduler.SIG.INT)
        end
    end

    -- Il be nice, you can have some time to shutdown
    local deadline = computer.uptime() + 2
    if computer.uptime() < deadline and scheduler.threadCount() > 2 then
        status("Scheduler has withstanding threads!")

        while computer.uptime() < deadline and scheduler.threadCount() > 2 do
            polaris.scheduler.yield()
        end
    end
    status("Sending SIGKILL to all processes")
    -- Not all the time though
    scheduler.killAll(keep)
    scheduler.cleanup(event)
    status("Scheduler handler termination")
    computer.pullSignal(0)
    scheduler.deinit(event, scheduler.handler)
    event.pushSignal("Halt")
    status("<--System shutdown-->")
end

local function call(syscall, ...)
    local scheduler = polaris.scheduler
    local kernelUid = scheduler.kernelProcess

    if not kernelUid then
        error("System failure: kernel process not running: " .. tostring(syscall))
    end

    local callerUid = scheduler.activeThread()

    if not callerUid then
        error(
            "syscall.call must be used from inside a scheduler controlled coroutine " ..
            "(no caller uid)"
        )
    end

    -- Calls made by the kernel itself dont care about ipc
    if callerUid == kernelUid then
        local handler = polaris.syscalls[syscall]

        if not handler then
            error("Unknown syscall: " .. tostring(syscall))
        end

        return handler(nil, ...)
    end

    local args = table.pack(...)

    scheduler.sendData(kernelUid, {
        caller = callerUid,
        syscall = syscall,
        args = args,
        n = args.n,
    })

    local reply = scheduler.waitForInput()

    -- This cant be good
    if reply == "INT" or reply == "HUP" or reply == "PIPE" then
        scheduler.sendData(kernelUid, {
            caller = callerUid,
            syscall = "unwatch",
            args = table.pack(args[1]),
            n = 1,
        })
        return nil, "interrupted"
    end

    if not reply or type(reply) ~= "table" then
        error(
            "Syscall: " .. tostring(syscall) ..
            " failed: no reply from kernel UID " .. tostring(kernelUid),
            2
        )
    end

    if not reply.ok then
        error(reply.err, 0)
    end

    return table.unpack(reply.vals, 1, reply.n)
end

-- Syscalls themselves
polaris.syscalls.shutdown = function(ctx)
    prepareHalt("shutdown", ctx and ctx.caller)
    computer.shutdown()
end

polaris.syscalls.reboot = function(ctx)
    prepareHalt("shutdown", ctx and ctx.caller)
    computer.shutdown(1)
end

-- Runs a file in a managed _ENV
polaris.syscalls.execute = function(ctx, path, env)
    local caller = ctx and ctx.caller

    if env == nil then
        if not caller then
            error("execute: no env provided", 0)
        end
        env = polaris.env.forProcess(caller)
    end

    local filesystem = require("filesystem")
    local file, reason = filesystem.open(path, "r")
    if not file then
        return nil, reason or ("cannot open " .. tostring(path))
    end

    local buffer = {}
    while true do
        local chunk = file:read(math.maxinteger or math.huge)
        if not chunk then break end
        buffer[#buffer + 1] = chunk
    end
    file:close()

    local fn, err = env.load(table.concat(buffer), "=" .. path, "bt")
    if not fn then
        return nil, err
    end

    return fn()
end

-- Fancy
polaris.syscalls.service = function(_, action, name)
    if action ~= "start" and action ~= "stop" and action ~= "restart" then
        error("service: unknown action '" .. tostring(action) .. "'", 0)
    end
    return polaris.services[action](name)
end

polaris.syscalls.watch = function(ctx, path)
    local caller = ctx and ctx.caller
    if not caller then return nil, "no caller" end
    if type(path) ~= "string" then return nil, "bad path" end
    polaris.io.watch(path, caller)
end

polaris.syscalls.unwatch = function(ctx, path)
    local caller = ctx and ctx.caller
    if not caller then return end

    if type(path) == "string" then
        polaris.io.unwatch(path, caller)
    end
end

return call
