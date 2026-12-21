-- /lib/json.lua
-- Give me json
-- This is not great (unicode anyone?) and I honestly may replace with a json lib
-- But I quickly wrote it because full json lib is HUGE and uneccessary
local json = {}

function json.decode(str)
    local pos = 1
    local len = #str

    local function skipWhitespace()
        while pos <= len do
            local c = str:sub(pos, pos)
            if c == " " or c == "\t" or c == "\n" or c == "\r" then
                pos = pos + 1
            else
                break
            end
        end
    end

    local parseValue
    local function parseString()
        pos = pos + 1
        local buf = {}
        while pos <= len do
            local c = str:sub(pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(buf)
            elseif c == "\\" then
                local nxt = str:sub(pos + 1, pos + 1)

                -- Horrible.
                if nxt == "n" then
                    buf[#buf + 1] = "\n"
                elseif nxt == "t" then
                    buf[#buf + 1] = "\t"
                elseif nxt == "r" then
                    buf[#buf + 1] = "\r"
                elseif nxt == "b" then
                    buf[#buf + 1] = "\b"
                elseif nxt == "f" then
                    buf[#buf + 1] = "\f"
                elseif nxt == '"' then
                    buf[#buf + 1] = '"'
                elseif nxt == "\\" then
                    buf[#buf + 1] = "\\"
                elseif nxt == "/" then
                    buf[#buf + 1] = "/"
                elseif nxt == "u" then
                    local hex = str:sub(pos + 2, pos + 5)
                    local code = tonumber(hex, 16) or 63
                    if code < 128 then
                        buf[#buf + 1] = string.char(code)
                    else
                        -- What the hell is a BMP
                        if code < 0x800 then
                            buf[#buf + 1] = string.char(
                                0xC0 + math.floor(code / 0x40),
                                0x80 + (code % 0x40))
                        else
                            buf[#buf + 1] = string.char(
                                0xE0 + math.floor(code / 0x1000),
                                0x80 + (math.floor(code / 0x40) % 0x40),
                                0x80 + (code % 0x40))
                        end
                    end
                    pos = pos + 4
                else
                    buf[#buf + 1] = nxt
                end
                pos = pos + 2
            else
                buf[#buf + 1] = c
                pos = pos + 1
            end
        end
        error("json: unterminated string")
    end

    local function parseNumber()
        local startPos = pos
        while pos <= len and str:sub(pos, pos):match("[%d%+%-%.eE]") do
            pos = pos + 1
        end

        local numStr = str:sub(startPos, pos - 1)
        return tonumber(numStr)
    end

    -- This is why
    local function parseArray()
        pos = pos + 1 -- skip [
        local arr = {}
        skipWhitespace()
        if str:sub(pos, pos) == "]" then
            pos = pos + 1
            return arr
        end

        while true do
            skipWhitespace()
            arr[#arr + 1] = parseValue()
            skipWhitespace()

            local c = str:sub(pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "]" then
                pos = pos + 1
                break
            else
                error("json: expected ',' or ']' in array")
            end
        end
        return arr
    end

    local function parseObject()
        pos = pos + 1 -- skip {
        local obj = {}
        skipWhitespace()
        if str:sub(pos, pos) == "}" then
            pos = pos + 1
            return obj
        end

        while true do
            skipWhitespace()
            if str:sub(pos, pos) ~= '"' then
                error("json: expected string key in object")
            end
            local key = parseString()
            skipWhitespace()
            if str:sub(pos, pos) ~= ":" then
                error("json: expected ':' after key")
            end
            pos = pos + 1
            skipWhitespace()
            obj[key] = parseValue()
            skipWhitespace()
            local c = str:sub(pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "}" then
                pos = pos + 1
                break
            else
                error("json: expected ',' or '}' in object")
            end
        end
        return obj
    end

    parseValue = function()
        skipWhitespace()
        local c = str:sub(pos, pos)
        if c == '"' then
            return parseString()
        elseif c == "{" then
            return parseObject()
        elseif c == "[" then
            return parseArray()
        elseif c == "t" and str:sub(pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif c == "f" and str:sub(pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif c == "n" and str:sub(pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        elseif c:match("[%d%+%-]") then
            return parseNumber()
        else
            error("json: unexpected character '" .. c .. "' at position " .. pos)
        end
    end

    skipWhitespace()
    local result = parseValue()
    return result
end

-- json.encode so we can store stuff locally

local function jsonEncodeString(s)
    local buf = { '"' }
    for i = 1, #s do
        local c = s:sub(i, i)
        local b = c:byte()
        if c == '"' then
            buf[#buf + 1] = '\\"'
        elseif c == "\\" then
            buf[#buf + 1] = "\\\\"
        elseif c == "\n" then
            buf[#buf + 1] = "\\n"
        elseif c == "\r" then
            buf[#buf + 1] = "\\r"
        elseif c == "\t" then
            buf[#buf + 1] = "\\t"
        elseif b < 0x20 then
            buf[#buf + 1] = string.format("\\u%04x", b)
        else
            buf[#buf + 1] = c
        end
    end
    buf[#buf + 1] = '"'
    return table.concat(buf)
end

local jsonEncodeValue

local function jsonEncodeArray(t)
    local parts = {}
    for i = 1, #t do
        parts[#parts + 1] = jsonEncodeValue(t[i])
    end
    return "[" .. table.concat(parts, ",") .. "]"
end

local function jsonEncodeObject(t)
    local parts = {}
    for k, v in pairs(t) do
        parts[#parts + 1] = jsonEncodeString(tostring(k)) .. ":" .. jsonEncodeValue(v)
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

jsonEncodeValue = function(v)
    local vt = type(v)
    if vt == "string" then
        return jsonEncodeString(v)
    elseif vt == "number" then
        return tostring(v)
    elseif vt == "boolean" then
        return v and "true" or "false"
    elseif vt == "table" then
        if v[1] ~= nil or next(v) == nil then
            return jsonEncodeArray(v)
        end
        return jsonEncodeObject(v)
    else
        return "null"
    end
end

function json.encode(v)
    return jsonEncodeValue(v)
end

return json
