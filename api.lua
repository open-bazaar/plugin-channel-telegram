-- Telegram Bot API transport, redaction, and identity/target helpers for Bazaar Compute 0.4 (Lua 5.5).

local task = require("bazaar.task")
local timers = require("bazaar.timers")
local json = require("bazaar.json")
local url = require("bazaar.url")
local okHttp, http = pcall(function()
  return require("bazaar.http")
end)
if not okHttp then
  http = nil
end

local M = {}

M.API_TIMEOUT_MS = 30000
M.FILE_TIMEOUT_MS = 60000
M.TYPING_TIMEOUT_MS = 10000
M.CALLBACK_TIMEOUT_MS = 10000
M.MAX_ERROR_DESCRIPTION = 256

local MAX_SAFE_INT = 9007199254740991 -- 2^53 - 1

local ARRAY_MT = getmetatable(json.array({}))

local ApiErrorMT = {
  __tostring = function(self)
    return self.message or "TelegramApiError"
  end,
}

local TransportErrorMT = {
  __tostring = function(self)
    return self.message or "TelegramTransportError"
  end,
}

function M.isNull(value)
  return value == nil or value == json.null
end

function M.trim(value)
  if M.isNull(value) then
    return ""
  end
  return (tostring(value):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.isFiniteNumber(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

function M.isInteger(value)
  if type(value) ~= "number" then
    return false
  end
  if math.type(value) == "integer" then
    return true
  end
  return M.isFiniteNumber(value) and math.floor(value) == value
end

function M.isSafeInteger(value)
  if not M.isInteger(value) then
    return false
  end
  if math.type(value) == "integer" then
    return true
  end
  return value >= -MAX_SAFE_INT and value <= MAX_SAFE_INT
end

function M.intToString(value)
  if type(value) == "number" then
    local i = math.tointeger(value)
    if i ~= nil then
      return tostring(i)
    end
  end
  return tostring(value)
end

function M.isArray(value)
  if type(value) ~= "table" then
    return false
  end
  local mt = getmetatable(value)
  if ARRAY_MT ~= nil and mt == ARRAY_MT then
    return true
  end
  if mt ~= nil then
    return false
  end
  local count = 0
  local maxIdx = 0
  for k in pairs(value) do
    if type(k) ~= "number" or math.type(k) ~= "integer" or k < 1 then
      return false
    end
    count = count + 1
    if k > maxIdx then
      maxIdx = k
    end
  end
  return count > 0 and maxIdx == count
end

function M.isPlainObject(value)
  if type(value) ~= "table" then
    return false
  end
  local mt = getmetatable(value)
  if mt ~= nil then
    return false
  end
  return not M.isArray(value)
end

function M.jsonArray(tbl)
  return json.array(tbl or {})
end

function M.clampDelayMs(ms)
  local maxDelay = M.isFiniteNumber(timers.maxDelayMs) and timers.maxDelayMs or 2147483647
  local num = tonumber(ms)
  if not M.isFiniteNumber(num) then
    return 0
  end
  local n = math.ceil(num)
  if n < 0 then
    return 0
  end
  if n > maxDelay then
    return math.floor(maxDelay)
  end
  return math.tointeger(n) or math.floor(n)
end

function M.replaceLiteral(str, needle, replacement)
  if type(str) ~= "string" or type(needle) ~= "string" or #needle == 0 then
    return str
  end
  local out = {}
  local start = 1
  local nlen = #needle
  while true do
    local idx = str:find(needle, start, true)
    if not idx then
      out[#out + 1] = str:sub(start)
      break
    end
    if idx > start then
      out[#out + 1] = str:sub(start, idx - 1)
    end
    out[#out + 1] = replacement
    start = idx + nlen
  end
  return table.concat(out)
end

-- Slice str to at most maxBytes UTF-8 bytes without splitting multi-byte UTF-8 codepoints.
function M.utf8ByteSlice(str, maxBytes)
  if type(str) ~= "string" or #str == 0 or not maxBytes or maxBytes <= 0 then
    return ""
  end
  if #str <= maxBytes then
    return str
  end
  local len = #str
  local i = 1
  local lastOk = 0
  while i <= len do
    local b = str:byte(i)
    local charBytes = 1
    if b < 0x80 then
      charBytes = 1
    elseif b >= 0xC2 and b <= 0xDF and i + 1 <= len then
      charBytes = 2
    elseif b >= 0xE0 and b <= 0xEF and i + 2 <= len then
      charBytes = 3
    elseif b >= 0xF0 and b <= 0xF4 and i + 3 <= len then
      charBytes = 4
    end
    if i + charBytes - 1 > maxBytes then
      break
    end
    i = i + charBytes
    lastOk = i - 1
  end
  return str:sub(1, lastOk)
end

-- Slice str to at most maxUnits UTF-16 code units without splitting UTF-8 characters or surrogate pairs.
function M.utf16Slice(str, maxUnits)
  if type(str) ~= "string" or #str == 0 or not maxUnits or maxUnits <= 0 then
    return ""
  end
  if not str:find("[\128-\255]") then
    if #str <= maxUnits then
      return str
    end
    return str:sub(1, maxUnits)
  end
  local units = 0
  local len = #str
  local i = 1
  local lastOk = 0
  while i <= len do
    local b = str:byte(i)
    local charBytes = 1
    local charUnits = 1
    if b < 0x80 then
      charBytes = 1
      charUnits = 1
    elseif b >= 0xC2 and b <= 0xDF and i + 1 <= len then
      charBytes = 2
      charUnits = 1
    elseif b >= 0xE0 and b <= 0xEF and i + 2 <= len then
      charBytes = 3
      charUnits = 1
    elseif b >= 0xF0 and b <= 0xF4 and i + 3 <= len then
      charBytes = 4
      charUnits = 2
    end
    if units + charUnits > maxUnits then
      break
    end
    units = units + charUnits
    i = i + charBytes
    lastOk = i - 1
  end
  return str:sub(1, lastOk)
end

function M.utf16Len(str)
  if type(str) ~= "string" or #str == 0 then
    return 0
  end
  if not str:find("[\128-\255]") then
    return #str
  end
  local n = 0
  local len = #str
  local i = 1
  while i <= len do
    local b = str:byte(i)
    if b < 0x80 then
      n = n + 1
      i = i + 1
    elseif b >= 0xC2 and b <= 0xDF and i + 1 <= len then
      n = n + 1
      i = i + 2
    elseif b >= 0xE0 and b <= 0xEF and i + 2 <= len then
      n = n + 1
      i = i + 3
    elseif b >= 0xF0 and b <= 0xF4 and i + 3 <= len then
      n = n + 2
      i = i + 4
    else
      n = n + 1
      i = i + 1
    end
  end
  return n
end

function M.redactSecret(text, token, maxLen)
  if maxLen == nil then
    maxLen = M.MAX_ERROR_DESCRIPTION
  end
  local s = M.isNull(text) and "" or tostring(text)
  if type(token) == "string" and #token > 0 then
    s = M.replaceLiteral(s, token, "<redacted>")
    local ok, encoded = pcall(url.encodeComponent, token)
    if ok and type(encoded) == "string" and #encoded > 0 then
      if encoded ~= token then
        s = M.replaceLiteral(s, encoded, "<redacted>")
      end
      local pct20 = encoded:gsub("%+", "%%20")
      if pct20 ~= encoded and pct20 ~= token then
        s = M.replaceLiteral(s, pct20, "<redacted>")
      end
    end
  end
  if maxLen > 0 and M.utf16Len(s) > maxLen then
    s = M.utf16Slice(s, maxLen)
  end
  return s
end

function M.newApiError(method, status, errorCode, description, retryAfter)
  local code = (not M.isNull(errorCode)) and errorCode or status
  local descStr = type(description) == "string" and description or ""
  local desc = #descStr > 0 and descStr or "unknown error"
  return setmetatable({
    name = "TelegramApiError",
    method = method,
    status = status,
    errorCode = errorCode,
    description = descStr,
    retryAfter = retryAfter,
    message = string.format("Telegram %s failed (%s): %s", tostring(method), tostring(code), desc),
  }, ApiErrorMT)
end

function M.isApiError(err)
  return type(err) == "table" and getmetatable(err) == ApiErrorMT
end

function M.newTransportError(method, errorType, detail, opts)
  opts = opts or {}
  local timedOut = opts.timedOut == true
  local aborted = opts.aborted == true
  local ambiguous = opts.ambiguous ~= false
  local detailStr = type(detail) == "string" and detail or ""
  local reason = #detailStr > 0 and (tostring(errorType) .. ": " .. detailStr) or tostring(errorType)
  return setmetatable({
    name = "TelegramTransportError",
    method = method,
    errorType = errorType,
    detail = detailStr,
    timedOut = timedOut,
    aborted = aborted,
    ambiguous = ambiguous,
    message = string.format("Telegram %s transport failed: %s", tostring(method), reason),
  }, TransportErrorMT)
end

function M.isTransportError(err)
  return type(err) == "table" and getmetatable(err) == TransportErrorMT
end

function M.errorMessage(err)
  if type(err) == "table" and type(err.message) == "string" then
    return err.message
  end
  return tostring(err)
end

function M.newAbortSignal()
  local signal = {
    aborted = false,
    listeners = {},
  }
  function signal:addListener(fn)
    if self.aborted then
      pcall(fn)
      return nil
    end
    self.listeners[fn] = true
    return fn
  end
  function signal:removeListener(fn)
    if fn then
      self.listeners[fn] = nil
    end
  end
  function signal:abort()
    if self.aborted then
      return
    end
    self.aborted = true
    local list = {}
    for fn in pairs(self.listeners) do
      list[#list + 1] = fn
    end
    self.listeners = {}
    for i = 1, #list do
      pcall(list[i])
    end
  end
  return signal
end

local function validateMethodResult(method, status, result)
  if method == "getMe" or method == "getFile" or method == "sendMessage" or method == "sendRichMessage" then
    if not M.isPlainObject(result) then
      error(M.newApiError(method, status, nil, "provider result is not an object", nil))
    end
    return result
  elseif method == "editMessageText" then
    if not M.isPlainObject(result) and result ~= true then
      error(M.newApiError(method, status, nil, "provider result is not a message object", nil))
    end
    return result
  elseif method == "getUpdates" then
    if not M.isArray(result) then
      error(M.newApiError(method, status, nil, "provider result is not an array of updates", nil))
    end
    for i = 1, #result do
      if not M.isPlainObject(result[i]) then
        error(M.newApiError(method, status, nil, "provider result is not an array of updates", nil))
      end
    end
    return result
  elseif method == "sendChatAction" or method == "answerCallbackQuery" then
    if result ~= true then
      error(M.newApiError(method, status, nil, "provider result is not true", nil))
    end
    return result
  end
  return result
end

local ClientMT = {}
ClientMT.__index = ClientMT

function M.newClient(token, apiBase)
  local rawBase = M.isNull(apiBase) and "https://api.telegram.org" or tostring(apiBase)
  local base = rawBase:gsub("/+$", "")
  if base == "" then
    base = "https://api.telegram.org"
  end
  return setmetatable({
    token = M.isNull(token) and "" or tostring(token),
    apiBase = base,
  }, ClientMT)
end

function ClientMT:redact(text, maxLen)
  return M.redactSecret(text, self.token, maxLen)
end

function ClientMT:methodUrl(method)
  return self.apiBase .. "/bot" .. self.token .. "/" .. tostring(method)
end

function ClientMT:fileUrl(filePath)
  local rawPath = M.isNull(filePath) and "" or tostring(filePath)
  local clean = rawPath:gsub("^/+", "")
  return self.apiBase .. "/file/bot" .. self.token .. "/" .. clean
end

local function isTimeoutErrorString(errText)
  local lower = tostring(errText or ""):lower()
  return lower:find("deadline exceeded", 1, true) ~= nil
    or lower:find("timeout", 1, true) ~= nil
    or lower:find("timed out", 1, true) ~= nil
end

function ClientMT:call(method, payload, options)
  local timeoutMs = M.API_TIMEOUT_MS
  local externalSignal = nil
  if type(options) == "table" then
    if type(options.aborted) == "boolean" and type(options.addListener) == "function" then
      externalSignal = options
    else
      if not M.isNull(options.timeoutMs) then
        timeoutMs = tonumber(options.timeoutMs)
      end
      if type(options.signal) == "table" then
        externalSignal = options.signal
      end
    end
  end

  if not M.isFiniteNumber(timeoutMs) or timeoutMs <= 0 then
    error(M.newTransportError(method, "TimeoutError", "request deadline expired", {
      timedOut = true,
      ambiguous = false,
    }))
  end

  if externalSignal and externalSignal.aborted then
    error(M.newTransportError(method, "AbortError", "request aborted", {
      aborted = true,
      ambiguous = false,
    }))
  end

  if not http then
    error(M.newTransportError(method, "NetworkError", "network permission not granted", {
      ambiguous = false,
    }))
  end

  local clampedTimeout = M.clampDelayMs(timeoutMs)
  local body = json.encode(payload or {})
  local req = {
    url = self:methodUrl(method),
    method = "POST",
    headers = {
      ["Content-Type"] = "application/json",
    },
    body = body,
    timeoutMs = clampedTimeout,
  }

  local ok, res
  if externalSignal then
    local ch <close> = task.channel(1)
    local onAbort = externalSignal:addListener(function()
      ch:try_send({ kind = "aborted" })
    end)

    task.fork(function()
      local hOk, hRes = pcall(http.request, req)
      if hOk then
        ch:try_send({ kind = "ok", res = hRes })
      else
        ch:try_send({ kind = "err", err = hRes })
      end
    end)

    local recvOk, outcome, recvStatus = pcall(ch.recv, ch, clampedTimeout)
    externalSignal:removeListener(onAbort)

    if not recvOk then
      if externalSignal.aborted then
        error(M.newTransportError(method, "AbortError", "request aborted", {
          aborted = true,
          ambiguous = true,
        }))
      end
      ok = false
      res = outcome
    elseif recvStatus == "timeout" then
      error(M.newTransportError(method, "TimeoutError", "request timed out", {
        timedOut = true,
        ambiguous = true,
      }))
    elseif (not recvStatus) or type(outcome) ~= "table" or outcome.kind == "aborted" then
      error(M.newTransportError(method, "AbortError", "request aborted", {
        aborted = true,
        ambiguous = true,
      }))
    elseif outcome.kind == "err" then
      ok = false
      res = outcome.err
    else
      ok = true
      res = outcome.res
    end
  else
    ok, res = pcall(http.request, req)
  end

  if not ok then
    if externalSignal and externalSignal.aborted then
      error(M.newTransportError(method, "AbortError", "request aborted", {
        aborted = true,
        ambiguous = true,
      }))
    end
    local errStr = M.errorMessage(res)
    if isTimeoutErrorString(errStr) then
      error(M.newTransportError(method, "TimeoutError", "request timed out", {
        timedOut = true,
        ambiguous = true,
      }))
    end
    error(M.newTransportError(method, "NetworkError", self:redact(errStr), {
      ambiguous = true,
    }))
  end

  local status = res.status
  local text = type(res.body) == "string" and res.body or ""
  local parsed = nil
  if #text > 0 then
    local decOk, dec = pcall(json.decode, text)
    if not decOk then
      error(M.newApiError(method, status, nil, "provider returned invalid JSON", nil))
    end
    parsed = dec
  end

  if not M.isPlainObject(parsed) then
    error(M.newApiError(method, status, nil, "provider response is not an object", nil))
  end

  if (not res.ok) or parsed.ok ~= true then
    local errorCode = M.isInteger(parsed.error_code) and (math.tointeger(parsed.error_code) or parsed.error_code) or nil
    local rawDesc = (type(parsed.description) == "string" and #parsed.description > 0)
      and parsed.description
      or (#text > 0 and text or "provider rejected request")
    local description = self:redact(rawDesc)
    local rawRetry = M.isPlainObject(parsed.parameters) and parsed.parameters.retry_after or nil
    local retryAfter = (M.isInteger(rawRetry) and rawRetry >= 0) and (math.tointeger(rawRetry) or rawRetry) or nil
    error(M.newApiError(method, status, errorCode, description, retryAfter))
  end

  return validateMethodResult(method, status, parsed.result)
end

function M.parsePositiveIntId(value, label)
  label = label or "id"
  if type(value) == "number" then
    if M.isSafeInteger(value) and value > 0 then
      return math.tointeger(value) or value
    end
    error("telegram: " .. label .. " must be a positive integer")
  end
  if type(value) == "string" then
    local trimmed = M.trim(value)
    if trimmed:match("^[1-9]%d*$") then
      local num = math.tointeger(trimmed)
      if num and num > 0 and num <= MAX_SAFE_INT then
        return num
      end
    end
  end
  error("telegram: " .. label .. " must be a positive integer")
end

function M.parseTarget(target)
  local raw = M.trim(target)
  if raw == "" then
    error("telegram: empty target")
  end
  -- 0.3 canonical provider_thread_id format: telegram:<botId>:<chatId>:<topicId>
  if raw:sub(1, 9) == "telegram:" then
    local botId, chatId, rawTopic = raw:match("^telegram:([^:]+):([^:]+):(%d+)$")
    local validChat = chatId ~= nil and ((chatId:match("^%-?%d+$") ~= nil and chatId ~= "0") or (chatId:sub(1, 1) == "@" and #chatId >= 2))
    if botId and botId ~= "" and validChat and rawTopic then
      local topicNum = tonumber(rawTopic)
      if topicNum and M.isSafeInteger(topicNum) and topicNum >= 0 then
        if topicNum > 0 then
          return {
            kind = chatId:sub(1, 1) == "-" and "thread" or "dm",
            chatId = chatId,
            topicId = topicNum,
            botId = botId,
          }
        end
        return {
          kind = chatId:sub(1, 1) == "-" and "group" or "dm",
          chatId = chatId,
          topicId = nil,
          botId = botId,
        }
      end
    end
    error("telegram: invalid target: " .. raw)
  end
  if raw:sub(1, 3) == "dm:" then
    local rest = M.trim(raw:sub(4))
    local topicIdx = rest:find(":topic:", 1, true)
    if topicIdx then
      local id = M.trim(rest:sub(1, topicIdx - 1))
      local rawTopic = M.trim(rest:sub(topicIdx + 7))
      if id == "" or id == "0" then
        error("telegram: invalid dm chat id in target: " .. raw)
      end
      local topicId = M.parsePositiveIntId(rawTopic, "topicId")
      return { kind = "dm", chatId = id, topicId = topicId }
    end
    local id = rest
    if id == "" then
      error("telegram: empty dm chat id")
    end
    if id == "0" then
      error("telegram: dm chat id must be non-zero")
    end
    return { kind = "dm", chatId = id, topicId = nil }
  end
  if raw:sub(1, 6) == "group:" then
    local rest = raw:sub(7)
    local topicIdx = rest:find(":topic:", 1, true)
    if topicIdx then
      local chatId = M.trim(rest:sub(1, topicIdx - 1))
      local rawTopic = M.trim(rest:sub(topicIdx + 7))
      if chatId == "" or chatId == "0" then
        error("telegram: invalid group chat id in target: " .. raw)
      end
      local topicId = M.parsePositiveIntId(rawTopic, "topicId")
      return { kind = "thread", chatId = chatId, topicId = topicId }
    end
    local chatId = M.trim(rest)
    if chatId == "" or chatId == "0" then
      error("telegram: invalid group chat id in target: " .. raw)
    end
    return { kind = "group", chatId = chatId, topicId = nil }
  end
  -- Bare numeric chat id or @username fallback.
  if raw:match("^%-?%d+$") and raw ~= "0" then
    return {
      kind = raw:sub(1, 1) == "-" and "group" or "dm",
      chatId = raw,
      topicId = nil,
    }
  end
  if raw:sub(1, 1) == "@" and #raw >= 2 then
    return { kind = "dm", chatId = raw, topicId = nil }
  end
  error("telegram: invalid target: " .. raw)
end

function M.formatTarget(chatType, chatId, topicId)
  local id = M.intToString(chatId)
  if chatType == "private" then
    if M.isSafeInteger(topicId) and topicId > 0 then
      return "dm:" .. id .. ":topic:" .. M.intToString(topicId)
    end
    return "dm:" .. id
  end
  if M.isSafeInteger(topicId) and topicId > 0 then
    return "group:" .. id .. ":topic:" .. M.intToString(topicId)
  end
  return "group:" .. id
end

function M.canonicalConversationKey(target, botId)
  local parsed = M.parseTarget(target)
  local bid = M.trim(botId)
  if bid == "" and type(parsed.botId) == "string" then
    bid = M.trim(parsed.botId)
  end
  local topicStr = (parsed.topicId and M.isSafeInteger(parsed.topicId) and parsed.topicId > 0)
      and M.intToString(parsed.topicId)
    or "0"
  if bid ~= "" then
    return "telegram:" .. bid .. ":" .. parsed.chatId .. ":" .. topicStr
  end
  if topicStr ~= "0" then
    return "tg:" .. parsed.chatId .. ":" .. topicStr
  end
  return "tg:" .. parsed.chatId
end

function M.parentConversationKeyFor(chatType, chatId, topicId, botId)
  if (chatType == "group" or chatType == "supergroup") and M.isSafeInteger(topicId) and topicId > 0 then
    local bid = M.trim(botId)
    if bid ~= "" then
      return "telegram:" .. bid .. ":" .. M.intToString(chatId) .. ":0"
    end
    return "tg:" .. M.intToString(chatId)
  end
  return ""
end

-- 0.3 parity (channel.py:976-986, F122): reject the entire display name when it contains ']'
-- or any Unicode Cc / Zl / Zp control/separator character instead of silently rewriting it.
function M.sanitizeDisplayName(value)
  if type(value) ~= "string" or M.trim(value) == "" then
    return ""
  end
  if value:find("%]", 1) ~= nil then
    return ""
  end
  if value:find("[\0-\31\127]") ~= nil then
    return ""
  end
  if value:find("\194[\128-\159]") ~= nil then
    return ""
  end
  if value:find("\u{2028}", 1, true) ~= nil or value:find("\u{2029}", 1, true) ~= nil then
    return ""
  end
  return value
end

return M
