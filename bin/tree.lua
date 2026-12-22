-- /bin/tree.lua
-- Easy work
local fs = require("filesystem")
local getopt = require("ksh.getopt")
local showAll, dirOnly, followLinks, recursive, ascii, fullPath = false, false, false, false, false, false
local maxLevel = math.huge
local opts = "adlRAfL:H"
local longopts = { all = "a", directory = "d", recursive = "R", help = "H" }
for opt, val in getopt(args or {}, opts, longopts) do
    if opt == "a" then
        showAll = true
    elseif opt == "d" then
        dirOnly = true
    elseif opt == "l" then
        followLinks = true
    elseif opt == "R" then
        recursive = true
    elseif opt == "A" then
        ascii = true
    elseif opt == "f" then
        fullPath = true
    elseif opt == "L" then
        maxLevel = tonumber(val) or math.huge
    elseif opt == "H" then
        io.writeln("Usage: tree [-adlRAf] [-L level] [DIRS...]")
        io.writeln("Lists contents of DIRS in a tree-like format")
        io.writeln("  -a, --all        show all entries including hidden files")
        io.writeln("  -d, --directory  list directories only")
        io.writeln("  -l               follow symbolic links")
        io.writeln("  -R, --recursive  descend into subdirectories")
        io.writeln("  -A               use ASCII characters for tree lines")
        io.writeln("  -f               print full path for each entry")
        io.writeln("  -L level         max display depth of the directory tree")
        os.exit(0)
    elseif opt == "?" then
        os.exit(1)
    end
end

local targets = {}
for i = 1, #args do
    if args[i] ~= "--" then targets[#targets + 1] = console.resolvePath(console.currPath(), console.stripQuotes(args[i])) end
end

if #targets == 0 then targets[1] = console.currPath() end

-- Fancy
local B, V, H, T = "├── ", "│   ", "└── ", "    "
if ascii then B, V, H, T = "|-- ", "|   ", "`-- ", "    " end
local function descend(path, prefix, isLast, level)
    local name = fullPath and path or (path:match("([^/]+)$") or path)
    io.write(prefix .. (isLast and H or B) .. name .. "\n")
    if level >= maxLevel or not recursive then return end

    local isDir = fs.isDirectory(path)
    if not isDir then return end

    local newPrefix = prefix .. (isLast and T or V)
    local entries = {}
    for entry in fs.list(path) do
        if showAll or entry:sub(1, 1) ~= "." then
            if not dirOnly or fs.isDirectory(fs.concat(path, entry)) then
                entries[#entries + 1] = entry
            end
        end
    end

    table.sort(entries)
    for i, entry in ipairs(entries) do
        descend(fs.concat(path, entry), newPrefix, i == #entries, level + 1)
    end
end

-- Multi target time
for _, target in ipairs(targets) do
    io.writeln(target)
    local entries = {}
    for entry in fs.list(target) do
        if showAll or entry:sub(1, 1) ~= "." then
            if not dirOnly or fs.isDirectory(fs.concat(target, entry)) then
                entries[#entries + 1] = entry
            end
        end
    end

    table.sort(entries)
    for i, entry in ipairs(entries) do
        descend(fs.concat(target, entry), "", i == #entries, 1)
    end
end
