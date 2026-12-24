-- /sys/kernel/modules/scheduler.lua

-- Lsched v2
-- Ported from MShell and then I did some nonsense to it



--[[

Lsched
Cooperative multitasking. KILL (in mineOS where v1 is from) used to be able to kill a while true loop even without yielding
However it apparently doesn't work here so it's just a rather generic scheduler
Hopefully(?) learn how to keep this as it allows for preemptive kill which is VERY nice
But as of now (and probably forever) it is just generic cooperative

--]]

local computer = require("computer")
local event = require("event_internals")
local scheduler = {}
local handlers = {}

local unpack = table.unpack or unpack
local pack = table.pack or pack
local traceback = debug.traceback

scheduler.SIG = {
    INT  = "INT",  -- Ctrl+C, thread can choose to exit or not (attach a handler)
    KILL = "KILL", -- Ctrl+/, forces it to die
    TSTP = "TSTP", -- CTRL Z
    CONT = "CONT", -- Continued
    HUP  = "HUP",  -- Ctrl+D / hangup
    CHLD = "CHLD", -- A child died
    QUIT = "QUIT", -- CTRL+\
    TTIN = "TTIN", -- Tried to read term input (cat probably)
    TTOU = "TTOU", -- Tried to write to terminal when suspended
    PIPE = "PIPE", -- call a plumber

    [1]  = "HUP",
    [2]  = "INT",
    [3]  = "QUIT",
    [9]  = "KILL",
    [13] = "PIPE",
    [17] = "CHLD",
    [18] = "CONT",
    [20] = "TSTP",
    [21] = "TTIN",
    [22] = "TTOU",
}

scheduler.defaults = {}

local SIGSET = {}
for _, v in pairs(scheduler.SIG) do
    SIGSET[v] = true
end

scheduler.sig = {}

local threads = {}
local threadCount = 0
local activeCid = nil
local nextCid = 0

-- Lets order stuff together
local order = {}
local orderCount = 0
local orderHoles = 0

-- Recycle pool for thread records
local pool = {}
local poolCount = 0
local MAX_POOL = polaris.config["scheduler_max_thread_pool"] or 64

local coroutine_resume = coroutine.resume
local coroutine_create = coroutine.create
local coroutine_yield = coroutine.yield
local coroutine_status = coroutine.status
local computer_uptime = computer.uptime
local math_max = math.max
local math_huge = math.huge


-- Helpful stuff

-- Maybe this isnt slow
local function compactOrder()
    local w = 1
    for i = 1, orderCount do
        local cid = order[i]
        order[i] = nil
        if cid and threads[cid] then
            order[w] = cid
            w = w + 1
        end
    end
    orderCount = w - 1
    orderHoles = 0
end

-- Tell a thread's parent that its child died, so morbid
local function notifyChildExit(parent, childCid, ok, val)
    if parent and parent ~= childCid and threads[parent] then
        scheduler.signal(parent, scheduler.SIG.CHLD, childCid, ok, val)
    end
end

-- Goodbye thread
local function reap(cid, t)
    local parent = t.parent

    threads[cid] = nil
    threadCount = threadCount - 1
    orderHoles = orderHoles + 1

    if cid ~= activeCid and poolCount < MAX_POOL then
        t.co = nil
        t.wakeAt = nil
        t.waiting = nil
        t.hasResume = nil
        t.resumeVal = nil
        t.inputQueue = nil
        t.inputHead = nil
        t.inputCount = nil
        t.onExit = nil
        t.cancelled = nil
        t.exiting = nil
        t.exitCode = nil
        t.pendingSignal = nil
        t.signalArgs = nil
        t.lastSignal = nil
        t.lastSignalArgs = nil
        t.condemned = nil
        t.handlers = nil
        t.parent = nil
        t.label = nil
        t.spawnedAt = nil
        t.stopped = nil
        t.sleepRemaining = nil

        t.eventFilter = nil
        t.eventDeadline = nil
        t.resumeArgs = nil
        poolCount = poolCount + 1
        pool[poolCount] = t
    end

    if orderHoles > 16 and orderHoles * 2 > orderCount then
        compactOrder()
    end

    return parent
