---@diagnostic disable: ambiguity-1
--[[
kpkg - package manager for kPS
Ported/rewritten from OpenPrograms Package Manager (oppm.lua) by Vexatos.

Basically I wanted tar, not just raw files lool
And to know if a package exists without trying to download it...
]]

local component = require("component")
local computer = require("computer")
local fs = require("filesystem")
local serial = require("serialization")
local getopt = require("ksh.getopt")
local libtar = require("libtar")
local json = require("json")

local chunkSize = 8192
local connectTimeout = 15
local readTimeout = 30

local INSTALL_ROOT = "/"
local STAGING_DIR = "/etc/kpkg/staging"
local REMOVE_STAGING = true

local card = nil

local kpkg_ver = "0.1"

local CFG_PATH = "/etc/kpkg.cfg"
local REPOS_CFG_PATH = "/etc/kpkgrepos.cfg"
local LIST_PATH = "/etc/kpkg-list.json"
local LOCAL_PATH = "/etc/kpkg-local.json"

-- /etc/kpkgrepos.cfg overrides this
local DEFAULT_REPO = "Fivebuss/OC-Projects/tree/kps-extras"

-- kpkg.cfg.<key> = <value> happens here, its unused for now
local kpkg = { cfg = {} }

local options = { f = false, nocache = false, v = false }

local installMessages = {}

local function getInternet()
    local ok, proxy = pcall(component.getPrimary, "internet")
    if not ok or not proxy then
        io.stderr:write("This program requires an internet card to run.\n")
        return false
    end
    if proxy.isHttpEnabled and not proxy.isHttpEnabled() then
        io.stderr:write("HTTP is disabled on the internet card\n")
        return false
    end
    card = proxy
    return true
end

local function printUsage()
    io.write("kpkg - KPS package manager\n")
    io.write("Usage:\n")
    io.write("'kpkg list' to list every package known across registered repos\n")
    io.write("'kpkg list <filter>' to list packages whose name contains <filter>\n")
    io.write("'kpkg info <package>' to show metadata about a package without downloading it\n")
    io.write("'kpkg install [-f] <package>' to download and unpack a package into " .. INSTALL_ROOT .. "\n")
    io.write(
        "'kpkg install [-f] -v <version> <package>' to install a specific earlier version instead of latest\n")
    io.write("'kpkg uninstall <package>' to remove an installed package's files from " .. INSTALL_ROOT .. "\n")
    io.write("'--install-root=path' sets the directory packages are unpacked into\n")
    io.write(
        "'kpkg repo add <owner/repo>[/tree/<branch>]' to register a repo (must have masterlist.json at its root)\n")
    io.write("'kpkg repo remove <owner/repo>[/tree/<branch>]' to unregister a repo\n")
    io.write("'kpkg repo list' to show registered repos\n")
    io.write("'kpkg sync' to pull fresh masterlists from every registered repo\n")
    io.write("'kpkg update' to update every installed package that has a newer version available\n")
    io.write("'kpkg update <package>' to update a specific installed package\n")
    io.write(" -f: force overwriting an existing file when installing\n")
    io.write(" -v <version>: install a specific version of a package instead of the latest\n")
end

local function connect(target)
    local h, e = card.request(target)
    if not h then
        return nil, e or "request failed"
    end

    local start = computer.uptime()
    while true do
        local ok, reason = h.finishConnect()
        if ok then break end

        if reason then
            h.close()
            return nil, reason
        end

        if computer.uptime() - start > connectTimeout then
            h.close()
            return nil, "connection timed out"
        end

        process.sleep(0.05)
    end

    local status, message = h.response()
    if not status or status < 200 or status >= 300 then
        h.close()
        return nil, "HTTP error: " .. tostring(status) .. (message and (" " .. tostring(message)) or "")
    end

    return h
end

-- Hope it works!
local function getContent(url)
    local h, err = connect(url)
    if not h then
        return nil, err
    end

    local sContent = ""
    local start = computer.uptime()
    while true do
        local d, reason = h.read(chunkSize)
        if d == nil then
            if reason then
                h.close()
                return nil, reason
            end
            break
        end

        if #d > 0 then
            sContent = sContent .. d
            start = computer.uptime()
            coroutine.yield()
        else
            if computer.uptime() - start > readTimeout then
                h.close()
                return nil, "read timed out"
            end
            process.sleep(0.05)
        end
    end

    h.close()
    return sContent
