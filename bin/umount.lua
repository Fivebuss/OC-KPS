-- /bin/umount.lua
local component = require("component")
local filesystem = require("filesystem")

local args = { ... }

for _, a in ipairs(args) do
    if a == "--help" then
        io.writeln("Usage: umount PATH/ADDRESS/DEV")
        io.writeln("Unmounts PATH, component ADDRESS, or /dev/ device")
        os.exit(0)
    end
end

if #args ~= 1 then
    io.writelnError("umount: invalid arguments")
    io.writelnError("Usage: umount PATH/ADDRESS/DEV")
    os.exit(1)
end

local arg = args[1]

if type(arg) ~= "string" then
    io.writelnError("umount: argument must be a string")
    os.exit(1)
end

local function resolveSource(source)
    -- Just for /dev/udN support, as I dont know of a way to present managed as a blockdev
    if not source:match("^/dev/") then return end

    local polaris = _G.polaris
    local device = polaris.devfs and polaris.devfs.getDevice(source)
    if not device then return end

    if device.udfsDrive then
        return polaris.udfs and polaris.udfs.proxy(device.udfsDrive)
    end

    return device.address
end

local source = resolveSource(arg)

if type(source) == "string" then
    if source:match(
            "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"
        ) then
        if component.type(source) ~= "filesystem" then
            io.writelnError("umount: component address is not a filesystem")
            os.exit(1)
        end
    elseif not source:match("^/.*$") then
        io.writelnError("umount: mount point must be an absolute path or filesystem address")
        os.exit(1)
    end
end

-- unmount with address or path
local ok, err = filesystem.umount(source)

if not ok then
    if err == nil then
        io.writelnError("umount: failed to unmount (Does the mount point exist?)")
    else
        io.writelnError("umount: filesystem error: " .. tostring(err))
    end
    os.exit(1)
end

os.exit(0)
