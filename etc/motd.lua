local computer = require("computer")
local condraw = require("ksh.condraw")
local process = require("process")

local version = getenv("VERSION")

local total = computer.totalMemory() / 1024

local text = string.format(
    "ksh v%s, (%s%s), %.1fK system\nSee '/etc/.kshrc' and remove the 'lua' line to disable this message ",
    version,
    "",
    _VERSION,
    total
)

local motd = condraw.box(text)

io.writeln("\27[97m" .. motd .. "\27[0m")
