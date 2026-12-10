-- /bin/tar.lua
-- Ported from mpmxyz! Most is not my code!
-- Original text:
-----------------------------------------------------
--name       : bin/tar.lua
--description: creating, viewing and extracting tar archives on disk and tape
--author     : mpmxyz
--github page: https://github.com/mpmxyz/ocprograms
--forum page : http://oc.cil.li/index.php?/topic/421-tar-for-opencomputers/
-----------------------------------------------------
--[[
  tar archiver for OpenComputers
  for further information check the usage text or man page

  TODO: support non primary tape drives
  TODO: detect symbolic link cycles (-> remember already visited, resolved paths)
]]

-- I have since ported it over to my own tar lib with a number of added features
-- Such as "x" type compatibility. Sort of.

local libtar     = require("libtar")
local getopt     = require 'ksh.getopt'
local component  = require 'component'

--error information
local USAGE_TEXT = [[
Usage:
tar <function letter> [other options] FILES...
function letter    description
-c --create         creates a new archive
-r --append         appends to existing archive
-t --list           lists contents from archive
-x --extract --get  extracts from archive
other options      description
-f --file FILE      first FILE is archive, else:
                    uses primary tape drive
-f -                archive to stdout / read archive from stdin
-C --directory DIR  changes directory for FILES that follow it
-h --dereference    follows symlinks
--exclude=FILE;...  excludes FILE from archive
-v --verbose        lists processed files
]]
local function addUsage(text)
    return text .. "\n" .. USAGE_TEXT
end
local ERRORS = {
    missingAction   = addUsage("Error: Missing function letter!"),
    multipleActions = addUsage("Error: Multiple function letters!"),
    missingFiles    = addUsage("Error: Missing file names!"),
}


--connect function parameters with actions
local actions      = {
    c = function(files, options, ignoredObjects) --create
        libtar.tarFiles(files, options, "wb", ignoredObjects)
    end,
    r = function(files, options, ignoredObjects) --append
        libtar.tarFiles(files, options, "rb+", ignoredObjects)
    end,
    x = function(files, options, ignoredObjects) --extract
        libtar.untarFiles(files, options, libtar.extractingExtractors)
    end,
    t = function(files, options, ignoredObjects) --list
        libtar.untarFiles(files, options, libtar.listingExtractors)
    end,
}
--also add some aliases
actions["create"]  = actions.c
actions["append"]  = actions.r
actions["list"]    = actions.t
actions["extract"] = actions.x
actions["get"]     = actions.x

local debugEnabled = false

