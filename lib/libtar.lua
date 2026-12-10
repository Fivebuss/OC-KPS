---@diagnostic disable: ambiguity-1, assign-type-mismatch
-- /lib/libtar.lua
-- Just extension of mpmxyz's tar

-- I added only a few features and ported it to a module
local filesystem = require("filesystem")
local libtar = {}


local BLOCK_SIZE = 512
local NULL_BLOCK = ("\0"):rep(BLOCK_SIZE)

local ERRORS = {
    invalidChecksum = "Error: Invalid checksum!",
    noHeaderName    = "Error: No file name in header!",
    invalidTarget   = "Error: Invalid target!",
}


local function stringValue(block, offset, size)
    return block:sub(1 + offset, size + offset):match("[^\0]+")
end

local function octalValue(block, offset, size)
    return tonumber(block:sub(1 + offset, size + offset):match("[0-7]+") or "", 8) or 0
end

-- dont care abt checksums tbh
local function checksumOk(block)
    local stored = octalValue(block, 148, 8)
    local unsigned, signed = 0, 0
    for i = 1, BLOCK_SIZE do
        local b = block:byte(i)
        if i >= 149 and i <= 156 then
            b = 32
        end
        unsigned = unsigned + b
        signed = signed + ((b + 128) % 256) - 128
    end
    return (unsigned % 0x40000) == (stored % 0x40000)
        or (signed % 0x40000) == (stored % 0x40000)
end


