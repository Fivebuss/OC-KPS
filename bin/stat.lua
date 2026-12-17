-- /bin/stat.lua
-- Fine il do it

local filesystem = require("filesystem")
local getopt     = require("ksh.getopt")
local udfs       = polaris.udfs

local terse      = false
local fsMode     = false
local followLink = false

local opts       = "tfLH"
local longopts   = {
    ["terse"]       = "t",
    ["file-system"] = "f",
    ["dereference"] = "L", -- aka follow symlinks
    ["help"]        = "H",
}

for opt, val in getopt(args or {}, opts, longopts) do
    if opt == "t" then
        terse = true
    elseif opt == "f" then
        fsMode = true
    elseif opt == "L" then
        followLink = true
    elseif opt == "H" then
        io.writeln("Usage [-t] [-f] [-L] FILE...")
        io.writeln("Displays information about FILE(s)")
        io.writeln("  -t/--terse, displays space seperated and compact information")
        io.writeln("  -f/--file-system, displays filesystem info")
        io.writeln("  -L/--dereference, follows symlinks")
        os.exit(0)
    elseif opt == "?" then
        io.writelnError("stat: invalid option -- '" .. val .. "'")
        os.exit(1)
    end
end

if args[1] == "--" then
    table.remove(args, 1)
end

if #args == 0 then
    io.writelnError("stat: missing operand")
    os.exit(1)
end

local function proxyCall(fs, method)
    if not fs[method] then return nil end
    local ok, result = pcall(fs[method])
    return ok and result or nil
end

local function formatTime(ms)
    if not ms or ms == 0 then return "unknown" end
    -- lastModified is miliseconds I think?
    local s = math.floor(ms / 1000)
    local date = os.date("*t", s)
    if not date then return tostring(s) end
    return string.format("%04d-%02d-%02d %02d:%02d:%02d",
        date.year, date.month, date.day,
        date.hour, date.min, date.sec)
end

-- Unmanaged drive stuff
local function udfsStat(fs, relative, targetStr, st, displayPath)
    if not st then
        local err
        st, err = fs.stat(relative)
        if not st then
            io.writelnError("stat: " .. targetStr .. ": " .. tostring(err))
            return false
        end
    end

    local total = fs.getTotalSpace()
    local used = total - fs.getFreeSpace()
    if terse then
        io.writeln(table.concat({
            targetStr, tostring(fs.address), tostring(st.inode), st.type,
            tostring(st.size), tostring(st.blocks), tostring(st.parent),
            st.uuid, tostring(used), tostring(total),
        }, " "))
    else
        io.writeln("  File: " .. (displayPath or targetStr))
        io.writeln("  UDFS: " .. tostring(fs.address))
        io.writeln("  Type: " .. st.type)
        io.writeln(" Inode: " .. tostring(st.inode))
        io.writeln("  Size: " .. tostring(st.size))
        io.writeln("Blocks: " .. tostring(st.blocks))
        io.writeln("Parent: " .. tostring(st.parent))
        io.writeln(" Flags: " .. tostring(st.flags) ..
            (st.readOnly and " (ro)" or ""))
        io.writeln("  UUID: " .. st.uuid)
        io.writeln("Created: " .. tostring(st.created))
        io.writeln("Modified: " .. tostring(st.modified))
        io.writeln("   Used: " .. tostring(used))
        io.writeln("  Total: " .. tostring(total))
    end
    return true
end

local function fileType(fullPath)
    local isLink, target = filesystem.isLink(fullPath)
    if isLink then
        return "symlink", target
    elseif filesystem.isDirectory(fullPath) then
        return "directory", nil
    else
        return "file", nil
    end
end

