-- /usr/bin/ln.lua
-- Make links between files

local args = { ... }
local filesystem = require("filesystem")
local getopt = require("ksh.getopt")

local function usage()
    io.writeln("usage: ln [-sfS] TARGET LINK_NAME")
    io.writeln("       ln [-sfS] TARGET... DIRECTORY")
    io.writeln("  -f, --force       remove existing destination files")
    io.writeln("  -s, --symbolic    make VFS soft link")
    io.writeln("  -S, --symlink     make symlink (if supported)")
    io.writeln("Hardlinks by default. Symlink and hardlinks are only supported by unmanaged FS")
    os.exit(0)
end

local force, vfsSoft, udfsSymlink = false, false, false
for opt, val in getopt(args, "fsS", {force="f", symbolic="s", symlink="S"}) do
    if opt == "f" then
        force = true
    elseif opt == "s" then
        vfsSoft = true
    elseif opt == "S" then
        udfsSymlink = true
    elseif opt == "?" then
        io.writelnError("ln: invalid option -- '" .. tostring(val) .. "'")
        os.exit(1)
    elseif opt == ":" then
        io.writelnError("ln: option requires an argument -- '" .. tostring(val) .. "'")
        os.exit(1)
    end
end

if vfsSoft and udfsSymlink then
    io.writelnError("ln: cannot combine -s and -S")
    os.exit(1)
end

local remaining = args

if #remaining < 2 then
    io.writelnError("ln: missing file operand")
    usage()
end

local function resolve(p)
    if console and console.resolvePath and console.currPath then
        return console.resolvePath(console.currPath(), p)
    end
    return p
end

local targets = { table.unpack(remaining, 1, #remaining - 1) }
for i, target in ipairs(targets) do
    targets[i] = resolve(target)
end
local dest = resolve(remaining[#remaining])

local function makeLink(target, linkpath)
    if vfsSoft then
        return filesystem.link(target, linkpath)  -- i gotta keep old style
    elseif udfsSymlink then
        return filesystem.symlink(target, linkpath)
    else
        return filesystem.hardlink(target, linkpath)
    end
end

local function doLink(target, linkpath)
    if force then
        filesystem.remove(linkpath)
    end
    local ok, err = makeLink(target, linkpath)
    if not ok then
        io.writelnError("ln: " .. linkpath .. ": " .. tostring(err))
        return false
    end
    return true
end

local success = true
local destIsDir = filesystem.isDirectory(dest)

if #targets > 1 then
    if not destIsDir then
        io.writelnError("ln: target is not a directory")
        os.exit(1)
    end
    for _, target in ipairs(targets) do
        local name = filesystem.name(target)
        local linkpath = filesystem.concat(dest, name)
        if not doLink(target, linkpath) then success = false end
    end
else
    local target = targets[1]
    if destIsDir then
        local name = filesystem.name(target)
        local linkpath = filesystem.concat(dest, name)
        if not doLink(target, linkpath) then success = false end
    else
        if not doLink(target, dest) then success = false end
    end
end

if not success then os.exit(1) end