end

local function wget(target, path)
    local h, err = connect(target)
    if not h then
        return nil, err
    end

    io.write("[")
    io.flush()

    local f, ferr = io.open(path, "wb")
    if not f then
        h.close()
        return nil, ferr or "cannot open output file"
    end

    local start = computer.uptime()
    while true do
        local d, reason = h.read(chunkSize)
        if d == nil then
            if reason then
                h.close()
                f:close()
                return nil, reason
            end
            break
        end

        if #d > 0 then
            local written, werr = f:write(d)
            if not written then
                h.close()
                f:close()
                return nil, werr or "failed to write downloaded data"
            end

            io.write(":")
            io.flush()
            start = computer.uptime()
            coroutine.yield()
        else
            if computer.uptime() - start > readTimeout then
                h.close()
                f:close()
                return nil, "read timed out"
            end
            process.sleep(0.05)
        end
    end

    h.close()
    f:close()

    io.write("]\n")
    io.flush()
    return true
end

-- For sorting table values alphabetically
local function compare(a, b)
    for i = 1, math.min(#a, #b) do
        if a:sub(i, i) ~= b:sub(i, i) then
            return a:sub(i, i) < b:sub(i, i)
        end
    end
    return #a < #b
end

local NIL = {}

-- Cache is kinda worthless now
local function cached(f)
    return options.nocache and f or setmetatable(
        {},
        {
            __index = function(t, k)
                local v = f(k)
                t[k] = v
                return v
            end,
            __call = function(t, k)
                if k == nil then
                    k = NIL
                end
                return t[k]
            end,
        }
    )
end

-- loading /etc/kpkg.cfg and /etc/kpkgrepos.cfg

local function loadCfgFile(path)
    if not fs.exists(path) then
        return nil, "file does not exist"
    end

    local f, ferr = io.open(path, "rb")
    if not f then
        return nil, ferr or "cannot open file"
    end

    local contents = f:read("*a")
    f:close()

    local env = {}
    local chunk, err = load(contents, "=" .. path, "t", env)
    if not chunk then
        return nil, err
    end

    local ok, runErr = pcall(chunk)
    if not ok then
        return nil, runErr
    end

    return env
end

local function loadKpkgCfg()
    local env, err = loadCfgFile(CFG_PATH)
    if not env then
        -- Unreadable?
        kpkg.cfg = kpkg.cfg or {}
        return
    end
    -- What are you doing file?
    if env.kpkg and type(env.kpkg) == "table" and type(env.kpkg.cfg) == "table" then
        kpkg.cfg = env.kpkg.cfg
    else
        kpkg.cfg = kpkg.cfg or {}
    end
end

local function loadRepos()
    local env, err = loadCfgFile(REPOS_CFG_PATH)
    if not env then
        -- Defaults, see above
        return { DEFAULT_REPO }
    end

    -- Idk which style to choose so why not both
    if env.repos and type(env.repos) == "table" then
        return env.repos
    end

    for _, v in pairs(env) do
        if type(v) == "table" then
            return v
        end
    end
    return {}
end

local function saveRepos(repoList)
    local lines = {
        "-- /etc/kpkgrepos.cfg",
        "-- list of repos to check for masterlist.json",
        "-- each entry is \"owner/repo\" (branch defaults to master) or \"owner/repo/tree/branch\"",
        "repos = {",
    }
    for _, r in ipairs(repoList) do
        lines[#lines + 1] = "    " .. string.format("%q", r) .. ","
    end
    lines[#lines + 1] = "}"
    lines[#lines + 1] = ""

    local dir = fs.path(REPOS_CFG_PATH)
    if dir and not fs.exists(dir) then
        fs.makeDirectory(dir)
    end

    local f, ferr = io.open(REPOS_CFG_PATH, "wb")
    if not f then
        io.stderr:write("Error while trying to save repo list: " .. tostring(ferr) .. "\n")
        return false
    end
    f:write(table.concat(lines, "\n"))
    f:close()
    return true
end

-- Repo and metadata things
-- Yes yes it should sync db instead but not yet
local function parseRepoSpec(repo)
    local owner, name, branch = repo:match("^([^/]+)/([^/]+)/tree/(.+)$")
    if owner and name and branch then
        return owner .. "/" .. name, branch
    end

    return repo, "master"
end

local function rawUrl(repo, filePath)
    local ownerRepo, branch = parseRepoSpec(repo)
    return "https://raw.githubusercontent.com/" .. ownerRepo .. "/" .. branch .. "/" .. filePath
end


-- /etc/kpkg-list.json is a local copy of the masterlists
-- I forgot this is a good idea lol

local listCache = nil

local function readListFile()
    if not fs.exists(LIST_PATH) then
        return nil, "file does not exist"
    end

    local f, ferr = io.open(LIST_PATH, "rb")
    if not f then
        return nil, ferr or "cannot open file"
    end

    local contents = f:read("*a")
    f:close()

    local ok, decoded = pcall(json.decode, contents)
    if not ok or type(decoded) ~= "table" then
        return nil, "malformed " .. LIST_PATH
    end
    return decoded
end

local function writeListFile(list)
    local dir = fs.path(LIST_PATH)
    if dir and not fs.exists(dir) then
        fs.makeDirectory(dir)
    end

    local f, ferr = io.open(LIST_PATH, "wb")
    if not f then
        io.stderr:write("Error while trying to save " .. LIST_PATH .. ": " .. tostring(ferr) .. "\n")
        return false
    end
    f:write(json.encode(list))
    f:close()
    return true
end

local localCache = nil

local function readLocalFile()
    if not fs.exists(LOCAL_PATH) then
        return {}
    end

    local f, ferr = io.open(LOCAL_PATH, "rb")
    if not f then
        return {}
    end

    local contents = f:read("*a")
    f:close()

    local ok, decoded = pcall(json.decode, contents)
    if not ok or type(decoded) ~= "table" then
        return {}
    end
    return decoded
end

local function writeLocalFile(local_)
    local dir = fs.path(LOCAL_PATH)
    if dir and not fs.exists(dir) then
        fs.makeDirectory(dir)
    end

    local f, ferr = io.open(LOCAL_PATH, "wb")
    if not f then
        io.stderr:write("Error while trying to save " .. LOCAL_PATH .. ": " .. tostring(ferr) .. "\n")
        return false
    end
    f:write(json.encode(local_))
    f:close()
    return true
end

local function loadLocalPackages()
    if localCache then
        return localCache
    end
    localCache = readLocalFile()
    return localCache
end

local function recordInstalledPackage(pack, version, previousVersion, files)
    local local_ = loadLocalPackages()
    local entry = { version = version }
    if previousVersion then
        entry.previousVersion = previousVersion
    end
    if files then
        entry.files = files
    end
    local_[pack] = entry
    localCache = local_
    writeLocalFile(local_)
end

local function getInstalledPackage(pack)
    local local_ = loadLocalPackages()
    return local_[pack]
end

local function compareVersions(a, b)
    a = tostring(a)
    b = tostring(b)

    local function toSegments(v)
        local segs = {}
        for s in v:gmatch("[^%.]+") do
            segs[#segs + 1] = s
        end
        return segs
    end

    local segA = toSegments(a)
    local segB = toSegments(b)

    for i = 1, math.max(#segA, #segB) do
        local sa = segA[i]
        local sb = segB[i]
        if sa == nil then
            return -1
        end
        if sb == nil then
            return 1
        end

        local na = tonumber(sa)
        local nb = tonumber(sb)
        if na and nb then
            if na ~= nb then
                return na < nb and -1 or 1
            end
        else
            if sa ~= sb then
                return sa < sb and -1 or 1
            end
        end
    end

    return 0
end

-- Actually goes and fetches every masterlist.json
local function syncMasterlists()
    local repos = loadRepos()
    if #repos == 0 then
        io.write("No repositories registered. Use 'kpkg repo add <owner/repo>' first.\n")
        return false
    end

    io.write("Syncing...\n")

    local list = {}
    local anyFailed = false
    for _, r in ipairs(repos) do
        local repoName = type(r) == "table" and (r.repo or r[1]) or r
        if repoName then
            io.write("Fetching masterlist from " .. repoName .. " repo\n")
            local content, err = getContent(rawUrl(repoName, "masterlist.json"))
            if not content then
                io.stderr:write("Could not fetch masterlist.json from " .. repoName ..
                    ": " .. tostring(err) .. "\n")
                anyFailed = true
            else
                local ok, decoded = pcall(json.decode, content)
                if not ok or type(decoded) ~= "table" then
                    io.stderr:write("Malformed masterlist.json in " .. repoName .. "\n")
                    anyFailed = true
                else
                    list[#list + 1] = { repo = repoName, masterlist = decoded }
                end
            end
        end
    end

    if not writeListFile(list) then
        return false
    end

    listCache = list
    io.write("Sync complete.\n")
    return not anyFailed
end

-- probably should sync if its bad
local function loadMasterlists()
    if listCache then
        return listCache
    end

    local list, err = readListFile()
    if not list then
        if not getInternet() then
            return {}
        end

        if not syncMasterlists() then
            return listCache or {}
        end
        return listCache or {}
    end

    listCache = list
    return list
end

local function getMasterlist(repo)
    local list = loadMasterlists()
    for _, entry in ipairs(list) do
        if entry.repo == repo then
            return entry.masterlist
        end
    end
    return nil, "no cached masterlist for " .. repo .. " (try 'kpkg sync')"
end

-- package.json
local getPackageInfo = cached(function(key)
    -- repo::package
    local repo, pack = key:match("^(.-)::(.+)$")
    local content, err = getContent(rawUrl(repo, pack .. ".json"))
    if not content then
        return nil, err or ("could not fetch " .. pack .. ".json")
    end

    local ok, decoded = pcall(json.decode, content)
    if not ok or type(decoded) ~= "table" then
        return nil, "malformed " .. pack .. ".json in " .. repo
    end
    return decoded
end)

-- Deals with masterlist entry
local function normalizeMasterlist(list)
    local entries = {}
    local isArray = (list[1] ~= nil)
    if isArray then
        for _, item in ipairs(list) do
            if type(item) == "table" and item.name then
                entries[#entries + 1] = { name = item.name, description = item.description or "" }
            end
        end
    else
        for name, desc in pairs(list) do
            if type(desc) == "string" then
                entries[#entries + 1] = { name = name, description = desc }
            elseif type(desc) == "table" then
                entries[#entries + 1] = { name = name, description = desc.description or "" }
            end
        end
    end
    return entries
end

-- Search. Hey look its faster
local function findPackage(pack)
    for _, r in ipairs(loadRepos()) do
        local repoName = type(r) == "table" and (r.repo or r[1]) or r
        if repoName then
            local list, err = getMasterlist(repoName)

            if not list then
                io.stderr:write("Warning: could not read masterlist.json from " ..
                    repoName .. ": " .. tostring(err) .. "\n")
            else
                for _, e in ipairs(normalizeMasterlist(list)) do
                    if e.name == pack then
                        local info, infoErr = getPackageInfo(repoName .. "::" .. pack)
                        if not info then
                            io.stderr:write("Error reading metadata for '" ..
                                pack .. "' from " .. repoName .. ": " ..
                                tostring(infoErr) .. "\n")
                        end
                        return info, info and repoName or nil
                    end
                end
            end
        end
    end
end

-- List

local function listPackages(filter)
    filter = filter or false
    if filter then
        filter = string.lower(filter)
    end

    local repos = loadRepos()
    if #repos == 0 then
        io.write("No repositories registered. Use 'kpkg repo add <owner/repo>' first.\n")
        return
    end

    local packages = {}
    for _, r in ipairs(repos) do
        local repoName = type(r) == "table" and (r.repo or r[1]) or r
        if repoName then
            local list, err = getMasterlist(repoName)
            if list then
                local entries = normalizeMasterlist(list)
                for _, e in ipairs(entries) do
                    table.insert(packages, e)
                end
            else
                io.stderr:write("Could not read masterlist.json from " .. repoName ..
                    ": " .. tostring(err) .. "\n")
            end
        end
    end

    if filter then
        local filtered = {}
        for _, e in ipairs(packages) do
            if string.find(string.lower(e.name), filter, 1, true) then
                table.insert(filtered, e)
            end
        end
        packages = filtered
    end

    table.sort(packages, function(a, b) return compare(a.name, b.name) end)

    if #packages == 0 then
        io.write("No package matching specified filter found.\n")
        return
    end

    io.write("\n--Available packages--\n")
    for _, e in ipairs(packages) do
        local installed = getInstalledPackage(string.lower(e.name))
        local tag = installed and " [Installed]" or ""
        if e.description and #e.description > 0 then
            io.write(e.name .. tag .. " - " .. e.description .. "\n")
        else
            io.write(e.name .. tag .. "\n")
        end
    end
end

local function humanSize(bytes)
    if type(bytes) ~= "number" then
        return "unknown"
    end
    if bytes >= 1024 * 1024 then
        return string.format("%.2fMiB", bytes / (1024 * 1024))
    elseif bytes >= 1024 then
        return string.format("%.2fKiB", bytes / 1024)
    else
        return tostring(bytes) .. "B"
    end
end

-- Give me more info oppm
local function provideInfo(pack)
    if not pack then
        printUsage()
        return
    end
    pack = string.lower(pack)
    local info, repo = findPackage(pack)
    if not info then
        io.write("Package does not exist\n")
        return
    end

    local installed = getInstalledPackage(pack)
    io.write("--Information about package '" .. pack .. "'--\n")
    io.write("Repository: " .. tostring(repo) .. "\n")
    if info.version then
        local tag = installed and (" [Installed: " .. tostring(installed.version) .. "]") or ""
        io.write("Version: " .. tostring(info.version) .. tag .. "\n")
    end
    if info.versions and type(info.versions) == "table" and #info.versions > 0 then
        io.write("Available versions: " .. table.concat(info.versions, ", ") .. "\n")
    end
    if info.description and #tostring(info.description) > 0 then
        io.write("Description: " .. tostring(info.description) .. "\n")
    end
    io.write("Size: " .. humanSize(info.size) .. "\n")

    if info.dependencies and type(info.dependencies) == "table" then
        local depCount = 0
        local depNames = {}
        for k, v in pairs(info.dependencies) do
            depCount = depCount + 1
            if type(k) == "number" then
                depNames[#depNames + 1] = tostring(v)
            else
                depNames[#depNames + 1] = tostring(k)
            end
        end

        if depCount > 0 then
            io.write("Dependencies: " .. table.concat(depNames, ", ") .. "\n")
        else
            io.write("Dependencies: none\n")
        end
    else
        io.write("Dependencies: none\n")
    end

    if info.contents and type(info.contents) == "table" then
        local c = 0
        for _ in pairs(info.contents) do c = c + 1 end
        io.write("Files in archive: " .. tostring(c) .. "\n")
    end

    if info["install-msg"] ~= nil and tostring(info["install-msg"]) ~= "" then
        io.write("Install message: " .. tostring(info["install-msg"]) .. "\n")
    end
end

-- "<package>-<version>.tar" because urls HATE period its 1-2-3 not 1.2.3
local function urlSafeVersion(version)
    return (tostring(version):gsub("%.", "-"))
end

local function tarName(pack, version)
    return pack .. "-" .. urlSafeVersion(version) .. ".tar"
end

-- What do we want?
local function resolveVersion(info, wanted)
    if not wanted then
        if not info.version then
            return nil, "package has no version information"
        end
        return info.version
    end

    if info.version and tostring(info.version) == tostring(wanted) then
        return info.version
    end

    if info.versions and type(info.versions) == "table" then
        for _, v in ipairs(info.versions) do
            if tostring(v) == tostring(wanted) then
                return v
            end
        end
    end

    return nil, "version '" .. tostring(wanted) .. "' does not exist for this package"
end


local function collectFiles(info, extracted)
    local files = {}
    local seen = {}
    if info and type(info.contents) == "table" then
        for _, item in ipairs(info.contents) do
            local rel = libtar.normalizeEntry(tostring(item))
            if rel ~= "" and not seen[rel] then
                seen[rel] = true
                files[#files + 1] = rel
            end
        end
    end

    for _, rel in ipairs(extracted or {}) do
        local clean = libtar.normalizeEntry(rel)
        if clean ~= "" and not seen[clean] then
            seen[clean] = true
            files[#files + 1] = clean
        end
    end
    return files
end

-- For now I just download
local function installPackage(pack, seen, wantedVersion, skipConfirm, allowDowngrade)
    if not pack then
        printUsage()
        return
    end
    pack = string.lower(pack)

    seen = seen or {}
    if seen[pack] then
        return true
    end
    seen[pack] = true

    local messageStart = #installMessages + 1

    local info, repo = findPackage(pack)
    if not info then
        io.write("Package '" .. pack .. "' does not exist\n")
        return false
    end

    local version, verErr = resolveVersion(info, wantedVersion)
    if not version then
        io.stderr:write("Cannot install '" .. pack .. "': " .. tostring(verErr) .. "\n")
        return false
    end

    local installed = getInstalledPackage(pack)
    local previousVersion = installed and installed.version or nil
    local forceFiles = options.f or installed ~= nil

    if not fs.exists(STAGING_DIR) then
        local ok, err = libtar.ensureParents(fs.concat(STAGING_DIR, "placeholder"))
        if not ok then
            io.stderr:write("Cannot create staging directory: " .. tostring(err) .. "\n")
            return false
        end
    end

    local destPath = fs.concat(STAGING_DIR, tarName(pack, version))

    if fs.exists(destPath) then
        fs.remove(destPath)
    end

    -- Dependencies
    if info.dependencies and type(info.dependencies) == "table" then
        for k, v in pairs(info.dependencies) do
            local depName = type(k) == "number" and v or k
            depName = string.lower(tostring(depName))
            if not seen[depName] then
                io.write("Resolving dependency '" .. depName .. "' for '" .. pack .. "'...\n")
                local ok = installPackage(depName, seen)
                if not ok then
                    io.write("Failed to install dependency '" .. depName .. "'. Aborting install of '" ..
                        pack .. "'.\n")
                    return false
                end
            end
        end
    end

    local tarUrl = rawUrl(repo, tarName(pack, version))
    io.write("Downloading " .. pack .. " " .. tostring(version) .. " (" .. humanSize(info.size) ..
        ") to " .. destPath .. "...\n")
    local ok, err = wget(tarUrl, destPath)
    if not ok then
        io.stderr:write("Error downloading package '" .. pack .. "': " .. tostring(err) .. "\n")
        return false
    end

    local extracted, unpackErr = libtar.unpackTar(destPath, INSTALL_ROOT, forceFiles)
    if not extracted then
        io.stderr:write("Error unpacking package '" .. pack .. "': " .. tostring(unpackErr) .. "\n")
        return false
    end

    if REMOVE_STAGING then
        local removed, err = fs.remove(destPath)
        if not removed then
            io.stderr:write("Warning: could not remove staged archive: " ..
                tostring(err) .. "\n")
        end
    else
        io.write("Keeping staged archive: " .. destPath .. "\n")
    end

    io.write("Successfully installed package '" .. pack .. "' " .. tostring(version) ..
        " into " .. INSTALL_ROOT .. "\n")
    recordInstalledPackage(pack, version, previousVersion, collectFiles(info, extracted))

    local installMsg = info["install-msg"]
    if installMsg ~= nil and tostring(installMsg) ~= "" then
        table.insert(installMessages, messageStart,
            pack .. " install-msg:\n" .. tostring(installMsg))
    end

    return true
end

local function uninstallPackage(pack)
    if not pack then
        printUsage()
        return false
    end
    pack = string.lower(pack)

    local installed = getInstalledPackage(pack)
    if not installed then
        io.write("Package '" .. pack .. "' is not installed\n")
        return false
    end

    local files = installed.files
    if not files then
        local ok, info = pcall(findPackage, pack)
        files = ok and info and collectFiles(info) or {}
    end

    table.sort(files, function(a, b)
        local _, depthA = tostring(a):gsub("/", "")
        local _, depthB = tostring(b):gsub("/", "")
        if depthA ~= depthB then return depthA > depthB end
        return tostring(a) > tostring(b)
    end)

    local directories = {}
    for _, rel in ipairs(files) do
        local clean = libtar.normalizeEntry(tostring(rel))
        if clean ~= "" then
            local path = fs.concat(INSTALL_ROOT, clean)
            if fs.exists(path) and not fs.isDirectory(path) then
                local ok, reason = fs.remove(path)
                if not ok then
                    io.stderr:write("Could not remove " .. path .. ": " .. tostring(reason) .. "\n")
                else
                    io.write("Removed " .. path .. "\n")
                end
            elseif clean:sub(-1) == "/" or (fs.exists(path) and fs.isDirectory(path)) then
                directories[#directories + 1] = path
            end
        end
    end

    -- Should probably only remove if empty lol
    table.sort(directories, function(a, b)
        return #a > #b
    end)

    for _, path in ipairs(directories) do
        if fs.exists(path) and fs.isDirectory(path) then
            local entries = fs.list(path)
            local empty = entries and entries() == nil

            if empty then
                local ok, reason = fs.remove(path)

                if not ok then
                    io.stderr:write("Could not remove directory " .. path .. ": " .. tostring(reason) .. "\n")
                else
                    io.write("Removed directory " .. path .. "\n")
                end
            end
        end
    end

    local local_ = loadLocalPackages()
    local_[pack] = nil
    localCache = local_
    writeLocalFile(local_)

    io.write("Successfully uninstalled package '" .. pack .. "'\n")
    return true
end

local function updatePackage(pack)
    pack = string.lower(pack)
    local installed = getInstalledPackage(pack)
    if not installed or not installed.version then
        io.write("Package '" .. pack .. "' is not installed\n")
        return false
    end

    local info = findPackage(pack)
    if not info then
        io.write("Package '" .. pack .. "' does not exist\n")
        return false
    end

    local latest, verErr = resolveVersion(info, nil)
    if not latest then
        io.stderr:write("Cannot update '" .. pack .. "': " .. tostring(verErr) .. "\n")
        return false
    end

    if compareVersions(latest, installed.version) <= 0 then
        io.write("Package '" .. pack .. "' is already up to date (" ..
            tostring(installed.version) .. ")\n")
        return true
    end

    io.write("Updating '" .. pack .. "' from " .. tostring(installed.version) ..
        " to " .. tostring(latest) .. "\n")
    return installPackage(pack, nil, nil, true, true)
end

local function updateAllPackages()
    local local_ = loadLocalPackages()
    local names = {}
    for name in pairs(local_) do
        names[#names + 1] = name
    end
    table.sort(names, compare)

    if #names == 0 then
        io.write("No packages are installed\n")
        return
    end

    local anyUpdated = false
    for _, pack in ipairs(names) do
        local installed = local_[pack]
        local info = findPackage(pack)
        if info then
            local latest = resolveVersion(info, nil)
            if latest and compareVersions(latest, installed.version) > 0 then
                anyUpdated = true
                io.write("Updating '" .. pack .. "' from " .. tostring(installed.version) ..
                    " to " .. tostring(latest) .. "\n")
                installPackage(pack, nil, nil, true, true)
            end
        end
    end

    if not anyUpdated then
        io.write("No updates are available\n")
    end
end

local function updateCommand(args)
    if not getInternet() then return end

    if #args == 0 then
        updateAllPackages()
    else
        for _, pack in ipairs(args) do
            updatePackage(pack)
        end
    end
end

-- May be broken as I cant be arsed to test multi-repo right now
local function repoCommand(args)
    local sub = args[1]
    if sub == "add" then
        local repo = args[2]
        if not repo then
            io.write("Usage: kpkg repo add <owner/repo>\n")
            return
        end

        local repos = loadRepos()
        for _, r in ipairs(repos) do
            local repoName = type(r) == "table" and (r.repo or r[1]) or r
            if repoName == repo then
                io.write("Repository " .. repo .. " is already registered\n")
                return
            end
        end

        io.write("Fetching masterlist from " .. repo .. " repo\n")
        local content, err = getContent(rawUrl(repo, "masterlist.json"))
        if not content then
            io.stderr:write("Repository " .. repo .. " does not contain a valid masterlist.json: " ..
                tostring(err) .. "\n")
            return
        end

        local ok, decoded = pcall(json.decode, content)
        if not ok or type(decoded) ~= "table" then
            io.stderr:write("Repository " .. repo .. " does not contain a valid masterlist.json\n")
            return
        end

        table.insert(repos, repo)
        if saveRepos(repos) then
            io.write("Successfully registered repository " .. repo .. "\n")
            local list = readListFile() or {}
            list[#list + 1] = { repo = repo, masterlist = decoded }
            writeListFile(list)
            listCache = list
        end
    elseif sub == "remove" then
        local repo = args[2]
        if not repo then
            io.write("Usage: kpkg repo remove <owner/repo>\n")
            return
        end

        local repos = loadRepos()
        local newRepos = {}
        local found = false
        for _, r in ipairs(repos) do
            local repoName = type(r) == "table" and (r.repo or r[1]) or r
            if repoName == repo then
                found = true
            else
                table.insert(newRepos, r)
            end
        end

        if not found then
            io.stderr:write("Repository " .. repo .. " is not registered\n")
            return
        end

        if saveRepos(newRepos) then
            io.write("Successfully unregistered repository " .. repo .. "\n")
            local list = readListFile()
            if list then
                local newList = {}
                for _, entry in ipairs(list) do
                    if entry.repo ~= repo then
                        newList[#newList + 1] = entry
                    end
                end
                writeListFile(newList)
                listCache = newList
            end
        end
    elseif sub == "list" then
        local repos = loadRepos()
        if #repos == 0 then
            io.write("No repositories registered.\n")
            return
        end
        io.write("--Registered repositories--\n")
        for _, r in ipairs(repos) do
            local repoName = type(r) == "table" and (r.repo or r[1]) or r
            io.write(tostring(repoName) .. "\n")
        end
    else
        io.write("Usage: kpkg repo <add|remove|list> [owner/repo]\n")
    end
end

local function finishCommand()
    for _, message in ipairs(installMessages) do
        io.write(message .. "\n")
    end
    installMessages = {}
    io.write("\nFinished\n")
end

io.write("kpkg V" .. kpkg_ver .. "\n")

-- Getopt

local cliArgs = { ... }

local command = nil
local cmdIdx = nil
local skipNext = false
for i = 1, #cliArgs do
    if skipNext then
        skipNext = false
    elseif cliArgs[i] == "--install-root" or cliArgs[i] == "-R" then
        skipNext = true
    elseif cliArgs[i]:sub(1, 1) ~= "-" then
        command = cliArgs[i]
        cmdIdx = i
        break
    end
end

local optArgs = {}
for i = 1, #cliArgs do
    if i ~= cmdIdx then
        optArgs[#optArgs + 1] = cliArgs[i]
    end
end

local optstring = "fHnv:R:"
local longopts = { ["help"] = "H", ["nocache"] = "n", ["version"] = "v", ["install-root"] = "R" }

local remaining = {}
for opt, val in getopt(optArgs, optstring, longopts) do
    if opt == "f" then
        options.f = true
    elseif opt == "H" then
        printUsage()
        return
    elseif opt == "n" then
        options.nocache = true
    elseif opt == "v" then
        options.v = val
    elseif opt == "R" then
        if val and val ~= "" then
            INSTALL_ROOT = val
        end
    elseif opt == "?" then
        io.stderr:write("kpkg: unrecognized option '" .. tostring(val) .. "'\n")
        printUsage()
        return
    elseif opt == ":" then
        io.stderr:write("kpkg: option '" .. tostring(val) .. "' requires an argument\n")
        printUsage()
        return
    end
end

-- Positional stuff
local positional = {}
for _, a in ipairs(optArgs) do
    if a:sub(1, 1) ~= "-" then
        table.insert(positional, a)
    end
end

loadKpkgCfg()

if command == "list" then
    if not getInternet() then return end
    listPackages(positional[1])
elseif command == "info" then
    if not getInternet() then return end
    provideInfo(positional[1])
elseif command == "install" then
    if not getInternet() then return end
    if #positional == 0 then
        printUsage()
        return
    end

    for _, pack in ipairs(positional) do
        installPackage(pack, nil, options.v or nil)
    end

    finishCommand()
elseif command == "uninstall" then
    if #positional == 0 then
        printUsage()
        return
    end

    for _, pack in ipairs(positional) do
        uninstallPackage(pack)
    end

    finishCommand()
elseif command == "repo" then
    if positional[1] == "list" then
        repoCommand(positional)
    else
        if not getInternet() then return end
        repoCommand(positional)
    end
elseif command == "sync" then
    if not getInternet() then return end
    syncMasterlists()
elseif command == "update" then
    updateCommand(positional)
    finishCommand()
else
    printUsage()
    return
end
