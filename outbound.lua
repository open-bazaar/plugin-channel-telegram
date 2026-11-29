-- Outbound message & attachment delivery for Telegram Bot API (Bazaar Compute 0.4).

local task = require("bazaar.task")
local json = require("bazaar.json")
local okAttachments, attachments = pcall(function()
  return require("bazaar.attachments")
end)
if not okAttachments then
  attachments = nil
end

local api = require("./api")
local markdown = require("./markdown")

local M = {}

M.MAX_UPLOAD_BYTES = 50 * 1024 * 1024 -- 50 MiB Telegram Bot API limit
M.MAX_RICH_MARKDOWN_BYTES = 32768 -- 32 KiB Bot API 10.1 sendRichMessage limit
M.MAX_RICH_BLOCKS = 500
M.DEFAULT_SEND_TIMEOUT_MS = 600000 -- 0.3 parity (ChannelSendAttempt 600s default, F31)

local function splitLines(text)
  local lines = {}
  local pos = 1
  local len = #text
  while pos <= len do
    local nl = text:find("\n", pos, true)
    if not nl then
      local line = text:sub(pos)
      if line:sub(-1) == "\r" then
        line = line:sub(1, -2)
      end
      lines[#lines + 1] = line
      break
    end
    local line = text:sub(pos, nl - 1)
    if line:sub(-1) == "\r" then
      line = line:sub(1, -2)
    end
    lines[#lines + 1] = line
    pos = nl + 1
  end
  return lines
end

local function matchFence(line)
  local marker, rest = line:match("^%s*(`+)(.*)$")
  if marker and #marker >= 3 then
    return marker, rest
  end
  marker, rest = line:match("^%s*(~+)(.*)$")
  if marker and #marker >= 3 then
    return marker, rest
  end
  return nil, nil
end

local function isOnlyChar(str, ch)
  if #str == 0 then
    return false
  end
  for i = 1, #str do
    if str:sub(i, i) ~= ch then
      return false
    end
  end
  return true
end

local function richBlockCount(md)
  local count = 0
  local fence = nil
  for _, line in ipairs(splitLines(md)) do
    local marker, rest = matchFence(line)
    if fence ~= nil then
      if marker ~= nil and marker:sub(1, 1) == fence:sub(1, 1) and #marker >= #fence and api.trim(rest) == "" then
        fence = nil
      end
    elseif marker ~= nil then
      fence = marker
      count = count + 1
    else
      local stripped = api.trim(line)
      if stripped ~= "" then
        if line:match("^%s*[-*+]%s") or line:match("^%s*%d+[%.%)]%s") then
          count = count + 3
        elseif stripped:sub(1, 1) == ">" or stripped:sub(1, 1) == "|" then
          count = count + 2
        else
          count = count + 1
        end
      end
    end
  end
  return count
end

local function richFits(md)
  return #md <= M.MAX_RICH_MARKDOWN_BYTES and richBlockCount(md) <= M.MAX_RICH_BLOCKS
end

local function utf8SeqLen(b)
  if b < 0x80 then
    return 1
  elseif b >= 0xC2 and b <= 0xDF then
    return 2
  elseif b >= 0xE0 and b <= 0xEF then
    return 3
  elseif b >= 0xF0 and b <= 0xF4 then
    return 4
  end
  return 1
end

local function splitUtf8Text(text, byteLimit)
  if byteLimit <= 0 then
    error("telegram: markdown byte limit must be positive")
  end
  local parts = {}
  local cur = {}
  local curBytes = 0
  local i = 1
  local len = #text
  while i <= len do
    local n = utf8SeqLen(string.byte(text, i))
    local j = math.min(len, i + n - 1)
    local ch = text:sub(i, j)
    local size = #ch
    if size > byteLimit then
      error("telegram: markdown contains an oversized character")
    end
    if curBytes > 0 and curBytes + size > byteLimit then
      parts[#parts + 1] = table.concat(cur)
      cur = {}
      curBytes = 0
    end
    cur[#cur + 1] = ch
    curBytes = curBytes + size
    i = j + 1
  end
  if curBytes > 0 then
    parts[#parts + 1] = table.concat(cur)
  end
  return parts
end

local function countSubstring(haystack, needle)
  local n = 0
  local pos = 1
  while true do
    local s, e = haystack:find(needle, pos, true)
    if not s then
      break
    end
    n = n + 1
    pos = e + 1
  end
  return n
end

local function markdownBlocks(md)
  local blocks = {}
  local lines = {}
  local fenceChar = nil
  local fenceLen = 0
  local detailsDepth = 0

  for _, line in ipairs(splitLines(md)) do
    local stripped = api.trim(line)
    local marker = matchFence(line)
    if fenceChar == nil and marker ~= nil then
      fenceChar = marker:sub(1, 1)
      fenceLen = #marker
    elseif fenceChar ~= nil and stripped:sub(1, fenceLen) == string.rep(fenceChar, fenceLen) then
      local tok = stripped:match("^(%S+)") or ""
      if #tok >= fenceLen and isOnlyChar(tok, fenceChar) then
        fenceChar = nil
        fenceLen = 0
      end
    end

    if fenceChar == nil then
      local folded = stripped:lower()
      detailsDepth = detailsDepth + countSubstring(folded, "<details")
      detailsDepth = detailsDepth - countSubstring(folded, "</details>")
      if detailsDepth < 0 then
        detailsDepth = 0
      end
    end

    if stripped == "" and fenceChar == nil and detailsDepth == 0 then
      if #lines > 0 then
        local blk = table.concat(lines, "\n"):gsub("^\n+", ""):gsub("\n+$", "")
        if blk ~= "" then
          blocks[#blocks + 1] = blk
        end
        lines = {}
      end
    else
      lines[#lines + 1] = line
    end
  end

  if #lines > 0 then
    local blk = table.concat(lines, "\n"):gsub("^\n+", ""):gsub("\n+$", "")
    if blk ~= "" then
      blocks[#blocks + 1] = blk
    end
  end
  return blocks
end

local function splitOversizedBlock(block)
  local lines = splitLines(block)
  if #lines >= 3 then
    local marker = matchFence(lines[1])
    if marker ~= nil then
      local closing = api.trim(lines[#lines])
      if #closing >= #marker and isOnlyChar(closing, marker:sub(1, 1)) then
        local prefix = lines[1] .. "\n"
        local suffix = "\n" .. lines[#lines]
        local budget = M.MAX_RICH_MARKDOWN_BYTES - #prefix - #suffix
        if budget > 0 then
          local inner = {}
          for i = 2, #lines - 1 do
            inner[#inner + 1] = lines[i]
          end
          local pieces = {}
          for _, part in ipairs(splitUtf8Text(table.concat(inner, "\n"), budget)) do
            pieces[#pieces + 1] = prefix .. part .. suffix
          end
          return pieces
        end
      end
    end
  end

  local pieces = {}
  local current = ""
  for _, line in ipairs(lines) do
    local candidate = current == "" and line or (current .. "\n" .. line)
    if richFits(candidate) then
      current = candidate
    else
      if current ~= "" then
        pieces[#pieces + 1] = current
        current = ""
      end
      if #line <= M.MAX_RICH_MARKDOWN_BYTES then
        current = line
      else
        for _, p in ipairs(splitUtf8Text(line, M.MAX_RICH_MARKDOWN_BYTES)) do
          pieces[#pieces + 1] = p
        end
      end
    end
  end
  if current ~= "" then
    pieces[#pieces + 1] = current
  end
  return pieces
end

function M.splitRichMarkdown(md)
  if type(md) ~= "string" or api.trim(md) == "" then
    return {}
  end
  local pieces = {}
  for _, blk in ipairs(markdownBlocks(md)) do
    if richFits(blk) then
      pieces[#pieces + 1] = blk
    else
      for _, p in ipairs(splitOversizedBlock(blk)) do
        pieces[#pieces + 1] = p
      end
    end
  end

  local parts = {}
  local current = ""
  for _, piece in ipairs(pieces) do
    local candidate = current == "" and piece or (current .. "\n\n" .. piece)
    if richFits(candidate) then
      current = candidate
    else
      if current ~= "" then
        parts[#parts + 1] = current
      end
      current = piece
    end
  end
  if current ~= "" then
    parts[#parts + 1] = current
  end
  return parts
end

function M.plainRichMessage(md)
  return {
    blocks = api.jsonArray({
      { type = "paragraph", text = md },
    }),
    skip_entity_detection = true,
  }
end

function M.isRichMarkdownRejection(err)
  if not api.isApiError(err) then
    return false
  end
  if err.errorCode ~= 400 and err.status ~= 400 then
    return false
  end
  local desc = (type(err.description) == "string" and err.description or api.errorMessage(err)):lower()
  return desc:find("can't parse", 1, true) ~= nil
    or desc:find("cannot parse", 1, true) ~= nil
    or desc:find("parse error", 1, true) ~= nil
    or desc:find("markdown", 1, true) ~= nil
    or desc:find("message entity", 1, true) ~= nil
    or desc:find("rich message", 1, true) ~= nil
    or desc:find("rich_message", 1, true) ~= nil
    or desc:find("too many", 1, true) ~= nil
    or desc:find("block", 1, true) ~= nil
end

function M.parseReplyToId(value)
  if api.isNull(value) then
    return nil
  end
  local raw = api.trim(value)
  if raw == "" or raw:sub(1, 6) == "group:" then
    return nil
  end
  return api.parsePositiveIntId(raw, "replyToId")
end

-- 0.3 parity (outbound.py:150-166, 210-225, F32/F117):
-- Hand retries solely to the host's shared ChannelRetryPolicy:
--   - TelegramApiError with explicit retry_after -> ChannelRateLimitError (retryable=true)
--   - TelegramTransportError -> ChannelConnectionError(delivery="not_sent") (retryable=true)
--   - Any other TelegramApiError (including bare 429 without retry_after or 5xx) -> ChannelRejectedError (retryable=false)
local function isRetryableSendError(err)
  if api.isApiError(err) then
    return err.retryAfter ~= nil
  end
  if api.isTransportError(err) then
    return not err.aborted
  end
  return false
end

local function classifySendErrorKind(err)
  if api.isApiError(err) then
    if err.retryAfter ~= nil then
      return "rate_limit"
    end
    return "rejected"
  end
  if api.isTransportError(err) then
    if err.timedOut then
      return "timeout"
    end
    return "connection"
  end
  return "rejected"
end

local function extractValidMessageId(messageObj)
  if not api.isPlainObject(messageObj) then
    return nil
  end
  local id = messageObj.message_id
  if api.isSafeInteger(id) and id > 0 then
    return api.intToString(id)
  end
  return nil
end

local function preflightAttachments(attachmentIds, attachmentSpecs)
  if #attachmentIds == 0 then
    return {}
  end
  if not attachments then
    error("telegram: attachments permission not granted")
  end
  local specsById = {}
  if api.isArray(attachmentSpecs) then
    for i = 1, #attachmentSpecs do
      local sp = attachmentSpecs[i]
      if type(sp) == "table" and type(sp.attachmentId) == "string" and #sp.attachmentId > 0 then
        specsById[sp.attachmentId] = sp
      end
    end
  end
  local prepared = {}
  for i = 1, #attachmentIds do
    local attId = attachmentIds[i]
    local meta = attachments.stat(attId)
    if type(meta) ~= "table" then
      error("telegram: attachment metadata unavailable: " .. tostring(attId))
    end
    local spec = specsById[attId] or (api.isArray(attachmentSpecs) and attachmentSpecs[i] or nil)
    local filename = (type(meta.filename) == "string" and #meta.filename > 0) and meta.filename or "attachment"
    if filename:find("[\r\n]") then
      error("telegram: attachment filename contains a line break: " .. filename)
    end
    local contentType = (type(meta.contentType) == "string" and #meta.contentType > 0) and meta.contentType or "application/octet-stream"
    if contentType:find("[\r\n]") then
      error("telegram: attachment content type contains a line break: " .. filename)
    end
    local size = (not api.isNull(meta.size) and tonumber(meta.size)) or 0
    if api.isFiniteNumber(size) and size > M.MAX_UPLOAD_BYTES then
      error("telegram: attachment exceeds 50 MiB limit: " .. filename)
    end
    -- 0.3 parity (outbound.py / attachments.py, F19): verify sizeBytes and sha256 against initial spec.
    if type(spec) == "table" then
      local expectedSize = (not api.isNull(spec.sizeBytes) and tonumber(spec.sizeBytes)) or nil
      if expectedSize ~= nil and expectedSize > 0 and size ~= expectedSize then
        error("telegram: attachment changed after preflight (size mismatch): " .. filename)
      end
      local expectedSha = type(spec.sha256) == "string" and spec.sha256 or ""
      local actualSha = type(meta.sha256) == "string" and meta.sha256 or ""
      if expectedSha ~= "" and actualSha ~= "" and actualSha:lower() ~= expectedSha:lower() then
        error("telegram: attachment changed after preflight (sha256 mismatch): " .. filename)
      end
    end
    prepared[#prepared + 1] = {
      attachmentId = attId,
      filename = filename,
      contentType = contentType,
      size = size,
    }
  end
  return prepared
end

local function uploadAttachmentMethod(client, method, fieldName, att, fields, timeoutMs)
  local ok, up = pcall(attachments.upload, {
    attachmentId = att.attachmentId,
    url = client:methodUrl(method),
    method = "POST",
    fieldName = fieldName,
    fields = fields,
    filename = att.filename,
    contentType = att.contentType,
    timeoutMs = timeoutMs,
  })
  if not ok then
    error(api.newTransportError(method, "UploadError", client:redact(api.errorMessage(up)), {
      ambiguous = false,
    }))
  end

  local status = up.status
  local body = type(up.body) == "string" and up.body or ""
  local parsedResp = nil
  if #body > 0 then
    local decOk, dec = pcall(json.decode, body)
    if not decOk then
      local desc = (status >= 200 and status < 300)
        and "provider returned invalid JSON"
        or client:redact(#body > 0 and body or "provider returned invalid JSON")
      error(api.newApiError(method, status, nil, desc, nil))
    end
    parsedResp = dec
  end
  if not api.isPlainObject(parsedResp) then
    error(api.newApiError(method, status, nil, "provider response is not an object", nil))
  end
  if status < 200 or status >= 300 or parsedResp.ok ~= true then
    local errorCode = api.isInteger(parsedResp.error_code)
      and (math.tointeger(parsedResp.error_code) or parsedResp.error_code)
      or nil
    local rawDesc = (type(parsedResp.description) == "string" and #parsedResp.description > 0)
      and parsedResp.description
      or (#body > 0 and body or "provider rejected upload")
    local rawRetry = api.isPlainObject(parsedResp.parameters) and parsedResp.parameters.retry_after or nil
    local retryAfter = (api.isInteger(rawRetry) and rawRetry >= 0)
      and (math.tointeger(rawRetry) or rawRetry)
      or nil
    error(api.newApiError(method, status, errorCode, client:redact(rawDesc), retryAfter))
  end

  return extractValidMessageId(parsedResp.result)
end

local function shallowCopy(tbl)
  local out = {}
  for k, v in pairs(tbl) do
    out[k] = v
  end
  return out
end

function M.sendOutbound(client, request, opts)
  if not client then
    return {
      status = "failed",
      retryable = false,
      error = "telegram: not connected",
    }
  end
  opts = opts or {}
  local isStopping = opts.isStopping or function()
    return false
  end
  local onDelivery = type(opts.onDelivery) == "function" and opts.onDelivery or nil
  request = type(request) == "table" and request or {}

  local parseOk, parsed = pcall(api.parseTarget, request.target)
  if not parseOk then
    return {
      status = "failed",
      retryable = false,
      error = client:redact(api.errorMessage(parsed)),
    }
  end
  local expectedBotId = api.trim(opts.botId)
  if parsed.botId and parsed.botId ~= "" and expectedBotId ~= "" and parsed.botId ~= expectedBotId then
    return {
      status = "failed",
      retryable = false,
      error = "telegram: outbound route belongs to another bot",
    }
  end
  local replyOk, replyTo = pcall(M.parseReplyToId, request.replyToId)
  if not replyOk then
    return {
      status = "failed",
      retryable = false,
      error = client:redact(api.errorMessage(replyTo)),
    }
  end
  local body = api.isNull(request.body) and "" or tostring(request.body)
  local chunks = M.splitRichMarkdown(body)
  local attIds = api.isArray(request.attachmentIds) and request.attachmentIds or {}
  local attPaths = api.isArray(request.attachmentPaths) and request.attachmentPaths or {}
  local attSpecs = api.isArray(request.attachments) and request.attachments or nil
  local prepOk, preparedAtts = pcall(preflightAttachments, attIds, attSpecs)
  if not prepOk then
    return {
      status = "failed",
      errorKind = "rejected",
      retryable = false,
      error = client:redact(api.errorMessage(preparedAtts)),
    }
  end

  -- 0.3 parity (F31): respect the per-operation timeout supplied by the host (600s default).
  local rawTimeout = (not api.isNull(request.timeoutMs)) and tonumber(request.timeoutMs) or nil
  local opTimeoutMs = (api.isFiniteNumber(rawTimeout) and rawTimeout > 0) and rawTimeout or M.DEFAULT_SEND_TIMEOUT_MS

  -- 0.3 parity (sending.py:111-116): empty send fails cleanly instead of reporting sent.
  if #chunks == 0 and #preparedAtts == 0 then
    return {
      status = "failed",
      errorKind = "rejected",
      retryable = false,
      error = "telegram: empty outbound message",
    }
  end

  local resumeFrom = tonumber(request.resumeFromIndex) or 0
  if resumeFrom < 0 then
    resumeFrom = 0
  end
  local sentIds = api.jsonArray({})
  local failedPartIdx = 0

  local function emitDeliveredPart(part)
    if not onDelivery then
      return
    end
    local cbOk, cbErr = pcall(onDelivery, part)
    if not cbOk then
      error({ __deliveryCallbackErr = true, err = cbErr })
    end
  end

  local ok, resultOrErr = pcall(function()
    -- 1. Send Bot API 10.1 native Markdown rich messages (32 KiB / 500 blocks, automatic plain blocks fallback on 400).
    for i = 1, #chunks do
      local partIdx = i - 1
      if partIdx >= resumeFrom then
        failedPartIdx = partIdx
        local chunkMd = chunks[i]
        local basePayload = {
          chat_id = parsed.chatId,
        }
        if parsed.topicId then
          basePayload.message_thread_id = parsed.topicId
        end
        if i == 1 and replyTo ~= nil then
          -- 0.3 parity (outbound.py:130-133, F123): pass only message_id (no allow_sending_without_reply).
          basePayload.reply_parameters = {
            message_id = replyTo,
          }
        end

        local deliveryFormat = "markdown"
        local richPayload = shallowCopy(basePayload)
        richPayload.rich_message = { markdown = chunkMd }
        local res
        local sendOk, sendRes = pcall(function()
          return client:call("sendRichMessage", richPayload, { timeoutMs = opTimeoutMs })
        end)
        if sendOk then
          res = sendRes
        else
          if not M.isRichMarkdownRejection(sendRes) then
            error(sendRes)
          end
          deliveryFormat = "blocks"
          local plainPayload = shallowCopy(basePayload)
          plainPayload.rich_message = M.plainRichMessage(chunkMd)
          res = client:call("sendRichMessage", plainPayload, { timeoutMs = opTimeoutMs })
        end

        local messageId = extractValidMessageId(res)
        if not messageId then
          return {
            status = "unknown",
            ids = sentIds,
            error = "telegram: sendRichMessage acknowledgement omitted valid message_id",
          }
        end
        sentIds[#sentIds + 1] = messageId
        emitDeliveredPart({
          index = partIdx,
          id = messageId,
          status = "sent",
          providerMsgId = messageId,
          body = chunkMd,
          receipt = {
            ordinal = partIdx,
            kind = "rich_message",
            format = deliveryFormat,
          },
        })
      end
    end

    -- 2. Send all attachments (including images) losslessly via sendDocument (0.3 I14 parity).
    for i = 1, #preparedAtts do
      local partIdx = #chunks + i - 1
      if partIdx >= resumeFrom then
        failedPartIdx = partIdx
        local att = preparedAtts[i]
        local fields = {
          chat_id = tostring(parsed.chatId),
        }
        if parsed.topicId then
          fields.message_thread_id = api.intToString(parsed.topicId)
        end
        if #chunks == 0 and i == 1 and replyTo ~= nil then
          -- 0.3 parity (outbound.py:195-198, F123): pass only message_id.
          fields.reply_parameters = json.encode({
            message_id = replyTo,
          })
        end

        local messageId = uploadAttachmentMethod(client, "sendDocument", "document", att, fields, opTimeoutMs)
        if not messageId then
          return {
            status = "unknown",
            ids = sentIds,
            error = "telegram: attachment send acknowledgement omitted valid message_id",
          }
        end
        sentIds[#sentIds + 1] = messageId
        local deliveredPaths = nil
        if type(attPaths[i]) == "string" and #attPaths[i] > 0 then
          deliveredPaths = api.jsonArray({ attPaths[i] })
        end
        emitDeliveredPart({
          index = partIdx,
          id = messageId,
          status = "sent",
          providerMsgId = messageId,
          body = "",
          attachmentPaths = deliveredPaths,
          receipt = {
            ordinal = partIdx,
            kind = "document",
            name = att.filename,
            media_type = att.contentType,
            size_bytes = att.size,
          },
        })
      end
    end

    return {
      status = "sent",
      ids = sentIds,
    }
  end)

  if ok then
    return resultOrErr
  end

  local err = resultOrErr
  if type(err) == "table" and err.__deliveryCallbackErr then
    error(err.err)
  end

  local safeErr = client:redact(api.errorMessage(err))
  local retryable = isRetryableSendError(err)
  local errKind = classifySendErrorKind(err)
  local retryAfterMs = (api.isApiError(err) and api.isFiniteNumber(err.retryAfter) and err.retryAfter > 0)
    and math.ceil(err.retryAfter * 1000)
    or nil
  if #sentIds > 0 or resumeFrom > 0 then
    local partialRes = {
      status = "partial",
      ids = sentIds,
      error = safeErr,
      errorKind = errKind,
    }
    if retryable then
      partialRes.retryable = true
      partialRes.nextPartIndex = failedPartIdx
      if retryAfterMs then
        partialRes.retryAfterMs = retryAfterMs
      end
    else
      partialRes.retryable = false
    end
    return partialRes
  end
  local failRes = {
    status = "failed",
    retryable = retryable,
    error = safeErr,
    errorKind = errKind,
  }
  if retryAfterMs then
    failRes.retryAfterMs = retryAfterMs
  end
  return failRes
end

return M
