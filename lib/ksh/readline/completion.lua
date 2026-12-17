-- /lib/ksh/readline/completion.lua
-- Slightly better tab completion than openOS
-- In the future programmable?

local filesystem = require("filesystem")
local text = require("text")
local unicode = require("unicode")

local getenv = getenv or (polaris.env and polaris.env.current and polaris.env.current().getenv)
	or function() return nil end

local completion = {}

local registryPath = "/lib/ksh/readline/registry.lua"
local registry = {}

local function load()
	local ok, result = pcall(dofile, registryPath)
	if ok and type(result) == "table" then
		registry = result
	end
end

load()

function completion.reload()
	load()
end

function completion.complete(buf, pos, cycle)
	local prefix = table.concat(buf, "", 1, pos)
	local current = prefix:match("[^%s]*$") or ""
	local before = prefix:sub(1, #prefix - #current)

	-- Quick speed
	if cycle.applied == prefix and cycle.list then
		local list = cycle.list
		local n = #list
		if n == 0 then return nil end
		cycle.idx = cycle.idx % n + 1

		local word = list[cycle.idx]
		local start = pos - unicode.len(current)
		for i = 1, unicode.len(current) do table.remove(buf, start + 1) end
		for i = 1, unicode.len(word) do table.insert(buf, start + i, unicode.sub(word, i, i)) end

		cycle.applied = before .. word
		return start + unicode.len(word)
	end

	-- May be a faster way to do this?
	local tokens = text.tokenize(before)
	if not tokens then
		cycle.list = nil
		return nil
	end

	local n = #tokens
	local kind
	if n == 0 then
		kind = "command"
	else
		local cmd = tokens[1]:match("[^/]+$") or tokens[1]
		local spec = registry[cmd]
		if type(spec) == "string" then
			kind = spec
		elseif type(spec) == "table" then
			kind = spec[n] or spec[0]
		end
	end

	if kind ~= "file" and kind ~= "folder" and kind ~= "command" and kind ~= "path" then
		cycle.list = nil
		return nil
	end

	local dir, base
	if current:find("/", 1, true) then
		dir = current:match("^(.*/)[^/]*$")
		base = current:match("[^/]*$")
	else
		dir = ""
		base = current
	end

	local showHidden = base:sub(1, 1) == "."
	local list = {}
	local seen = {}
	local function add(name)
		if name ~= "." and name ~= ".." and not seen[name]
			and (showHidden or name:sub(1, 1) ~= ".")
			and name:sub(1, #base) == base then
			seen[name] = true
			list[#list + 1] = dir .. name
		end
	end

	-- Yay command completion
	if kind == "command" and dir == "" then
		for name in pairs(registry) do
			if type(name) == "string" then add(name) end
		end

		for d in (getenv("PATH") or "/usr/bin:/bin:/sbin"):gmatch("[^:]+") do
			for entry in filesystem.list(d) do
				local cmd = entry:match("^(.+)%.lua$")
				if cmd then add(cmd) end
			end
		end
	else
		local search
		if dir == "" then
			search = getenv("PWD") or "/"
		elseif dir:sub(1, 1) == "/" then
			search = dir
		else
			search = filesystem.concat(getenv("PWD") or "/", dir)
		end

		for entry in filesystem.list(search) do
			local isDir = entry:sub(-1) == "/"
			local include = true
			if kind == "folder" then
				include = isDir
			elseif kind == "file" then
				include = not isDir
			end

			if include then
				add(isDir and entry:sub(1, -2) or entry)
			end
		end
	end

	cycle.list = list
	cycle.idx = 0
	local word = list[1]
	if not word then return nil end
	cycle.idx = 1

	local start = pos - unicode.len(current)
	for i = 1, unicode.len(current) do table.remove(buf, start + 1) end
	for i = 1, unicode.len(word) do table.insert(buf, start + i, unicode.sub(word, i, i)) end
	cycle.applied = before .. word
	return start + unicode.len(word)
end

return completion
