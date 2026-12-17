-- /bin/unlink.lua
-- Remove a directory entry (file, soft link, or symbolic link)

local args = { ... }
local filesystem = require("filesystem")
local getopt = require("ksh.getopt")

local function usage()
    io.writeln("usage: unlink [-f] TARGET...")
    io.writeln("Unlinks symlinks on a TARGET")
    io.writeln("  -f, --force   ignore missing targets")
    io.writeln("  -h, --help    display this help and exit")
    io.writeln("Do note that unmanaged drive support is based on the FS")
    os.exit(0)
end

local force = false
for opt, val in getopt(args, "fh", { ["force"] = "f", ["help"] = "h" }) do
    if opt == "f" then
        force = true
    elseif opt == "h" then
        usage()
    elseif opt == "?" then
        io.writelnError("unlink: invalid option -- '" .. tostring(val) .. "'")
        os.exit(1)
    end
end

if #args == 0 then
    io.writelnError("unlink: missing operand")
    os.exit(1)
end

local failed = false
for _, raw in ipairs(args) do
    local path = console and console.resolvePath and console.currPath and
        console.resolvePath(console.currPath(), raw) or raw

    local ok, reason = filesystem.remove(path)
    if not ok and not force then
        io.writelnError("unlink: cannot unlink '" .. raw .. "': " .. tostring(reason))
        failed = true
    end
end

if failed then os.exit(1) end