end

-- This saves a whopping 0.05s crazy right
local function inputPush(t, v)
    local q = t.inputQueue
    if not q then
        q = {}
        t.inputQueue = q
        t.inputHead = 1
        t.inputCount = 0
    end
    q[t.inputHead + t.inputCount] = v
    t.inputCount = t.inputCount + 1
end

local function inputShift(t)
    local q = t.inputQueue
    if not q then return nil end
    local h = t.inputHead
    local n = t.inputCount - 1
    local v = q[h]
    q[h] = nil
    if n == 0 then
        -- reuse stuff? please
        t.inputHead = 1
        t.inputCount = 0
    else
        t.inputHead = h + 1
        t.inputCount = n
    end
    return v
end

local function inputHas(t)
    return t.inputQueue ~= nil and t.inputCount > 0
end


-- Fancy
function scheduler.sleep(seconds)
    checkArg(1, seconds, "number")
    seconds = math_max(0, seconds)
    return coroutine_yield("sleep", seconds)
end

function scheduler.waitForInput()
    return coroutine_yield("readInput")
end

-- Event fix
function scheduler.waitForEvent(timeout, filter)
    checkArg(1, timeout, "number", "nil")
    checkArg(2, filter, "function", "nil")

    return coroutine_yield("event", timeout, filter)
end

-- Oh look, im yielding a singular tick. Who wouldve thought.
function scheduler.yield()
    return coroutine_yield("sleep", 0)
end

-- I hope so
function scheduler.isSignal(v)
    if type(v) == "number" then v = scheduler.SIG[v] or v end
    return type(v) == "string" and SIGSET[v] or false
end

-- Walkie talkie
function scheduler.sendData(cid, value)
    local t = threads[cid]
    if not t then
        return false
    end

    if t.pendingSignal == scheduler.SIG.INT or t.pendingSignal == scheduler.SIG.HUP or t.pendingSignal == scheduler.SIG.PIPE then
        return false
    end

    -- I need this bad
    inputPush(t, value)

    if t.waiting and not t.eventFilter then
        t.waiting = false
        t.hasResume = true
        t.resumeVal = inputShift(t)
        t.wakeAt = nil
    end
    return true
end

-- yeah this runs something in the targets namespace
local function runHandle(t, cid, sig, ...)
    local h = t.handlers and t.handlers[sig]
    if not h then return false end

    local prev = activeCid
    activeCid = cid
    local ok, err = pcall(h, cid, sig, ...)
    activeCid = prev

    if not ok and polaris.log then
        polaris.log("Scheduler: signal handle error (" .. sig .. ") | " .. tostring(err))
    end

    return true
end

