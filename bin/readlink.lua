-- /bin/readlink.lua
-- Print resolved symbolic link targets

local args = { ... }
local filesystem = require("filesystem")
local getopt = require("ksh.getopt")

local function usage()
    io.writeln("usage: readlink [-fn] FILE...")
    io.writeln("  -f, --canonicalize    follow all links recursively")
    io.writeln("  -n, --no-newline      do not output a trailing newline")
    io.writeln("  -h, --help            display this help and exit")
    os.exit(0)
end

local recursive, noNewline = false, false
for opt, val in getopt(args, "fnh", { ["canonicalize"] = "f", ["no-newline"] = "n", ["help"] = "h" }) do
    if opt == "f" then
        recursive = true
    elseif opt == "n" then
        noNewline = true
    elseif opt == "h" then
        usage()
    elseif opt == "?" then
        io.writelnError("readlink: invalid option -- '" .. tostring(val) .. "'")
        os.exit(1)
    end
end

if #args == 0 then
    io.writelnError("readlink: missing operand")
    os.exit(1)
end

local failed = false
for _, raw in ipairs(args) do
    local path = console and console.resolvePath and console.currPath and
        console.resolvePath(console.currPath(), raw) or raw

    local result
    if recursive then
        result = filesystem.realPath(path)
    else
        local isLink, target, kind = filesystem.isLink(path)
        if isLink then
            if kind == "fs" then
                local _, mountPath = filesystem.get(path)
                if mountPath then
                    target = filesystem.concat(mountPath, target)
                end
            end
            result = target
        else
            result = path
        end
    end

    if not result then
        io.writelnError("readlink: " .. raw .. ": cannot resolve link")
        failed = true
    else
        io.write(result)
        if not noNewline then io.write("\n") end
    end
end

if failed then os.exit(1) end
