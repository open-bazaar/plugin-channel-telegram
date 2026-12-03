-- JSON type checks and small string helpers.
local bcn = require "bcn"

local values = {}

values.EMPTY = {}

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
	return bcn.json.is_array(v)
end

function values.map(v)
	return type(v) == "table" and not bcn.json.is_array(v)
end

-- truthy checks whether a JSON value is non-empty and non-zero.
function values.truthy(v)
	if values.null(v) or v == false or v == "" or v == 0 then
		return false
	end
	if type(v) == "table" then
		return next(v) ~= nil
	end
	return true
end

-- integer parses an optional sign and decimal digits.
function values.integer(text)
	if type(text) ~= "string" then
		return nil
	end
	local digits = bcn.text.trim(text):match "^([+-]?%d+)$"
	return digits and math.tointeger(tonumber(digits, 10))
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

-- length is len(s) in characters.
function values.length(s)
	return utf8.len(s) or #s
end

-- prefix is s[:n] in characters.
function values.prefix(s, n)
	if #s <= n then
		return s
	end
	if not utf8.len(s) then
		return s:sub(1, n)
	end
	local stop = utf8.offset(s, n + 1)
	return stop and s:sub(1, stop - 1) or s
end

return values
