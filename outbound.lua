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
M.MAX_PHOTO_BYTES = 10 * 1024 * 1024 -- 10 MiB Telegram sendPhoto limit
M.MAX_SEND_ATTEMPTS = 3
M.RETRY_MIN_MS = 250
M.RETRY_MAX_MS = 4000

local PHOTO_MIME_TYPES = {
  ["image/jpeg"] = true,
  ["image/jpg"] = true,
  ["image/png"] = true,
  ["image/webp"] = true,
}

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

local function computeRetryDelayMs(attempt, retryAfterSec)
  if api.isFiniteNumber(retryAfterSec) and retryAfterSec > 0 then
    return math.ceil(retryAfterSec * 1000)
  end
  local base = math.min(M.RETRY_MIN_MS * (2 ^ attempt), M.RETRY_MAX_MS)
  local jitterRange = math.max(1, math.floor(base * 0.25))
  local jitter = math.floor(math.random() * jitterRange)
  return math.min(M.RETRY_MAX_MS, math.max(M.RETRY_MIN_MS, base + jitter))
end

local function isRetryableApiError(err)
  if not api.isApiError(err) then
    return false
  end
  if err.retryAfter ~= nil then
    return true
  end
  if err.errorCode == 429 or err.status == 429 then
    return true
  end
  if type(err.status) == "number" and err.status >= 500 and err.status < 600 then
    return true
  end
  return false
end

local function runWithRetries(fn, isStopping)
  local lastErr = nil
  for attempt = 0, M.MAX_SEND_ATTEMPTS - 1 do
    local ok, res = pcall(fn)
    if ok then
      return res
    end
    lastErr = res
    if attempt + 1 < M.MAX_SEND_ATTEMPTS and (not isStopping()) and isRetryableApiError(res) then
      local delayMs = computeRetryDelayMs(attempt, res.retryAfter)
      task.sleep(api.clampDelayMs(delayMs))
    else
      error(res)
    end
  end
  error(lastErr)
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

local function preflightAttachments(attachmentIds)
  if #attachmentIds == 0 then
    return {}
  end
  if not attachments then
    error("telegram: attachments permission not granted")
  end
  local prepared = {}
  for i = 1, #attachmentIds do
    local attId = attachmentIds[i]
    local meta = attachments.stat(attId)
    if type(meta) ~= "table" then
      error("telegram: attachment metadata unavailable: " .. tostring(attId))
    end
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
    prepared[#prepared + 1] = {
      attachmentId = attId,
      filename = filename,
      contentType = contentType,
      size = size,
    }
  end
  return prepared
end

local function uploadAttachmentMethod(client, method, fieldName, att, fields)
  local ok, up = pcall(attachments.upload, {
    attachmentId = att.attachmentId,
    url = client:methodUrl(method),
    method = "POST",
    fieldName = fieldName,
    fields = fields,
    filename = att.filename,
    contentType = att.contentType,
    timeoutMs = api.FILE_TIMEOUT_MS,
  })
  if not ok then
    error(api.newTransportError(method, "UploadError", client:redact(api.errorMessage(up)), {
      ambiguous = true,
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
    error("telegram: not connected")
  end
  opts = opts or {}
  local isStopping = opts.isStopping or function()
    return false
  end
  request = type(request) == "table" and request or {}

  local parsed = api.parseTarget(request.target)
  local replyTo = M.parseReplyToId(request.replyToId)
  local body = api.isNull(request.body) and "" or tostring(request.body)
  local chunks = markdown.splitMarkdownForTelegram(body, 4096)
  local attIds = api.isArray(request.attachmentIds) and request.attachmentIds or {}
  local preparedAtts = preflightAttachments(attIds)

  local sentIds = api.jsonArray({})

  local ok, resultOrErr = pcall(function()
    -- 1. Send formatted HTML text chunks (with code-fence splits and automatic plain-text fallback on 400 parse error).
    for i = 1, #chunks do
      local chunk = chunks[i]
      local basePayload = {
        chat_id = parsed.chatId,
      }
      if parsed.topicId then
        basePayload.message_thread_id = parsed.topicId
      end
      if i == 1 and replyTo ~= nil then
        basePayload.reply_parameters = {
          message_id = replyTo,
          allow_sending_without_reply = true,
        }
      end

      local usePlainText = false
      local res = runWithRetries(function()
        if usePlainText then
          local payload = shallowCopy(basePayload)
          payload.text = chunk.markdown
          return client:call("sendMessage", payload, { timeoutMs = api.API_TIMEOUT_MS })
        end
        local htmlPayload = shallowCopy(basePayload)
        htmlPayload.text = chunk.html
        htmlPayload.parse_mode = "HTML"
        local sendOk, sendRes = pcall(function()
          return client:call("sendMessage", htmlPayload, { timeoutMs = api.API_TIMEOUT_MS })
        end)
        if sendOk then
          return sendRes
        end
        if not markdown.isTelegramParseError(sendRes) then
          error(sendRes)
        end
        usePlainText = true
        local plainPayload = shallowCopy(basePayload)
        plainPayload.text = chunk.markdown
        return client:call("sendMessage", plainPayload, { timeoutMs = api.API_TIMEOUT_MS })
      end, isStopping)

      local messageId = extractValidMessageId(res)
      if not messageId then
        return {
          status = "unknown",
          ids = sentIds,
          error = "telegram: sendMessage acknowledgement omitted valid message_id",
        }
      end
      sentIds[#sentIds + 1] = messageId
    end

    -- 2. Send attachments (sendPhoto for eligible raster images <= 10 MiB with automatic fallback to sendDocument on 400).
    for i = 1, #preparedAtts do
      local att = preparedAtts[i]
      local fields = {
        chat_id = tostring(parsed.chatId),
      }
      if parsed.topicId then
        fields.message_thread_id = api.intToString(parsed.topicId)
      end
      if #chunks == 0 and i == 1 and replyTo ~= nil then
        fields.reply_parameters = json.encode({
          message_id = replyTo,
          allow_sending_without_reply = true,
        })
      end

      local tryPhoto = PHOTO_MIME_TYPES[att.contentType:lower()] == true and att.size <= M.MAX_PHOTO_BYTES
      local fallbackToDocument = not tryPhoto

      local messageId = runWithRetries(function()
        if not fallbackToDocument then
          local photoOk, photoRes = pcall(uploadAttachmentMethod, client, "sendPhoto", "photo", att, fields)
          if photoOk then
            return photoRes
          end
          if api.isApiError(photoRes) and (photoRes.errorCode == 400 or photoRes.status == 400) then
            fallbackToDocument = true
            return uploadAttachmentMethod(client, "sendDocument", "document", att, fields)
          end
          error(photoRes)
        end
        return uploadAttachmentMethod(client, "sendDocument", "document", att, fields)
      end, isStopping)

      if not messageId then
        return {
          status = "unknown",
          ids = sentIds,
          error = "telegram: attachment send acknowledgement omitted valid message_id",
        }
      end
      sentIds[#sentIds + 1] = messageId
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
  local safeErr = client:redact(api.errorMessage(err))
  if api.isTransportError(err) and err.ambiguous then
    return {
      status = "unknown",
      ids = sentIds,
      error = safeErr,
    }
  end
  if #sentIds > 0 then
    return {
      status = "partial",
      ids = sentIds,
      error = safeErr,
    }
  end
  error(safeErr)
end

return M
