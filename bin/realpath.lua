-- /bin/realpath.lua
-- So simple
local filesystem = require("filesystem")

for _, a in ipairs(args or {}) do
    if a == "--help" then
        io.writeln("Usage: realpath [--] PATH...")
        io.writeln("Parses a path string such as . or a variable to the real canonical path")
        io.writeln("Follows soft links and symbolic links to their final target")
        os.exit(0)
    end
end

-- Whoops I didnt know realpath supported multiple strings
local stopOptions = false
local targets = {}
for _, arg in ipairs(args) do
    if not stopOptions and arg == "--" then
        stopOptions = true
    else
        table.insert(targets, arg)
    end
end

if #targets == 0 then
    io.writelnError("realpath: missing operand")
    os.exit(1)
end

local failed = false
for _, target in ipairs(targets) do
    local path = console and console.resolvePath and console.currPath and
        console.resolvePath(console.currPath(), console.stripQuotes(target)) or target
    local real, err = filesystem.realPath(path)
    if not real then
        io.writelnError("realpath: " .. target .. ": " .. tostring(err))
        failed = true
    else
        io.write(real .. "\n")
    end
end

if failed then os.exit(1) end