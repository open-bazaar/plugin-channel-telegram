-- JSON type checks and string helpers.
local bcn = require "bcn"

local values = {}

values.EMPTY = {}

local ARRAY = getmetatable(bcn.json.array())

function values.null(v)
	return v == nil or v == bcn.json.null
end

function values.int(v)
	return math.type(v) == "integer"
end

function values.number(v)
	return type(v) == "number"
end

function values.str(v)
	return type(v) == "string"
end

function values.list(v)
	return type(v) == "table" and getmetatable(v) == ARRAY
end

function values.map(v)
	return type(v) == "table" and getmetatable(v) ~= ARRAY
end

-- truthy is Python's bool(v) for a JSON value.
function values.truthy(v)
	if values.null(v) or v == false or v == "" or v == 0 then
		return false
	end
	if type(v) == "table" then
		return next(v) ~= nil
	end
	return true
end

-- integer is Python's int(text): an optional sign and decimal digits.
function values.integer(text)
	if type(text) ~= "string" then
		return nil
	end
	local digits = text:match "^[%s\28-\31]*([+-]?%d+)[%s\28-\31]*$"
	return digits and math.tointeger(tonumber(digits, 10))
end

local function is_space_byte(b)
	return b == 32 or (b >= 9 and b <= 13) or (b >= 28 and b <= 31)
end

function values.is_blank(s)
	return s:find("[^%s\28-\31]") == nil
end

function values.strip(s)
	local n = #s
	if n == 0 then
		return ""
	end
	local i = 1
	while i <= n and is_space_byte(s:byte(i)) do
		i = i + 1
	end
	if i > n then
		return ""
	end
	local j = n
	while j > i and is_space_byte(s:byte(j)) do
		j = j - 1
	end
	if i == 1 and j == n then
		return s
	end
	return s:sub(i, j)
end

-- strip_newlines trims leading and trailing '\n' bytes.
function values.strip_newlines(s)
	local n = #s
	local i = 1
	while i <= n and s:byte(i) == 10 do
		i = i + 1
	end
	if i > n then
		return ""
	end
	local j = n
	while j > i and s:byte(j) == 10 do
		j = j - 1
	end
	if i == 1 and j == n then
		return s
	end
	return s:sub(i, j)
end

function values.starts(s, prefix)
	return s:find(prefix, 1, true) == 1
end

-- splitlines is Python's str.splitlines().
function values.splitlines(s)
	local lines, i, start, n = {}, 1, 1, #s
	while i <= n do
		local c, width = s:byte(i), 0
		if c == 10 or c == 11 or c == 12 or c == 28 or c == 29 or c == 30 then
			width = 1
		elseif c == 13 then
			width = s:byte(i + 1) == 10 and 2 or 1
		elseif c == 0xC2 and s:byte(i + 1) == 0x85 then
			width = 2
		elseif c == 0xE2 and s:byte(i + 1) == 0x80 and (s:byte(i + 2) == 0xA8 or s:byte(i + 2) == 0xA9) then
			width = 3
		end
		if width > 0 then
			lines[#lines + 1] = s:sub(start, i - 1)
			i = i + width
			start = i
		else
			i = i + 1
		end
	end
	if start <= n then
		lines[#lines + 1] = s:sub(start)
	end
	return lines
end

-- count is s.count(sub).
function values.count(s, sub)
	local n, at = 0, 1
	while true do
		local first, last = s:find(sub, at, true)
		if not first then
			return n
		end
		n = n + 1
		at = last + 1
	end
end

function values.replace(s, old, new)
	if old == "" then
		return s
	end
	local first, last = s:find(old, 1, true)
	if not first then
		return s
	end
	local out, at = {}, 1
	while first do
		out[#out + 1] = s:sub(at, first - 1)
		out[#out + 1] = new
		at = last + 1
		first, last = s:find(old, at, true)
	end
	out[#out + 1] = s:sub(at)
	return table.concat(out)
end

-- rpartition is s.rpartition(sep): before, separator, after.
function values.rpartition(s, sep)
	local at
	local from = 1
	while true do
		local first = s:find(sep, from, true)
		if not first then
			break
		end
		at = first
		from = first + 1
	end
	if not at then
		return "", "", s
	end
	return s:sub(1, at - 1), sep, s:sub(at + #sep)
end

-- partition is s.partition(sep).
function values.partition(s, sep)
	local first = s:find(sep, 1, true)
	if not first then
		return s, "", ""
	end
	return s:sub(1, first - 1), sep, s:sub(first + #sep)
end

-- length is len(s) in characters.
function values.length(s)
	return utf8.len(s) or #s
end

-- prefix is s[:n] in characters.
function values.prefix(s, n)
	if not utf8.len(s) then
		return s:sub(1, n)
	end
	local stop = utf8.offset(s, n + 1)
	return stop and s:sub(1, stop - 1) or s
end

-- float is Python's repr of a float: the shortest form that reads back.
function values.float(v)
	if v ~= v then
		return "nan"
	elseif v == math.huge then
		return "inf"
	elseif v == -math.huge then
		return "-inf"
	end
	local text
	for digits = 1, 17 do
		text = string.format("%." .. (digits - 1) .. "e", v)
		if tonumber(text) == v then
			break
		end
	end
	local mantissa, exponent = text:match "^(-?[%d.]+)e([+-]%d+)$"
	local exp = tonumber(exponent)
	if exp >= -4 and exp < 16 then
		local significant = #mantissa:gsub("[-.]", "")
		local fixed = string.format("%." .. math.max(0, significant - 1 - exp) .. "f", v)
		if not fixed:find(".", 1, true) then
			fixed = fixed .. ".0"
		end
		return fixed
	end
	return string.format("%se%s%02d", mantissa, exp < 0 and "-" or "+", math.abs(exp))
end

local function by_string(a, b)
	return tostring(a) < tostring(b)
end

-- str is Python's str(v) for a JSON value; repr quotes strings inside containers.
local repr

function values.str_of(v)
	if type(v) == "string" then
		return v
	end
	return repr(v)
end

repr = function(v)
	if values.null(v) then
		return "None"
	elseif v == true then
		return "True"
	elseif v == false then
		return "False"
	elseif math.type(v) == "float" then
		return values.float(v)
	elseif type(v) == "number" then
		return tostring(v)
	elseif type(v) == "string" then
		local escaped = v:gsub("\\", "\\\\"):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
		if v:find("'", 1, true) and not v:find('"', 1, true) then
			return '"' .. escaped .. '"'
		end
		return "'" .. escaped:gsub("'", "\\'") .. "'"
	elseif values.list(v) then
		local items = {}
		for i = 1, #v do
			items[i] = repr(v[i])
		end
		return "[" .. table.concat(items, ", ") .. "]"
	elseif type(v) == "table" then
		local keys = {}
		for k in pairs(v) do
			keys[#keys + 1] = k
		end
		table.sort(keys, by_string)
		local items = {}
		for i, k in ipairs(keys) do
			items[i] = repr(k) .. ": " .. repr(v[k])
		end
		return "{" .. table.concat(items, ", ") .. "}"
	end
	return tostring(v)
end

values.repr = repr

return values