local function statFile(targetStr)
    local fullPath = console.resolvePath(console.currPath(), targetStr)
    local isLink, linkTarget, linkKind = filesystem.isLink(fullPath)

    if not isLink and not filesystem.exists(fullPath) then
        io.writelnError("stat: cannot stat '" .. targetStr .. "': No such file or directory")
        return false
    end

    -- -L symlink
    local statPath = fullPath
    if followLink then
        local real, reason = filesystem.realPath(fullPath)
        if not real then
            io.writelnError("stat: cannot follow '" .. targetStr .. "': " .. tostring(reason))
            return false
        end
        statPath = real
        if not filesystem.exists(statPath) then
            io.writelnError("stat: cannot stat '" .. targetStr .. "': Stale symlink")
            return false
        end
    end

    if isLink and not followLink then
        if linkKind == "fs" then
            local fs, relative = udfs and udfs.fromPath and udfs.fromPath(fullPath)
            if fs and fs.lstat then
                local st, err = fs.lstat(relative or "/")
                if not st then
                    io.writelnError("stat: " .. targetStr .. ": " .. tostring(err))
                    return false
                end

                return udfsStat(fs, relative or "/", targetStr, st,
                    targetStr .. " -> " .. tostring(linkTarget))
            end
        end
        -- VFS softlink (in-memory) limited view
        if terse then
            io.writeln(table.concat({
                targetStr, "0", "symlink", "unknown", fullPath, linkTarget or "",
            }, " "))
        else
            io.writeln("  File: " .. targetStr)
            io.writeln("  Link: -> " .. tostring(linkTarget))
            io.writeln("  Type: symlink")
            io.writeln("  Real: " .. fullPath)
        end
        return true
    end

    if udfs and udfs.fromPath then
        local fs, relative = udfs.fromPath(statPath)
        if fs then return udfsStat(fs, relative or "/", targetStr) end
    end

    if fsMode then
        -- FS info
        local proxy, mountPath = filesystem.get(statPath)
        if not proxy then
            io.writelnError("stat: cannot stat filesystem for '" .. targetStr .. "'")
            return false
        end

        local lbl = proxyCall(proxy, "getLabel")
        if not lbl or lbl == "" then lbl = tostring(proxy.address or "?") end
        
        local addr  = tostring(proxy.address or "?")
        local used  = proxyCall(proxy, "spaceUsed") or 0
        local total = proxyCall(proxy, "spaceTotal") or 0
        local free  = total == math.huge and "unlimited" or tostring(total - used)
        if total == math.huge then total = "unlimited" end

        if terse then
            io.writeln(table.concat({
                targetStr,
                lbl,
                addr,
                mountPath,
                tostring(used),
                tostring(total),
                free,
            }, " "))
        else
            io.writeln("  File: " .. targetStr)
            io.writeln("    ID: " .. addr)
            io.writeln(" Label: " .. lbl)
            io.writeln(" Mount: " .. mountPath)
            io.writeln("  Used: " .. tostring(used))
            io.writeln(" Total: " .. tostring(total))
            io.writeln("  Free: " .. free)
        end
    else
        -- file
        local kind, linkTarget = fileType(statPath)
        if not followLink then
            kind, linkTarget = fileType(fullPath)
        end

        local size    = filesystem.size(statPath)
        local mtime   = filesystem.lastModified(statPath)
        local real, _ = filesystem.realPath(statPath)
        real          = real or statPath

        if terse then
            local fields = {
                targetStr,
                tostring(size),
                kind,
                formatTime(mtime),
                real,
            }
            if linkTarget then
                fields[#fields + 1] = linkTarget
            end
            io.writeln(table.concat(fields, " "))
        else
            io.writeln("  File: " .. targetStr)
            if linkTarget then
                io.writeln("  Link: -> " .. linkTarget)
            end
            io.writeln("  Type: " .. kind)
            io.writeln("  Size: " .. tostring(size))
            io.writeln("Modify: " .. formatTime(mtime))
            io.writeln("  Real: " .. real)
        end
    end

    return true
end

local first = true
local anyFailed = false

for _, rawArg in ipairs(args) do
    local targetStr = console.stripQuotes(rawArg)
    if not first then
        io.writeln("")
    end
    first = false
    if not statFile(targetStr) then
        anyFailed = true
    end
end

if anyFailed then
    os.exit(1)
end