-- "proper" Signals
-- CHLD: signal(parent, CHLD, childCid, ok, result)
function scheduler.signal(cid, sig, ...)
    if type(sig) == "number" then sig = scheduler.SIG[sig] or sig end
    if not SIGSET[sig] then return false end

    local t = threads[cid]
    if not t then return false end

    if sig == scheduler.SIG.KILL then
        runHandle(t, cid, sig, ...)
        return scheduler.kill(cid)
    end

    local handled

    if sig == scheduler.SIG.TSTP then
        if runHandle(t, cid, sig, ...) then
            -- skip TSTP if handled
            return true
        end
        return scheduler.stop(cid)
    end

    if sig == scheduler.SIG.CONT and scheduler.cont(cid) then
        -- cont()
        return true
    end

    -- Handle inside is before out
    handled = runHandle(t, cid, sig, ...)

    if sig == scheduler.SIG.QUIT then
        if handled then return true end
        local default = scheduler.defaults[sig]
        if default then return default(cid, sig, ...) end
        return scheduler.kill(cid)
    end

    if not handled then
        local default = scheduler.defaults[sig]
        if default then return default(cid, sig, ...) end
    end

    -- Thread sees all this
    t.pendingSignal = sig
    t.signalArgs = { ... }

    if not handled and (sig == scheduler.SIG.INT or sig == scheduler.SIG.HUP or sig == scheduler.SIG.PIPE) then
        -- Im so kind, I give it one more resume to deal with cleanup by default
        t.cancelled = true
        t.condemned = true
        -- This is horrifcly jank but I dont have better ideas
        if t.stopped then
            return scheduler.kill(cid)
        end
    end
    -- CHLD does nothing

    -- Hey, wakeup! and prioritize event signals
    if t.wakeAt ~= nil then
        t.wakeAt = 0
    end
    if t.waiting then
        t.waiting = false

        if t.eventFilter then
            t.eventFilter = nil
            t.eventDeadline = nil
        end
    end
    t.hasResume = false
    t.resumeVal = nil
    t.resumeArgs = nil

    if sig == scheduler.SIG.INT or sig == scheduler.SIG.HUP or sig == scheduler.SIG.PIPE then
        t.inputQueue = nil
        t.inputHead = nil
        t.inputCount = nil
    end
    return true
end

