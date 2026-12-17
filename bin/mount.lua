-- /bin/mount.lua
local component = require("component")
local event = require("event")
local filesystem = require("filesystem")

local args = { ... }

local function resolveSource(source)
    -- I support /dev mostly for udfs
    -- if if if if if if
    if type(source) == "string" and source:match("^/dev/") then
        local polaris = _G.polaris
        if polaris.devfs then
            local device = polaris.devfs.getDevice(source)
            if device then
                if device.type == "filesystem" or device.udfsDrive or device.address then
                    if device.udfsDrive then
                        -- Get the proxy itself
                        local udfs = polaris.udfs
                        if udfs then
                            return udfs.proxy(device.udfsDrive)
                        end
                    elseif device.address then
                        return device.address
                    end
                end
            end
        end
    end
    return source
end

for _, a in ipairs(args) do
    if a == "--help" then
        io.writeln("Usage: mount [-b] SOURCE TARGET")
        io.writeln("Mounts SOURCE to TARGET")
        io.writeln("SOURCE can be:")
        io.writeln("  - filesystem component address")
        io.writeln("  - /dev/ path (e.g. /dev/ud0 for UDFS)")
        io.writeln("  - existing mount path (for bind mount with -b)")
        io.writeln("TARGET must be an absolute path")
        io.writeln("  -b, bind mounts a folder to another")
        os.exit(0)
    end
end

if #args == 2 then
    local source = resolveSource(args[1])
    local path = args[2]

    if type(path) ~= "string"
        or not path:match("^/.*$") then
        io.writelnError("mount: mount point must be an absolute path")
        os.exit(1)
    end

    local ok, err

    if type(source) == "string" then
        -- Component address
        if not source:match(
                "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"
            ) then
            io.writelnError("mount: invalid filesystem address")
            os.exit(1)
        end

        if component.type(source) ~= "filesystem" then
            io.writelnError("mount: component address is not a filesystem")
            os.exit(1)
        end

        ok, err = filesystem.mount(source, path)
    else
        -- Filesystem proxy (from /dev/)
        ok, err = filesystem.mount(source, path)
    end

    if not ok then
        io.writelnError("mount: filesystem error: " .. tostring(err))
        os.exit(1)
    end
elseif #args == 3 and args[1] == "-b" then
    local source_path = args[2]
    local target_path = args[3]

    if type(source_path) ~= "string" or not source_path:match("^/.*$") then
        io.writelnError("mount: source path must be an absolute path")
        os.exit(1)
    end

    if type(target_path) ~= "string" or not target_path:match("^/.*$") then
        io.writelnError("mount: target path must be an absolute path")
        os.exit(1)
    end

    -- Bind mount
    local proxy, err = filesystem.internal.proxy(source_path, { bind = true })
    if not proxy then
        io.writelnError("mount: failed to create bind proxy: " .. tostring(err))
        os.exit(1)
    end

    local ok, mount_err = filesystem.mount(proxy, target_path)
    if not ok then
        io.writelnError("mount: filesystem error: " .. tostring(mount_err))
        os.exit(1)
    end
else
    io.writelnError("mount: invalid arguments")
    io.writelnError("Usage: mount [-b] (address or /dev/path) (target path)")
    os.exit(1)
end

os.exit(0)
