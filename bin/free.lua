-- /bin/free.lua
local args = { ... }
local total = computer.totalMemory()
local free = computer.freeMemory()

for _, a in ipairs(args) do
    if a == "--help" then
        io.writeln("Usage: free [-b] [-k] [-m] [-h] [-L]")
        io.writeln("Shows memory information, including uncollected")
        io.writeln("  -b shows values in bytes (default)")
        io.writeln("  -k shows values in KiB")
        io.writeln("  -m shows values in MiB")
        io.writeln("  -h Human readable format")
        io.writeln("  -L shows everything on one line")
        io.writeln("The usable section contains the actual maximum free ram regardless of GC!")
        os.exit(0)
    end
end

-- GC trick to get before and after
local usable = free

for _ = 1, 10 do
    usable = math.max(usable, computer.freeMemory())
    computer.pullSignal(0)
end

local used = total - usable
local flag = args[1]

local function fmt(bytes)
    if not flag or flag == "-b" then
        return string.format("%d", bytes)
    elseif flag == "-k" then
        return string.format("%d", math.floor(bytes / 1024))
    elseif flag == "-m" then
        return string.format("%d", math.floor(bytes / 1048576))
    elseif flag == "-h" then
        if bytes >= 1048576 then
            return string.format("%.1fMiB", bytes / 1048576)
        elseif bytes >= 1024 then
            return string.format("%.1fKiB", bytes / 1024)
        else
            return string.format("%dB", bytes)
        end
    elseif flag == "-L" then
        return string.format("%d", bytes)
    else
        io.writelnError("free: invalid option: " .. flag)
        return nil
    end
end

local t = fmt(total)
if not t then return end

local u = fmt(total - free)
local f = fmt(free)

local ut = fmt(total)
local uu = fmt(total - usable)
local uf = fmt(usable)

-- Better format maybe
if flag == "-L" then
    io.writeln(string.format(
        "Memory: Total: %s Used: %s Free: %s Usable: Total: %s Used: %s Free: %s",
        t, u, f, ut, uu, uf
    ))
else
    io.writeln(string.format(
        "%-10s %13s %13s %13s",
        "", "Total", "Used", "Free"
    ))
    io.writeln(string.format(
        "%-10s %13s %13s %13s",
        "Memory:", t, u, f
    ))
    io.writeln(string.format(
        "%-10s %13s %13s %13s",
        "Usable:", ut, uu, uf
    ))
end
