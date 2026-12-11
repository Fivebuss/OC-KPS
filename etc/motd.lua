local computer = require("computer")
local condraw = require("ksh.condraw")
local process = require("process")

local env = polaris.env.current()
local version = env.getenv("VERSION")
local shellPath = env.getenv("SHELL") or ""
local shellName = shellPath:match("([^/]+)%.lua$") or shellPath:match("([^/]+)$") or "ksh"
local rcPath = "/etc/." .. shellName .. "rc"

local total = computer.totalMemory() / 1024

local text = string.format(
    "%s v%s, (%s%s), %.1fK system\nSee '%s' and remove the 'lua' line to disable this message ",
    shellName,
    version,
    "",
    _VERSION,
    total,
    rcPath
)

local motd = condraw.box(text)

io.writeln("\27[97m" .. motd .. "\27[0m")