function scheduler.signalAll(sig)
    local uids = {}
    for cid in pairs(threads) do uids[#uids + 1] = cid end
    for i = 1, #uids do scheduler.signal(uids[i], sig) end
end

-- Just registers a handle from the inside
function scheduler.setHandler(cid, sig, fn)
    if type(sig) == "number" then sig = scheduler.SIG[sig] or sig end
    local t = threads[cid]
    if not t then return false end
    local parentKill = sig == scheduler.SIG.KILL and activeCid ~= nil and t.parent == activeCid
    if (sig == scheduler.SIG.KILL and not parentKill) or not SIGSET[sig] then return false end
    checkArg(3, fn, "function", "nil")

    t.handlers = t.handlers or {}
    t.handlers[sig] = fn
    return true
end

function scheduler.getHandler(cid, sig)
    if type(sig) == "number" then sig = scheduler.SIG[sig] or sig end
    local t = threads[cid]
    return t and t.handlers and t.handlers[sig] or nil
end

function scheduler.clearHandler(cid, sig)
    return scheduler.setHandler(cid, sig, nil)
end

-- Left on delivered, tragic
function scheduler.pendingSignal(cid)
    local t = threads[cid or activeCid]
    return t and t.pendingSignal or nil
end

-- Hey, what happened?
function scheduler.lastSignal(cid)
    local t = threads[cid or activeCid]
    if not t then return nil end
    local args = t.lastSignalArgs
    if args then
        return t.lastSignal, unpack(args, 1, args.n or #args)
    end
    return t.lastSignal
end

function scheduler.traceback(cid)
    local t = threads[cid or activeCid]
    if not t then return nil end

    local native = debug.traceback(t.co)
    local extra = {}
    local level = 0

    while true do
        local info = debug.getinfo(t.co, level, "nS")

        if not info then break end

        -- aaaaaaaaa why debug restricted OC :(
        if info.what == "Lua" then
            local source = info.short_src or "?"
            local defined = info.linedefined or -1

            extra[#extra + 1] = string.format(
                "[%d] %s (%s, defined: %d)",
                level,
                source,
                info.name or "unknown",
                defined
            )
        end

        level = level + 1
    end

    if #extra == 0 then
        return native
    end

    return native .. "\n\n"
        .. table.concat(extra, "\n")
end

-- onExit is a bit jank I think
function scheduler.spawn(fn, onExit, label, handlers)
    checkArg(1, fn, "function")
    checkArg(2, onExit, "function", "nil")
    checkArg(3, label, "string", "nil")
    checkArg(4, handlers, "table", "nil")

    nextCid = nextCid + 1
    local cid = nextCid

    -- Reuse a dead record if we have one
    local t
    if poolCount > 0 then
        t = pool[poolCount]
        pool[poolCount] = nil
        poolCount = poolCount - 1
    else
        t = {}
    end

    threads[cid] = t

    t.co = coroutine_create(fn)
    t.wakeAt = nil
    t.waiting = false
    t.hasResume = false
    t.resumeVal = nil
    -- Fix events
    t.eventFilter = nil
    t.eventDeadline = nil
    t.resumeArgs = nil
    t.inputQueue = nil
    t.inputHead = nil
    t.inputCount = nil
    t.onExit = onExit
    t.cancelled = false
    t.exiting = false
    t.exitCode = nil
    t.pendingSignal = nil
    t.signalArgs = nil
    t.lastSignal = nil
    t.lastSignalArgs = nil
    t.condemned = false
    t.handlers = nil
    t.parent = activeCid

    if handlers then
        for k, fn in pairs(handlers) do
            scheduler.setHandler(cid, k, fn)
        end
    end
    t.label = label or "?"
    t.spawnedAt = computer_uptime()
    t.stopped = nil
    t.sleepRemaining = nil

    -- order time
    orderCount = orderCount + 1
    order[orderCount] = cid

    threadCount = threadCount + 1

    return cid
end

function scheduler.isBusy()
    return threadCount > 0
end

function scheduler.threadCount()
    return threadCount
end

-- Copy of active coroutines
function scheduler.list()
    local out = {}
    local now = computer_uptime()
    for cid, t in pairs(threads) do
        local entry = {
            cid = cid,
            label = t.label or "?",
            status = coroutine_status(t.co), -- "suspended", "running", "normal", "dead"
            waiting = t.waiting or false,    -- blocked in waitForInput
            sleeping = t.wakeAt ~= nil,      -- blocked in scheduler.sleep()
            cancelled = t.cancelled or false,
            stopped = t.stopped or false,
            spawnedAt = t.spawnedAt or 0,
            age = now - (t.spawnedAt or now),
        }
        out[#out + 1] = entry
    end
    return out
end

-- Look up info by a id
function scheduler.info(cid)
    local t = threads[cid]
    if not t then return nil end
    local now = computer_uptime()
    return {
        cid = cid,
        label = t.label or "?",
        status = coroutine_status(t.co),
        waiting = t.waiting or false,
        sleeping = t.wakeAt ~= nil,
        cancelled = t.cancelled or false,
        stopped = t.stopped or false,
        spawnedAt = t.spawnedAt or 0,
        age = now - (t.spawnedAt or now),
    }
end

-- CTRL Z
function scheduler.stop(cid)
    local t = threads[cid]
    if not t or t.stopped then return false end

    if runHandle(t, cid, scheduler.SIG.TSTP) then
        return false
    end

    t.stopped = true
    t.pendingSignal = scheduler.SIG.TSTP

    if t.wakeAt ~= nil then
        t.sleepRemaining = math_max(0, t.wakeAt - computer_uptime())
        t.wakeAt = nil
    end
    return true
end

-- Continue normally
function scheduler.cont(cid)
    local t = threads[cid]
    if not t or not t.stopped then return false end

    -- I run the function before the coroutine resumes, maybe this will be optional sometime later?
    runHandle(t, cid, scheduler.SIG.CONT)

    t.stopped = false
    t.pendingSignal = nil
    t.signalArgs = nil

    -- Fine il get to it. Wake up!
    if t.waiting then
        t.waiting = false
        t.eventFilter = nil
        t.eventDeadline = nil
        t.resumeArgs = nil
        t.hasResume = true
        t.resumeVal = nil
    end

    if t.sleepRemaining ~= nil then
        t.wakeAt = computer_uptime() + t.sleepRemaining
        t.sleepRemaining = nil
    end
    return true
end

function scheduler.isStopped(cid)
    local t = threads[cid or activeCid]
    return t ~= nil and t.stopped or false
end

-- Makes a coroutine die
function scheduler.kill(cid)
    local t = threads[cid]
    if not t then
        return false
    end

    local onExit = t.onExit
    local parent = reap(cid, t)

    -- Cant exactly do this
    if onExit then
        onExit(false, "killed")
    end

    notifyChildExit(parent, cid, false, "killed")

    return true
end

-- Tells a coroutine to die. This time for real
function scheduler.cancel(cid)
    local t = threads[cid]
    if not t or t.cancelled then
        return false
    end

    t.cancelled = true
    t.condemned = true

    -- Wake up!
    if t.wakeAt ~= nil then
        t.wakeAt = 0
    end

    -- Unblock input
    if t.waiting then
        t.waiting = false

        t.eventFilter = nil
        t.eventDeadline = nil
        t.resumeArgs = nil

        t.hasResume = true
        t.resumeVal = nil
    end

    return true
end

-- Exit codes
function scheduler.exit(code)
    checkArg(1, code, "number", "nil")
    if code == nil or code < 0 or code > 255 then
        code = 0
    end

    local cid = activeCid
    local t = threads[cid]

    if not t or t.exiting then
        return false
    end

    t.exiting = true
    t.exitCode = code

    return coroutine_yield("exit", code) -- probably important we actually exit lmao
end

-- Check cancellation flag for any cid
function scheduler.isCancelled(cid)
    local t = threads[cid or activeCid]
    return t ~= nil and t.cancelled or false
end

-- Tells all coroutines to go die
function scheduler.cancelAll()
    for cid in pairs(threads) do
        scheduler.cancel(cid)
    end
end

-- Kills all coroutines
function scheduler.killAll(exceptCid)
    local uids = {}

    for cid in pairs(threads) do
        if cid ~= exceptCid then
            uids[#uids + 1] = cid
        end
    end

    for i = 1, #uids do
        scheduler.kill(uids[i])
    end

    -- I gotta word this better
    if exceptCid and threads[exceptCid] then
        reap(exceptCid, threads[exceptCid])
    end
end

-- Returns the CID of the active thread
function scheduler.activeThread()
    return activeCid or nil
end

-- Cleans up all handlers
function scheduler.cleanup(event)
    for id, _ in pairs(handlers) do
        event.cancel(id)
    end
    handlers = {}
end

-- Kills off a handler
function scheduler.deinit(event, handlerId)
    if handlerId and handlers[handlerId] then
        event.cancel(handlerId)
        handlers[handlerId] = nil
    end
end

-- This bigass function handles event pulling
local function wakeEventWaiters(...)
    local args = pack(...)

    for _, t in pairs(threads) do
        if t.waiting and t.eventFilter then
            local ok, matched = pcall(
                t.eventFilter,
                unpack(args, 1, args.n)
            )

            if ok and matched then
                t.waiting = false
                t.eventFilter = nil
                t.eventDeadline = nil

                t.hasResume = true
                t.resumeVal = nil
                t.resumeArgs = args

                t.wakeAt = nil
            end
        end
    end
end

-- Tick
local function tick(...)
    if threadCount == 0 then return end

    local thr = threads
    local now = computer_uptime()
    local oc = orderCount

    -- Oh boy
    if select("#", ...) > 0 then -- never used select before
        wakeEventWaiters(...)
    end

    for _, t in pairs(thr) do
        if
            t.waiting
            and t.eventFilter
            and t.eventDeadline
            and now >= t.eventDeadline
        then
            t.waiting = false
            t.eventFilter = nil
            t.eventDeadline = nil

            t.hasResume = true
            t.resumeVal = nil
            t.resumeArgs = nil
        end
    end


    local i = 1
    while i <= oc do
        local cid = order[i]
        local t = cid and thr[cid]
        if t and not t.waiting and not t.stopped then
            local ready = (t.wakeAt == nil) or (now >= t.wakeAt)
            if ready then
                activeCid = cid

                local ok, a, b, c
                local sig = t.pendingSignal
                if sig ~= nil then
                    -- Signal has priority over input
                    t.pendingSignal = nil
                    t.lastSignal = sig
                    t.lastSignalArgs = t.signalArgs
                    t.signalArgs = nil
                    ok, a, b, c = coroutine_resume(t.co, sig)
                elseif t.hasResume then
                    local args = t.resumeArgs
                    local v = t.resumeVal

                    t.hasResume = false
                    t.resumeVal = nil
                    t.resumeArgs = nil

                    if args then
                        ok, a, b, c = coroutine_resume(
                            t.co,
                            unpack(args, 1, args.n)
                        )
                    else
                        ok, a, b, c = coroutine_resume(t.co, v)
                    end
                elseif t.wakeAt ~= nil then
                    ok, a, b, c = coroutine_resume(t.co)
                else
                    ok, a, b, c = coroutine_resume(t.co, ...)
                end

                activeCid = nil

                -- thread might have been killed by itself or another thread
                -- mid-resume
                if thr[cid] ~= t then
                    -- gone already, nothing more to do
                elseif t.exiting then
                    local onExit = t.onExit
                    local exitCode = t.exitCode
                    local parent = reap(cid, t)
                    if onExit then
                        onExit(true, exitCode)
                    end
                    notifyChildExit(parent, cid, true, exitCode)
                elseif not ok then
                    if polaris.log then polaris.log("Scheduler: tick failure: coroutine error! | " .. tostring(a)) end
                    local onExit = t.onExit
                    local parent = reap(cid, t)
                    if onExit then onExit(false, a) end
                    notifyChildExit(parent, cid, false, a)
                elseif coroutine_status(t.co) == "dead" then
                    local onExit = t.onExit
                    local parent = reap(cid, t)
                    if a == "cancelled" then
                        if onExit then onExit(true, "cancelled") end
                        notifyChildExit(parent, cid, true, "cancelled")
                    else
                        if onExit then onExit(true, a, b, c) end
                        notifyChildExit(parent, cid, true, a)
                    end
                else
                    local reason = a

                    if t.condemned then
                        -- Lol its cancelled
                        local onExit = t.onExit
                        local parent = reap(cid, t)
                        if onExit then
                            onExit(true, "cancelled")
                        end
                        notifyChildExit(parent, cid, true, "cancelled")
                    elseif reason == "cancelled" then
                        -- Fix old stuff?
                        local onExit = t.onExit
                        local parent = reap(cid, t)
                        if onExit then
                            onExit(true, "cancelled")
                        end
                        notifyChildExit(parent, cid, true, "cancelled")
                    elseif reason == "sleep" and type(b) == "number" then
                        t.wakeAt = now + b
                        t.waiting = false
                    elseif reason == "readInput" then
                        if inputHas(t) then
                            t.hasResume = true
                            t.resumeVal = inputShift(t)
                            t.waiting = false
                            t.wakeAt = nil
                        elseif t.hasResume then
                            -- Fix tick, this broke backgrounding
                            t.waiting = false
                            t.wakeAt = nil
                        else
                            t.wakeAt = nil
                            t.waiting = true
                        end
                    elseif reason == "event" then
                        t.eventFilter = c
                        t.eventDeadline =
                            b and (now + math_max(0, b)) or math_huge

                        t.wakeAt = nil
                        t.waiting = true
                    else
                        t.wakeAt = nil
                        t.waiting = false
                    end
                end
            end
        end
        i = i + 1
    end
end

-- Starts it up
function scheduler.init(event, tickInterval)
    checkArg(1, event, "table")
    checkArg(2, tickInterval, "number", "nil")

    local interval = tickInterval or 0.1
    local handlerId = event.register(nil, function(...)
        tick(...)
    end, interval, math_huge)

    -- Allowing multiple (in theory)
    handlers[handlerId] = interval

    return handlerId
end

return scheduler