--formats numbers and stringvalues to comply to the tar format
local function formatValue(text, length, maxDigits)
    if type(text) == "number" then
        maxDigits = maxDigits or (length - 1) --that is default
        text = ("%0" .. maxDigits .. "o"):format(text):sub(-maxDigits, -1)
    elseif text == nil then
        text = ""
    end
    return (text .. ("\0"):rep(length - #text)):sub(-length, -1)
end

--a utility to make accessing the header easier
--Only one header is accessed at a time: no need to throw tables around.
local header = {}
--loads a header, uses table.concat on tables, strings are taken directly
function header:init(block)
    if type(block) == "table" then
        --combine tokens to form one 512 byte long header
        block = table.concat(block, "")
    elseif block == nil then
        --make this header a null header
        block = NULL_BLOCK
    end
    if #block < BLOCK_SIZE then
        --add "\0"s to reach 512 bytes
        block = block .. ("\0"):rep(BLOCK_SIZE - #block)
    end
    --remember the current block
    self.block = block
end

--takes the given data and creates a header from it
--the resulting block can be retrieved via header:getBytes()
function header:assemble(data)
    if #data.name > 100 then
        local longName = data.name
        --split at slash
        local minPrefixLength = #longName - 101 --(100x suffix + 1x slash)
        local splittingSlashIndex = longName:find("/", minPrefixLength + 1, true)
        if splittingSlashIndex then
            --can split path in 2 parts separated by a slash
            data.filePrefix = longName:sub(1, splittingSlashIndex - 1)
            data.name       = longName:sub(splittingSlashIndex + 1, -1)
        else
            --unable to split path; try to put path to the file prefix
            data.filePrefix = longName
            data.name       = ""
        end
        --checking for maximum file prefix length
        assert(#data.filePrefix <= 155, "File name '" .. longName .. "' is too long; unable to apply ustar splitting!")
        --force ustar format
        data.ustarIndicator = "ustar"
        data.ustarVersion = "00"
    end
    local tokens = {
        formatValue(data.name, 100),        --1
        formatValue(data.mode, 8),          --2
        formatValue(data.owner, 8),         --3
        formatValue(data.group, 8),         --4
        formatValue(data.size, 12),         --5
        formatValue(data.lastModified, 12), --6
        "        ",                         --8 spaces                 --7
        formatValue(data.typeFlag, 1),      --8
        formatValue(data.linkName, 100),    --9
    }
    --ustar extension?
    if data.ustarIndicator then
        table.insert(tokens, formatValue(data.ustarindicator, 6))
        table.insert(tokens, formatValue(data.ustarversion, 2))
        table.insert(tokens, formatValue(data.ownerUser, 32))
        table.insert(tokens, formatValue(data.ownerGroup, 32))
        table.insert(tokens, formatValue(data.deviceMajor, 8))
        table.insert(tokens, formatValue(data.deviceMinor, 8))
        table.insert(tokens, formatValue(data.filePrefix, 155))
    end
    --temporarily assemble header for checksum calculation
    header:init(tokens)
    --calculating checksum
    tokens[7] = ("%06o\0\0"):format(header:checksum(0, BLOCK_SIZE))
    --assemble final header
    header:init(tokens)
end

--extracts the information from the given header
function header:read()
    local data          = {}
    data.name           = self:extract(0, 100)
    data.mode           = self:extract(100, 8)
    data.owner          = self:extractNumber(108, 8)
    data.group          = self:extractNumber(116, 8)
    data.size           = self:extractNumber(124, 12)
    data.lastModified   = self:extractNumber(136, 12)
    data.checksum       = self:extractNumber(148, 8)
    data.typeFlag       = self:extract(156, 1) or "0"
    data.linkName       = self:extract(157, 100)
    data.ustarIndicator = self:extract(257, 6)

    --There is an old format using "ustar  \0" instead of "ustar\0".."00"?
    if data.ustarIndicator and data.ustarIndicator:sub(1, 5) == "ustar" then
        data.ustarVersion = self:extractNumber(263, 2)
        data.ownerUser    = self:extract(265, 32)
        data.ownerGroup   = self:extract(297, 32)
        data.deviceMajor  = self:extractNumber(329, 8)
        data.deviceMinor  = self:extractNumber(337, 8)
        data.filePrefix   = self:extract(345, 155)
    end

    assert(self:verify(data.checksum), ERRORS.invalidChecksum)
    --assemble raw file name, normally relative to working dir
    if data.filePrefix then
        data.name = data.filePrefix .. "/" .. data.name
        data.filePrefix = nil
    end
    assert(data.name, ERRORS.noHeaderName)
    return data
end

--returns the whole 512 bytes of the header
function header:getBytes()
    return header.block
end

--returns if the header is a null header
function header:isNull()
    return self.block == NULL_BLOCK
end

--extracts a 0 terminated string from the given area
function header:extract(offset, size)
    --extract size bytes from the given offset, strips every NULL character
    --returns a string
    return stringValue(self.block, offset, size)
end

--extracts an octal number from the given area
function header:extractNumber(offset, size)
    --extract size bytes from the given offset
    --returns the first series of octal digits converted to a number
    return tonumber(self.block:sub(1 + offset, size + offset):match("[0-7]+") or "", 8)
end

--calculates the checksum for the given area
function header:checksum(offset, size, signed)
    --calculates the checksum of a given range
    local sum = 0
    --summarize byte for byte
    for index = 1 + offset, size + offset do
        if signed then
            --interpretation of a signed byte: compatibility for bugged implementations
            sum = sum + (self.block:byte(index) + 128) % 256 - 128
        else
            sum = sum + self.block:byte(index)
        end
    end
    --modulo to take care of negative sums
    --The whole reason for the signed addition is that some implementations
    --used signed bytes instead of unsigned ones and therefore computed 'wrong' checksums.
    return sum % 0x40000
end

--checks if the given checksum is valid for the loaded header
function header:verify(checksum)
    local checkedSums = {
        [self:checksum(0, 148, false) + 256 + self:checksum(156, 356, false)] = true,
        [self:checksum(0, 148, true) + 256 + self:checksum(156, 356, true)] = true,
    }
    return checkedSums[checksum] or false
end

local function makeRelative(path, reference)
    --The path and the reference directory must have a common reference. (e.g. root)
    --The default reference is the current working directory.
    reference = reference or libtar.WORKING_DIRECTORY
    --1st: split paths into segments
    local returnDirectory = path:sub(-1, -1) == "/" --?
    path = filesystem.segments(path)
    reference = filesystem.segments(reference)
    --2nd: remove common directories
    while path[1] and reference[1] and path[1] == reference[1] do
        table.remove(path, 1)
        table.remove(reference, 1)
    end
    --3rd: add ".."s to leave that what's left of the working directory
    local path = ("../"):rep(#reference) .. table.concat(path, "/")
    --4th: If there is nothing remaining, we are at the current directory.
    if path == "" then
        path = "."
    end
    return path
end

libtar.WORKING_DIRECTORY = console and console.currPath
    and filesystem.canonical(console.currPath()):gsub("/$", "") or ""

local function resolve(rawPath, base)
    --drop-in replacement for shell.resolve
    local target = console.stripQuotes(rawPath)
    return filesystem.canonical(console.resolvePath(base or console.currPath(), target))
end

local function readStdio(n)
    local parts, total = {}, 0
    while total < n do
        local chunk = io.read(n - total)
        if not chunk or #chunk == 0 then break end
        parts[#parts + 1] = chunk
        total = total + #chunk
    end
    if total == 0 then return nil end
    return table.concat(parts)
end

local function stdioInput()
    return {
        read = function(_, n) return readStdio(n) end,
        seek = function(_, whence, offset)
            if whence ~= "cur" then return nil, "seek not supported" end
            local remaining = offset
            while remaining > 0 do
                local chunk = readStdio(math.min(BLOCK_SIZE, remaining))
                if not chunk then return nil, "unexpected end of stream" end
                remaining = remaining - #chunk
            end
            return true
        end,
        close = function() return true end,
    }
end

local function stdioOutput()
    return {
        write = function(_, data)
            io.write(data)
            io.flush()
            return true
        end,
        close = function() return true end,
    }
end

local function writeln(options, text)
    if options and options.toStdout then
        return io.stderr:write(tostring(text) .. "\n")
    end
    return io.writeln(text)
end


local function tarFiles(files, options, mode, ignoredObjects, isDirectoryContent)
    --combines files[2], files[3], ... into files[1]
    --prepare output stream
    local target, closeAtExit
    if files[1] == "-" then
        if mode ~= "wb" then
            error("Error: Cannot append to stdout!")
        end
        target = stdioOutput()
        closeAtExit = false
    elseif type(files[1]) == "string" then
        --mode = append -> overwrite trailing NULL headers
        local targetFile = resolve(files[1]):gsub("/$", "")
        ignoredObjects[targetFile] = ignoredObjects[targetFile] or true
        target = assert(filesystem.open(targetFile, mode))
        closeAtExit = true
    else
        target = files[1]
        closeAtExit = false
        assert(target.write, ERRORS.invalidTarget)
    end
    if mode == "rb+" then --append: not working with files because filesystem.open does not support mode "rb+"
        --start from beginning of file
        assert(target:seek("set", 0))
        --loop over every block
        --This loop implies that it is okay if there is nothing (!) after the last file block.
        --It also ensures that trailing null blocks are overwritten.
        local block = target:read(BLOCK_SIZE)
        while block do
            if #block < BLOCK_SIZE then
                --reached end of file before block was finished
                error("Missing " .. (BLOCK_SIZE - #block) .. " bytes to finish block.")
            end
            --load header
            header:init(block)
            if header:isNull() then
                --go back to the beginning of the block
                assert(target:seek("cur", -BLOCK_SIZE))
                --found null header -> finished with skipping
                break
            end
            --extract size information from header
            local data = header.read(header)
            if data.size and data.size > 0 then
                --skip file content
                local skippedBytes = math.ceil(data.size / BLOCK_SIZE) * BLOCK_SIZE
                assert(target:seek("cur", skippedBytes))
            end
            block = target:read(BLOCK_SIZE)
        end
        if options.verbose then
            writeln(options, "End of archive detected; appending...")
        end
    end
    for i = 2, #files do
        --prepare data
        local raw, base = files[i], nil
        if type(raw) == "table" then
            raw, base = raw.path, raw.dir
        end
        --remove trailing slashes that might come from filesystem.list
        local file = resolve(raw, base):gsub("/$", "")
        --determine object type, that determines how the object is handled
        local isALink, linkTarget = filesystem.isLink(file)
        local objectType
        if isALink and not options.dereference then
            objectType = "link" --It's a symbolic link.
        else
            if filesystem.isDirectory(file) then
                objectType = "dir"  --It's a directory.
            else
                objectType = "file" --It's a normal file.
            end
        end
        --add directory contents before the directory
        --(It makes sense if you consider that you could change the directories file permissions to be read only.)
        if objectType == "dir" and ignoredObjects[file] ~= "strict" then
            local list
            list = { target }
            local i = 2
            for containedFile in filesystem.list(file) do
                ---@diagnostic disable-next-line: assign-type-mismatch
                local child = filesystem.concat(file, containedFile)
                list[i] = base and { path = child, dir = base } or child
                i = i + 1
            end
            tarFiles(list, options, nil, ignoredObjects, true)
        end
        --Ignored objects are not added to the tar.
        if not ignoredObjects[file] then
            local data = {}
            --get relative path to current directory
            data.name = makeRelative(file, base)
            --add object specific data
            if objectType == "link" then
                --It's a symbolic link.
                data.typeFlag = "2"
                data.linkName = makeRelative(linkTarget, filesystem.path(file)):gsub("/$", "") --force relative links
            else
                data.lastModified = math.floor(filesystem.lastModified(file) / 1000)           --Java returns milliseconds...
                if objectType == "dir" then
                    --It's a directory.
                    data.typeFlag = "5"
                    data.mode = 448 --> 700 in octal -> rwx------
                elseif objectType == "file" then
                    --It's a normal file.
                    data.typeFlag = "0"
                    data.size = filesystem.size(file)
                    data.mode = 384 --> 600 in octal -> rw-------
                end
            end

            --tell user what is going on
            if options.verbose then
                writeln(options, "Adding:\t" .. data.name)
            end
            --assemble header
            header:assemble(data)
            --write header
            assert(target:write(header:getBytes()))
            --copy file contents
            if objectType == "file" then
                --open source file
                local source = assert(filesystem.open(file, "rb"))
                --keep track of what has to be copied
                local bytesToCopy = data.size
                --copy file contents
                local block = source:read(BLOCK_SIZE)
                while block do
                    assert(target:write(block))
                    bytesToCopy = bytesToCopy - #block
                    assert(bytesToCopy >= 0, "Error: File grew while copying! Is it the output file?")
                    if #block < BLOCK_SIZE then
                        assert(target:write(("\0"):rep(BLOCK_SIZE - #block)))
                        break
                    end
                    block = source:read(BLOCK_SIZE)
                end
                --close source file
                source:close()
                assert(bytesToCopy <= 0, "Error: Could not copy file!")
            end
        end
    end
    if not isDirectoryContent then
        assert(target:write(NULL_BLOCK)) --Why wasting 0.5 KiB if you can waste a full KiB? xD
        assert(target:write(NULL_BLOCK)) --(But that's the standard!)
    end
    if closeAtExit then
        target:close()
    end
end

local extractingExtractors = {
    ["0"] = function(data, options) --file
        --creates a file at data.file and fills it with data.size bytes
        --ensure that the directory is existing
        local dir = filesystem.path(data.file)
        if not filesystem.exists(dir) then
            filesystem.makeDirectory(dir)
        end
        --don't overwrite the file if true
        local skip = false
        --check for existing file
        if filesystem.exists(data.file) then
            if options.verbose then
                io.writeln("File already exists!")
            end
            --check for options specifying what to do now...
            if options["keep-old-files"] then
                error("Error: Attempting to overwrite: '" .. data.file .. "'!")
            elseif options["skip-old-files"] then
                --don't overwrite
                skip = true
            elseif options["keep-newer-files"] and data.lastModified then
                --don't overwrite when file on storage is newer
                local lastModifiedOnDrive = math.floor(filesystem.lastModified(data.file) / 1000)
                if lastModifiedOnDrive > data.lastModified then
                    skip = true
                end
            else
                --default: overwrite
            end
            if options.verbose and not skip then
                --verbose: tell user that we are overwriting
                io.writeln("Overwriting...")
            end
        end
        if skip then
            --go to next header
            return data.size
        end

        --open target file
        local target = assert(filesystem.open(data.file, "wb"))
        --set file length
        local bytesToCopy = data.size
        --create extractor function, writes min(bytesToCopy, #block) bytes to target
        local function extractor(block)
            --shortcut for abortion
            if block == nil then
                target:close()
                return nil
            end
            --adjust block size to missing number of bytes
            if #block > bytesToCopy then
                block = block:sub(1, bytesToCopy)
            end
            --write up to BLOCK_SIZE bytes
            assert(target:write(block))
            --subtract copied amount of bytes from bytesToCopy
            bytesToCopy = bytesToCopy - #block
            if bytesToCopy <= 0 then
                --close target stream when done
                target:close()
                --return nil to finish
                return nil
            else
                --continue
                return extractor
            end
        end
        if bytesToCopy > 0 then
            return extractor
        else
            target:close()
        end
    end,
    ["2"] = function(data, options) --symlink
        --ensure that the directory is existing
        local dir = filesystem.path(data.file)
        if not filesystem.exists(dir) then
            filesystem.makeDirectory(dir)
        end
        --check for existing file
        if filesystem.exists(data.file) then
            if options.verbose then
                io.writeln("File already exists!")
            end
            if options["keep-old-files"] then
                error("Error: Attempting to overwrite: '" .. data.file .. "'!")
            elseif options["skip-old-files"] then
                return
            elseif options["keep-newer-files"] and data.lastModified then
                --don't overwrite when file on storage is newer
                local lastModifiedOnDrive = math.floor(filesystem.lastModified(data.file) / 1000)
                if lastModifiedOnDrive > data.lastModified then
                    return
                end
            else
                --default: overwrite file
            end
            --delete original file
            if options.verbose then
                io.writeln("Overwriting...")
            end
            assert(filesystem.remove(data.file))
        end
        assert(filesystem.link(data.linkName, data.file))
    end,
    ["5"] = function(data, options) --directory
        if not filesystem.isDirectory(data.file) then
            assert(filesystem.makeDirectory(data.file))
        end
    end,
}
local listingExtractors = {
    ["0"] = function(data, options) --file
        --output info
        io.writeln("File:\t" .. data.name)
        io.writeln("Size:\t" .. data.size)
        --go to next header
        return data.size
    end,
    ["1"] = function(data, options) --hard link: unsupported, but reported
        io.writeln("Hard link (unsupported):\t" .. data.name)
        io.writeln("Target:\t" .. data.linkName)
    end,
    ["2"] = function(data, options) --symlink
        io.writeln("Symbolic link:\t" .. data.name)
        io.writeln("Target:\t" .. data.linkName)
    end,
    ["3"] = function(data, options) --device file: unsupported, but reported
        io.writeln("Device File (unsupported):\t" .. data.name)
    end,
    ["4"] = function(data, options) --device file: unsupported, but reported
        io.writeln("Device File (unsupported):\t" .. data.name)
    end,
    ["5"] = function(data, options) --directory
        io.writeln("Directory:\t" .. data.name)
    end,
}

local function untarFiles(files, options, extractorList)
    --extracts the contents of every tar file given
    for _, file in ipairs(files) do
        --prepare input stream
        local source, closeAtExit
        if file == "-" then
            source = stdioInput()
            closeAtExit = false
        elseif type(file) == "string" then
            source = assert(filesystem.open(resolve(file), "rb"))
            closeAtExit = true
        else
            source = file
            closeAtExit = false
            assert(source.read, "Unknown source type.")
        end
        local extractor = nil
        local hasDoubleNull = false
        local block = source:read(BLOCK_SIZE)
        while block do
            if #block < BLOCK_SIZE then
                error("Error: Unfinished Block; missing " .. (BLOCK_SIZE - #block) .. " bytes!")
            end
            if extractor == nil then
                --load header
                header:init(block)
                if header:isNull() then
                    --check for second null block
                    if source:read(BLOCK_SIZE) == NULL_BLOCK then
                        hasDoubleNull = true
                    end
                    --exit/close file when there is a NULL header
                    break
                else
                    --read block as header
                    local data = header:read()
                    if options.verbose then
                        --tell user what is going on
                        io.writeln("Extracting:\t" .. data.name)
                    end
                    --enforcing relative paths
                    data.file = resolve(libtar.WORKING_DIRECTORY .. "/" .. data.name)
                    --get extractor
                    local extractorInit = extractorList[data.typeFlag]

                    if data.typeFlag == "x" or data.typeFlag == "g" then
                        -- Unknown type flag? I know it
                        extractor = data.size or 0
                    else
                        assert(extractorInit, "Unknown type flag \"" .. tostring(data.typeFlag) .. "\"")
                        extractor = extractorInit(data, options)
                    end
                end
            else
                extractor = extractor(block)
            end
            if type(extractor) == "number" then
                if extractor > 0 then
                    --adjust extractorInit to block size
                    local bytesToSkip = math.ceil(extractor / BLOCK_SIZE) * BLOCK_SIZE
                    --skip (extractorInit) bytes
                    assert(source:seek("cur", bytesToSkip))
                end
                --expect next header
                extractor = nil
            end
            block = source:read(BLOCK_SIZE)
        end
        assert(extractor == nil, "Error: Reached end of file but expecting more data!")
        if closeAtExit then
            source:close()
        end
        if not hasDoubleNull then
            io.writeln("Warning: Archive does not end with two Null blocks!")
        end
    end
end

local function normalizeEntry(name)
    local parts = {}
    for part in name:gsub("\\", "/"):gmatch("[^/]+") do
        if part == "." then
        elseif part == ".." then
            if #parts > 0 then table.remove(parts) end
        else
            parts[#parts + 1] = part
        end
    end
    return table.concat(parts, "/")
end

local function ensureParents(path)
    local dir = filesystem.path(path):gsub("/$", "")
    if dir == "" or dir == "." then return true end
    if not filesystem.exists(dir) then
        local ok, reason = ensureParents(dir)
        if not ok then return nil, reason end

        local made, merr = filesystem.makeDirectory(dir)
        if not made and not filesystem.exists(dir) then return nil, merr or "cannot create directory " .. dir end
    end
    return true
end

-- Snatched from tar.lua
local function unpackTar(tarPath, root, force)
    local handle, openErr = io.open(tarPath, "rb")
    if not handle then return nil, openErr or "cannot open " .. tarPath end

    local extracted = {}
    local seen = {}
    local pendingName = nil

    local function skipBytes(amount)
        while amount > 0 do
            local chunk = handle:read(math.min(BLOCK_SIZE, amount))
            if not chunk or #chunk == 0 then return false end
            amount = amount - #chunk
        end
        return true
    end

    -- This is horrificly slow
    while true do
        local block = handle:read(BLOCK_SIZE)
        if not block or #block == 0 then break end
        if #block < BLOCK_SIZE then
            handle:close()
            return nil, "malformed tar: incomplete header block"
        end
        if block:match("^\0+$") then break end
        if not checksumOk(block) then
            handle:close()
            return nil, "malformed tar: invalid header checksum"
        end

        local typ = stringValue(block, 156, 1) or "0"
        local size = octalValue(block, 124, 12)
        local name = stringValue(block, 0, 100) or ""
        local magic = stringValue(block, 257, 6)
        if magic and magic:sub(1, 5) == "ustar" then
            local prefix = stringValue(block, 345, 155)
            if prefix and #prefix > 0 then
                name = prefix .. "/" .. name
            end
        end

        if typ == "L" then
            local raw = handle:read(math.max(BLOCK_SIZE, math.ceil(size / BLOCK_SIZE) * BLOCK_SIZE))
            if not raw then
                handle:close()
                return nil, "malformed tar: incomplete long name"
            end
            pendingName = raw:sub(1, size):gsub("%z+$", "")
        elseif typ == "g" or typ == "x" then
            if not skipBytes(math.ceil(size / BLOCK_SIZE) * BLOCK_SIZE) then
                handle:close()
                return nil, "malformed tar: incomplete extended header"
            end
        else
            if pendingName then
                name = pendingName
                pendingName = nil
            end

            local rel = normalizeEntry(name)
            if rel == "" then
                if not skipBytes(math.ceil(size / BLOCK_SIZE) * BLOCK_SIZE) then
                    handle:close()
                    return nil, "malformed tar: unexpected end of data"
                end
            elseif typ == "5" then
                local dest = filesystem.concat(root, rel)
                if not filesystem.exists(dest) then
                    local ok, reason = ensureParents(dest)
                    if not ok then
                        handle:close()
                        return nil, reason
                    end
                    filesystem.makeDirectory(dest)
                end

                if not seen[rel] then
                    seen[rel] = true
                    extracted[#extracted + 1] = rel .. "/"
                end
            elseif typ == "0" or typ == "" or typ == "7" then
                local dest = filesystem.concat(root, rel)
                local exists = filesystem.exists(dest)
                if exists and force then
                    if filesystem.isDirectory(dest) then filesystem.remove(dest) end
                end

                local out
                if not exists or force then
                    local ok, reason = ensureParents(dest)
                    if not ok then
                        handle:close()
                        return nil, reason
                    end
                    out, reason = io.open(dest, "wb")
                    if not out then
                        handle:close()
                        return nil, reason or "cannot open " .. dest
                    end
                end

                local remaining = size
                local totalRead = 0

                while remaining > 0 do
                    local wanted = math.min(BLOCK_SIZE, remaining)
                    local chunk = handle:read(wanted)

                    if not chunk then
                        io.stderr:write(
                            "Tar archive invalid:\n" ..
                            "  File: " .. rel .. "\n" ..
                            "  Expected: " .. tostring(size) .. " bytes\n" ..
                            "  Read: " .. tostring(totalRead) .. " bytes\n" ..
                            "  Missing: " .. tostring(remaining) .. " bytes\n"
                        )

                        if out then out:close() end
                        handle:close()

                        return nil, "malformed tar: unexpected end of file data"
                    end
                    if not chunk then
                        if out then out:close() end
                        handle:close()
                        return nil, "malformed tar: unexpected end of file data"
                    end

                    if out then
                        local written, werr = out:write(chunk)
                        if not written then
                            out:close()
                            handle:close()
                            return nil, werr or "cannot write " .. dest
                        end
                    end
                    remaining = remaining - #chunk
                end

                if out then out:close() end
                local pad = size % BLOCK_SIZE
                if pad > 0 and not skipBytes(BLOCK_SIZE - pad) then
                    handle:close()
                    return nil, "malformed tar: unexpected end of padding"
                end

                if not seen[rel] then
                    seen[rel] = true
                    extracted[#extracted + 1] = rel
                end
            elseif typ == "2" then
                local link = normalizeEntry(stringValue(block, 157, 100) or "")
                local dest = filesystem.concat(root, rel)
                if filesystem.exists(dest) then
                    if force then filesystem.remove(dest) end
                end

                if not filesystem.exists(dest) then
                    local ok, reason = ensureParents(dest)
                    if not ok then
                        handle:close()
                        return nil, reason
                    end
                    filesystem.link(link, dest)
                end

                if not seen[rel] then
                    seen[rel] = true
                    extracted[#extracted + 1] = rel
                end
            else
                if not skipBytes(math.ceil(size / BLOCK_SIZE) * BLOCK_SIZE) then
                    handle:close()
                    return nil, "malformed tar: unexpected end of data"
                end
            end
        end
    end

    handle:close()
    return extracted
end

libtar.BLOCK_SIZE = BLOCK_SIZE
libtar.NULL_BLOCK = NULL_BLOCK
libtar.ERRORS = ERRORS
libtar.header = header
libtar.resolve = resolve
libtar.formatValue = formatValue
libtar.tarFiles = tarFiles
libtar.untarFiles = untarFiles
libtar.extractingExtractors = extractingExtractors
libtar.listingExtractors = listingExtractors
libtar.normalizeEntry = normalizeEntry
libtar.ensureParents = ensureParents
libtar.unpackTar = unpackTar
libtar.checksumOk = checksumOk
libtar.stringValue = stringValue
libtar.octalValue = octalValue


return libtar
