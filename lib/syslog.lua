-- /lib/syslog.lua
-- syslog("function or name", level, "message", timestamp)
local process = polaris.process

local syslog = {}
syslog.emergency = 0
syslog.alert = 1
syslog.critical = 2
syslog.error = 3
syslog.warning = 4
syslog.notice = 5
syslog.info = 6
syslog.debug = 7

setmetatable(syslog, {
    __call = function(_, func, level, message, timestamp)
        local thread = process.get(process.activeThread())
        local cmd = thread and thread.cmd or "kinit"

        level = level or syslog.info
        timestamp = timestamp or computer.uptime()

        computer.pushSignal("syslog", cmd, func, level, message, timestamp)
    end
})

return syslog