local function main(...)
    --variables containing the processed arguments
    local action, files
    --prepare arguments
    local params, options = {}, {}
    --connect long flags with short flags
    local shortopts       = "crxtxf:hvde:C:KSNBD:"
    local longopts        = {
        create               = "c",
        append               = "r",
        list                 = "t",
        extract              = "x",
        get                  = "x",
        file                 = "f",
        dereference          = "h",
        verbose              = "v",
        dir                  = "d",
        exclude              = "e",
        directory            = "C",
        ["keep-old-files"]   = "K",
        ["skip-old-files"]   = "S",
        ["keep-newer-files"] = "N",
        debug                = "D",
        help                 = "B",
    }
    local scanArgs = {}
    do
        local rawArgs = args or {}
        local i = 1
        while i <= #rawArgs do
            local a = rawArgs[i]
            if a == "-C" or a == "--directory" then
                local dir = rawArgs[i + 1]
                if dir ~= nil then
                    scanArgs[#scanArgs + 1] = "\1" .. dir
                    i = i + 2
                else
                    io.writelnError("tar: option '" .. a .. "' requires an argument")
                    io.writelnError(USAGE_TEXT)
                    os.exit(1)
                end
            elseif a:match("^%-%-directory=") then
                scanArgs[#scanArgs + 1] = "\1" .. a:sub(13)
                i = i + 1
            elseif a:match("^%-C.+$") then
                scanArgs[#scanArgs + 1] = "\1" .. a:sub(3)
                i = i + 1
            else
                scanArgs[#scanArgs + 1] = a
                i = i + 1
            end
        end
    end
    for opt, value in getopt(scanArgs, shortopts, longopts) do
        if opt == "c" or opt == "r" or opt == "t" or opt == "x" then
            --determine executed function and options
            assert(action == nil, ERRORS.multipleActions)
            action = actions[opt]
            options[opt] = true
        elseif opt == "f" then
            --use file for archiving; value is the archive name
            options.f = console.stripQuotes(value)
            options.toStdout = (options.f == "-")
        elseif opt == "v" then
            options.verbose = true
        elseif opt == "h" then
            options.dereference = true
        elseif opt == "d" then
            options.dir = value
        elseif opt == "e" then
            options.exclude = value
        elseif opt == "K" then
            options["keep-old-files"] = true
        elseif opt == "S" then
            options["skip-old-files"] = true
        elseif opt == "N" then
            options["keep-newer-files"] = true
        elseif opt == "D" then
            debugEnabled = true
        elseif opt == "B" then
            options.help = true
        elseif opt == "?" then
            io.writelnError("tar: unrecognized option '" .. tostring(value) .. "'")
            io.writelnError(USAGE_TEXT)
            os.exit(1)
        elseif opt == ":" then
            io.writelnError("tar: option '" .. tostring(value) .. "' requires an argument")
            io.writelnError(USAGE_TEXT)
            os.exit(1)
        end
    end
    --quick help
    if options.help then
        io.writeln(USAGE_TEXT)
        return
    end
    assert(action ~= nil, ERRORS.missingAction)
    --prepare file names
    files = params
    --add remaining non option arguments as file names
    local currentDir
    for _, param in ipairs(scanArgs) do
        if param:sub(1, 1) == "\1" then
            currentDir = libtar.resolve(param:sub(2), currentDir)
        elseif param == "-" or param:sub(1, 1) ~= "-" then
            table.insert(params, currentDir and { path = param, dir = currentDir } or param)
        end
    end
    --process options
    if options.dir then
        assert(options.dir ~= true and options.dir ~= "", "Error: Invalid --dir value!")
        libtar.WORKING_DIRECTORY = libtar.resolve(options.dir) or options.dir
        assert(libtar.WORKING_DIRECTORY ~= nil and libtar.WORKING_DIRECTORY ~= "", "Error: Invalid --dir value!")
    end
    if options.f then
        --use file for archiving
        --keep file names as they are
        --add the archive before all files
        table.insert(files, 1, options.f)
    else
        --use tape
        local tapeFile = { drive = component.tape_drive, pos = 0 }
        do
            --check for Computronics bug
            local endInversionBug = false
            --step 1: move to the end of the tape
            local movedBy = assert(tapeFile.drive.seek(tapeFile.drive.getSize()))
            --step 2: check output of isEnd
            if tapeFile.drive.isEnd() ~= true then
                endInversionBug = true
            end
            --step 3: restore previous position
            assert(tapeFile.drive.seek(-movedBy) == -movedBy,
                "Error: Tape did not return to original position after checking for isEnd bug!")

            if endInversionBug then
                if options.verbose then
                    io.writeln("tape_drive.isEnd() bug detected; adjusting...")
                end
                function tapeFile:isEnd()
                    --This is a workaround for bugged versions of Computronics.
                    return (not self.drive.isEnd()) or (not self.drive.isReady())
                end
            else
                function tapeFile:isEnd()
                    --This does not work in bugged versions of Computronics.
                    return self.drive.isEnd()
                end
            end
        end
        --create some kind of "tape stream" with limited buf sufficient functionality
        function tapeFile:lines(byteCount)
            return function()
                return self:read(byteCount)
            end
        end

        function tapeFile:read(byteCount)
            if self:isEnd() then
                return nil
            end
            local data = self.drive.read(byteCount)
            self.pos = self.pos + #data
            return data
        end

        function tapeFile:write(text)
            self.drive.write(text)
            self.pos = self.pos + #text
            if self:isEnd() then
                return nil, "Error: Reached end of tape!"
            else
                return self
            end
        end

        function tapeFile:seek(typ, pos)
            local toSeek
            if typ == "set" then
                toSeek = pos - self.pos
            elseif typ == "cur" then
                toSeek = pos
            end
            local movedBy = 0
            if toSeek ~= 0 then
                movedBy = self.drive.seek(toSeek)
                self.pos = self.pos + movedBy
            end
            if movedBy == toSeek then
                return self.pos
            else
                return nil, "Error: Unable to seek!"
            end
        end

        --add tape before first file
        table.insert(files, 1, tapeFile)
    end

    --prepare list of ignored objects, default is the current directory and the target file if applicable
    local ignoredObjects = {}
    ignoredObjects[libtar.WORKING_DIRECTORY] = true
    if options.exclude then
        --";" is used as a separator
        for excluded in options.exclude:gmatch("[^%;]+") do
            ignoredObjects[libtar.resolve(excluded) or excluded] = "strict"
        end
    end

    assert(#files > 0, ERRORS.missingFiles)
    --And action!
    action(files, options, ignoredObjects)
end

--adding stack trace when --debug is used
local function errorFormatter(msg)
    msg = msg:gsub("^[^%:]+%:[^%:]+%: ", "")
    if debugEnabled then
        --add traceback when debugging
        return debug.traceback(msg, 3)
    end
    return msg
end

local ok, msg = xpcall(main, errorFormatter, ...)
if not ok then
    io.writelnError(msg)
    os.exit(1)
else
    os.exit(0)
end
