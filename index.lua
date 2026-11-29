-- Official Telegram Bot API channel plugin for Bazaar Compute 0.4 (Lua 5.5).

local task = require("bazaar.task")
local timers = require("bazaar.timers")
local time = require("bazaar.time")
local crypto = require("bazaar.crypto")
local json = require("bazaar.json")
local log = require("bazaar.log")
local audit = require("bazaar.audit")
local secrets = require("bazaar.secrets")
local kv = require("bazaar.kv")
local okAttachments, attachments = pcall(function()
  return require("bazaar.attachments")
end)
if not okAttachments then
  attachments = nil
end
local okReview, reviewMod = pcall(function()
  return require("bazaar.review")
end)
if not okReview then
  reviewMod = nil
end

local api = require("./api")
local markdown = require("./markdown")
local outbound = require("./outbound")

local KV_HANDLE_PREFIX = "tg:handle:"
local KV_TOPIC_PREFIX = "tg:topic:"

local DEFAULT_POLL_TIMEOUT_SEC = 50
local STARTUP_TIMEOUT_MS = 60000
local MAX_BACKOFF_MS = 30000
local DISCONNECT_EDIT_TIMEOUT_MS = 3000
local RESOLVED_TOKEN_LIMIT = 256
local MAX_RICH_BLOCKS = 500
local MAX_RICH_DEPTH = 16

local ALLOWED_CHAT_TYPES = {
  private = true,
  group = true,
  supergroup = true,
}

local RICH_MEDIA_SPECS = {
  video = { "mp4", "video/mp4" },
  animation = { "mp4", "video/mp4" },
  audio = { "mp3", "audio/mpeg" },
  voice_note = { "ogg", "audio/ogg" },
}

local client = nil
local botIdentity = nil
local emitFn = nil
local stopping = false
local connectAbort = nil
local pollAbort = nil
local activeSleepTimer = nil
local pollTimeoutSec = DEFAULT_POLL_TIMEOUT_SEC
local startedAtSec = 0

-- In-memory caches backed by bazaar.kv.
local topicNameCache = {} -- "<chatId>:<topicId>" -> sanitized topic name
local handleCache = {} -- lowercased username -> numeric user id string

-- Interactive prompts state.
local activePrompts = {} -- token -> entry
local promptTokensById = {} -- promptId -> token
local resolvedPromptTokens = {} -- token -> status label
local resolvedTokenOrder = {} -- FIFO order list bounded at RESOLVED_TOKEN_LIMIT

-- 0.3 parity (channel.py:320-346, F119): per-target in-flight typing guard (NOT fixed cooldown).
local typingInFlight = {} -- targetKey -> true while sendChatAction is in flight
-- 0.3 parity (channel.py:147,762-770): emit at most one main-group placeholder message per chat per connection.
local groupMessagesEmitted = {} -- chatId -> true

local function emitAudit(eventType, payload, errObj, level)
  if type(audit) ~= "table" or type(audit.emit) ~= "function" then
    return
  end
  local opts = {}
  if errObj ~= nil then
    local errKind = "Error"
    if api.isApiError(errObj) then
      errKind = "TelegramApiError"
    elseif api.isTransportError(errObj) then
      errKind = errObj.timedOut and "TimeoutError" or "TelegramTransportError"
    elseif type(errObj) == "table" and type(errObj.kind) == "string" then
      errKind = errObj.kind
    end
    local msg = type(errObj) == "table" and type(errObj.message) == "string" and errObj.message
      or (client and client:redact(api.errorMessage(errObj)) or api.errorMessage(errObj))
    opts.error = { kind = errKind, message = msg }
    opts.level = level or "error"
  elseif level then
    opts.level = level
  end
  pcall(audit.emit, eventType, payload or {}, opts)
end

local function interruptibleSleep(ms)
  if stopping then
    return
  end
  local delay = api.clampDelayMs(ms)
  if delay <= 0 then
    return
  end
  local timer <close> = timers.create(delay)
  activeSleepTimer = timer
  pcall(function()
    timer:wait()
  end)
  if activeSleepTimer == timer then
    activeSleepTimer = nil
  end
end

local function awaitAllSettled(fns)
  if #fns == 0 then
    return
  end
  local tasks = {}
  for i = 1, #fns do
    tasks[i] = { fns[i] }
  end
  for _ in task.parallel(tasks) do
    -- Wait for every task to settle; errors are captured by task.parallel.
  end
end

local function generatePromptToken()
  local bytes = crypto.randomBytes(9)
  return (crypto.base64Encode(bytes):gsub("%+", "-"):gsub("/", "_"):gsub("=+$", ""))
end

local function rememberResolvedToken(token, status)
  if resolvedPromptTokens[token] ~= nil then
    for i = 1, #resolvedTokenOrder do
      if resolvedTokenOrder[i] == token then
        table.remove(resolvedTokenOrder, i)
        break
      end
    end
  end
  resolvedPromptTokens[token] = tostring(status or "decided")
  resolvedTokenOrder[#resolvedTokenOrder + 1] = token
  while #resolvedTokenOrder > RESOLVED_TOKEN_LIMIT do
    local oldest = table.remove(resolvedTokenOrder, 1)
    if oldest ~= nil then
      resolvedPromptTokens[oldest] = nil
    end
  end
end

local function extractTopicId(msg, fallback)
  if fallback == nil then
    fallback = 0
  end
  if not api.isPlainObject(msg) then
    return nil
  end
  local raw = msg.message_thread_id
  if api.isNull(raw) then
    return fallback
  end
  if not api.isSafeInteger(raw) or raw < 0 then
    return nil
  end
  return math.tointeger(raw) or raw
end

local function observedTopicName(msg)
  if api.isPlainObject(msg.forum_topic_created) and not api.isNull(msg.forum_topic_created.name) then
    return true, msg.forum_topic_created.name
  end
  if api.isPlainObject(msg.forum_topic_edited) and not api.isNull(msg.forum_topic_edited.name) then
    return true, msg.forum_topic_edited.name
  end
  return false, nil
end

local function resolveTopicName(msg, chatId, topicId)
  if not topicId or topicId <= 0 then
    return ""
  end
  local key = api.intToString(chatId) .. ":" .. api.intToString(topicId)
  local observed, obsVal = observedTopicName(msg)
  if observed then
    local clean = api.sanitizeDisplayName(obsVal)
    if clean == "" then
      topicNameCache[key] = nil
      pcall(function()
        kv.delete(KV_TOPIC_PREFIX .. key)
      end)
      return ""
    end
    topicNameCache[key] = clean
    pcall(function()
      kv.set(KV_TOPIC_PREFIX .. key, clean)
    end)
    return clean
  end

  if topicNameCache[key] ~= nil then
    return topicNameCache[key]
  end

  local kvOk, saved = pcall(function()
    return kv.get(KV_TOPIC_PREFIX .. key)
  end)
  if kvOk and type(saved) == "string" and #saved > 0 then
    local clean = api.sanitizeDisplayName(saved)
    if clean ~= "" then
      topicNameCache[key] = clean
      return clean
    end
  end

  -- Fallback: forum replies often carry reply_to_message.forum_topic_created.name.
  local reply = msg.reply_to_message
  if
    api.isPlainObject(reply)
    and api.isPlainObject(reply.forum_topic_created)
    and type(reply.forum_topic_created.name) == "string"
    and api.isPlainObject(reply.chat)
    and reply.chat.id == chatId
    and (reply.message_id == topicId or reply.message_thread_id == topicId)
  then
    local clean = api.sanitizeDisplayName(reply.forum_topic_created.name)
    if clean ~= "" then
      topicNameCache[key] = clean
      pcall(function()
        kv.set(KV_TOPIC_PREFIX .. key, clean)
      end)
      return clean
    end
  end

  return ""
end

local function fullNameForUser(user)
  if not api.isPlainObject(user) then
    return ""
  end
  local parts = {}
  local first = api.sanitizeDisplayName(user.first_name)
  if first ~= "" then
    parts[#parts + 1] = first
  end
  local last = api.sanitizeDisplayName(user.last_name)
  if last ~= "" then
    parts[#parts + 1] = last
  end
  return table.concat(parts, " ")
end

local function displayNameForUser(user)
  if not api.isPlainObject(user) then
    return ""
  end
  local full = fullNameForUser(user)
  if full ~= "" then
    return full
  end
  local uname = api.sanitizeDisplayName(user.username)
  if uname ~= "" then
    return uname
  end
  return (not api.isNull(user.id)) and api.intToString(user.id) or ""
end

local function displayNameForChat(chat, topicName)
  if not api.isPlainObject(chat) then
    return ""
  end
  if chat.type == "private" then
    return displayNameForUser(chat)
  end
  -- 0.3 parity (channel.py _topic_presentation, F122): forum topics present their standalone topic name.
  local cleanTopic = api.sanitizeDisplayName(topicName)
  if cleanTopic ~= "" then
    return cleanTopic
  end
  local base = api.sanitizeDisplayName(chat.title)
  if base == "" then
    base = (not api.isNull(chat.id)) and api.intToString(chat.id) or ""
  end
  return base
end

local function extractSender(msg, fallbackChatId)
  if api.isPlainObject(msg.from) and api.isSafeInteger(msg.from.id) then
    local isBot = msg.from.is_bot
    local senderType = isBot == true and "agent" or (isBot == false and "human" or "unknown")
    local senderId = api.intToString(msg.from.id)
    local rawUsername = type(msg.from.username) == "string" and api.trim(msg.from.username) or ""
    -- 0.3 parity: fall back to numeric sender_id as handle and omit duplicate display name when absent.
    local senderHandle = rawUsername ~= "" and rawUsername or senderId
    local full = fullNameForUser(msg.from)
    local senderName = (full ~= "" and full ~= senderHandle) and full or ""
    return {
      senderId = senderId,
      senderHandle = senderHandle,
      senderName = senderName,
      senderType = senderType,
    }
  end
  if api.isPlainObject(msg.sender_chat) and api.isSafeInteger(msg.sender_chat.id) then
    local senderId = api.intToString(msg.sender_chat.id)
    local rawUsername = type(msg.sender_chat.username) == "string" and api.trim(msg.sender_chat.username) or ""
    local senderHandle = rawUsername ~= "" and rawUsername or senderId
    local title = api.sanitizeDisplayName(msg.sender_chat.title)
    local senderName = (title ~= "" and title ~= senderHandle) and title or ""
    return {
      senderId = senderId,
      senderHandle = senderHandle,
      senderName = senderName,
      senderType = "unknown",
    }
  end
  -- 0.3 parity (channel.py:1012-1018, F122): when neither `from` nor `sender_chat` is present,
  -- fall back to this bot's own identity with kind="agent".
  if botIdentity then
    local botHandle = (type(botIdentity.username) == "string" and #botIdentity.username > 0) and botIdentity.username or ""
    local botDisplay = (type(botIdentity.firstName) == "string" and #botIdentity.firstName > 0) and botIdentity.firstName or ""
    return {
      senderId = tostring(botIdentity.id or ""),
      senderHandle = botHandle,
      senderName = botDisplay,
      senderType = "agent",
    }
  end
  return {
    senderId = (not api.isNull(fallbackChatId)) and api.intToString(fallbackChatId) or "",
    senderHandle = "",
    senderName = "",
    senderType = "agent",
  }
end

local function cacheSenderHandle(msg)
  if
    not api.isPlainObject(msg.from)
    or not api.isSafeInteger(msg.from.id)
    or msg.from.id <= 0
    or type(msg.from.username) ~= "string"
  then
    return
  end
  local handle = api.trim(msg.from.username):gsub("^@+", ""):lower()
  if handle == "" then
    return
  end
  local uid = api.intToString(msg.from.id)
  if handleCache[handle] == uid then
    return
  end
  handleCache[handle] = uid
  pcall(function()
    kv.set(KV_HANDLE_PREFIX .. handle, uid)
  end)
end

-- Extract a Telegram message entity slice indexed in UTF-16 code units,
-- rejecting slices that cut through a UTF-16 surrogate pair or invalid UTF-8.
local function extractUtf16EntityText(text, entity)
  if type(text) ~= "string" or not api.isPlainObject(entity) then
    return nil
  end
  local offset = entity.offset
  local length = entity.length
  if not api.isInteger(offset) or offset < 0 or not api.isInteger(length) or length <= 0 then
    return nil
  end
  if not utf8.len(text) then
    return nil
  end
  local targetEnd = offset + length
  local utf16Pos = 0
  local startByte = nil
  local endByte = nil

  for bytePos, cp in utf8.codes(text) do
    -- Reject surrogate code points (strict UTF-16-LE parity).
    if cp >= 0xD800 and cp <= 0xDFFF then
      return nil
    end
    local units = cp > 0xFFFF and 2 or 1
    if startByte == nil then
      if utf16Pos == offset then
        startByte = bytePos
      elseif utf16Pos < offset and utf16Pos + units > offset then
        return nil
      end
    end
    utf16Pos = utf16Pos + units
    if startByte ~= nil and endByte == nil then
      if utf16Pos == targetEnd then
        local charBytes = cp < 0x80 and 1 or (cp < 0x800 and 2 or (cp < 0x10000 and 3 or 4))
        endByte = bytePos + charBytes - 1
        break
      elseif utf16Pos > targetEnd then
        return nil
      end
    end
  end

  if startByte == nil or endByte == nil then
    return nil
  end
  return text:sub(startByte, endByte)
end

local function explicitlyMentionsBot(text, entities, bot)
  if not bot or not api.isArray(entities) or #entities == 0 then
    return false
  end
  local botIdStr = tostring(bot.id)
  local botUserLower = tostring(bot.username or ""):lower()

  for i = 1, #entities do
    local ent = entities[i]
    if api.isPlainObject(ent) then
      if ent.type == "text_mention" then
        if api.isPlainObject(ent.user) and api.isSafeInteger(ent.user.id) and api.intToString(ent.user.id) == botIdStr then
          return true
        end
      elseif ent.type == "mention" or ent.type == "bot_command" then
        local entityText = extractUtf16EntityText(text, ent)
        if entityText ~= nil then
          if ent.type == "mention" then
            if #botUserLower > 0 and entityText:lower() == "@" .. botUserLower then
              return true
            end
          else
            -- bot_command: e.g. /start@mybot
            local atIdx = nil
            for j = #entityText, 1, -1 do
              if entityText:byte(j) == 64 then
                atIdx = j
                break
              end
            end
            if atIdx and #botUserLower > 0 and entityText:sub(atIdx + 1):lower() == botUserLower then
              return true
            end
          end
        end
      end
    end
  end
  return false
end

local function selectLargestPhoto(photos)
  if not api.isArray(photos) then
    return nil
  end
  local best = nil
  local bestSize = -2
  local bestArea = -2

  for i = 1, #photos do
    local item = photos[i]
    if api.isPlainObject(item) then
      local sizeScore = (api.isInteger(item.file_size) and item.file_size >= 0) and item.file_size or -1
      local areaScore = (api.isInteger(item.width) and item.width >= 0 and api.isInteger(item.height) and item.height >= 0)
        and (item.width * item.height)
        or -1
      if sizeScore > bestSize or (sizeScore == bestSize and areaScore > bestArea) then
        best = item
        bestSize = sizeScore
        bestArea = areaScore
      end
    end
  end
  return best
end

local function sourceFromFile(value, kind, fallbackName, defaultContentType)
  if not api.isPlainObject(value) then
    return nil
  end
  local fileId = value.file_id
  if type(fileId) ~= "string" or #fileId == 0 then
    return nil
  end
  local filename = (type(value.file_name) == "string" and #value.file_name > 0) and value.file_name or fallbackName
  local contentType = (type(value.mime_type) == "string" and #value.mime_type > 0) and value.mime_type or defaultContentType
  return {
    fileId = fileId,
    kind = kind,
    filename = filename,
    contentType = contentType or "",
  }
end

local function collectRichMedia(blocks, sources, messageLabel, depth, budget)
  if depth > MAX_RICH_DEPTH or not api.isArray(blocks) then
    return
  end
  for i = 1, #blocks do
    if budget.remaining <= 0 then
      return
    end
    local block = blocks[i]
    if api.isPlainObject(block) then
      budget.remaining = budget.remaining - 1

      local blockType = block.type
      if blockType == "photo" then
        local selected = selectLargestPhoto(block.photo)
        if selected then
          local src = sourceFromFile(selected, "photo", "photo-" .. messageLabel .. ".jpg", "image/jpeg")
          if src then
            sources[#sources + 1] = src
          end
        end
      else
        local spec = type(blockType) == "string" and RICH_MEDIA_SPECS[blockType] or nil
        if spec then
          local mediaObj = block[blockType]
          local src = sourceFromFile(
            mediaObj,
            blockType,
            blockType .. "-" .. messageLabel .. "." .. spec[1],
            spec[2]
          )
          if src then
            sources[#sources + 1] = src
          end
        end
      end

      local nested = {}
      if api.isArray(block.blocks) then
        for j = 1, #block.blocks do
          nested[#nested + 1] = block.blocks[j]
        end
      end
      if api.isArray(block.items) then
        for j = 1, #block.items do
          if budget.remaining <= 0 then
            break
          end
          local item = block.items[j]
          if api.isPlainObject(item) then
            budget.remaining = budget.remaining - 1
            if api.isArray(item.blocks) then
              for k = 1, #item.blocks do
                nested[#nested + 1] = item.blocks[k]
              end
            end
          end
        end
      end
      if #nested > 0 then
        collectRichMedia(nested, sources, messageLabel, depth + 1, budget)
      end
    end
  end
end

local MEDIA_FIELDS = {
  { "video", "video", "mp4", "video/mp4" },
  { "animation", "animation", "mp4", "video/mp4" },
  { "audio", "audio", "mp3", "audio/mpeg" },
  { "voice", "voice", "ogg", "audio/ogg" },
  { "video_note", "video_note", "mp4", "video/mp4" },
  { "document", "document", "bin", "" },
}

local function collectAttachmentSources(msg)
  local messageLabel = api.isSafeInteger(msg.message_id) and api.intToString(msg.message_id) or "message"
  local sources = {}

  local largestPhoto = selectLargestPhoto(msg.photo)
  if largestPhoto then
    local src = sourceFromFile(largestPhoto, "photo", "photo-" .. messageLabel .. ".jpg", "image/jpeg")
    if src then
      sources[#sources + 1] = src
    end
  end

  local animation = api.isPlainObject(msg.animation) and msg.animation or nil
  for i = 1, #MEDIA_FIELDS do
    local entry = MEDIA_FIELDS[i]
    local fieldName, kind, suffix, defaultMime = entry[1], entry[2], entry[3], entry[4]
    local val = msg[fieldName]
    if api.isPlainObject(val) then
      -- Deduplicate Telegram GIFs that appear as both msg.animation and msg.document with the same file_id.
      local isDupGif = fieldName == "document"
        and animation ~= nil
        and type(animation.file_id) == "string"
        and animation.file_id == val.file_id
      if not isDupGif then
        local src = sourceFromFile(val, kind, kind .. "-" .. messageLabel .. "." .. suffix, defaultMime)
        if src then
          sources[#sources + 1] = src
        end
      end
    end
  end

  if api.isPlainObject(msg.rich_message) and api.isArray(msg.rich_message.blocks) then
    collectRichMedia(msg.rich_message.blocks, sources, messageLabel, 0, { remaining = MAX_RICH_BLOCKS })
  end

  return sources
end

local function classifyAttachmentErrorKind(err)
  if api.isApiError(err) then
    return "TelegramApiError"
  end
  if api.isTransportError(err) then
    if err.timedOut then
      return "TimeoutError"
    end
    if err.aborted then
      return "AbortError"
    end
    return type(err.errorType) == "string" and #err.errorType > 0 and err.errorType or "NetworkError"
  end
  local msg = api.errorMessage(err):lower()
  if msg:find("timeout", 1, true) or msg:find("deadline", 1, true) or msg:find("timed out", 1, true) then
    return "TimeoutError"
  end
  if msg:find("too large", 1, true) or msg:find("exceed", 1, true) then
    return "SizeLimitError"
  end
  return "DownloadError"
end

-- 0.3 parity (attachments.py:132-164, F17/F116): emit lazy attachment descriptors during inbound
-- mapping WITHOUT downloading file bodies before conversation review approval and deduplication.
local function buildLazyAttachments(sources)
  local out = api.jsonArray({})
  if #sources == 0 then
    return out
  end
  for i = 1, #sources do
    local item = sources[i]
    out[#out + 1] = {
      ordinal = i,
      kind = item.kind or "",
      filename = item.filename,
      contentType = item.contentType or "",
      remoteRef = {
        fileId = item.fileId,
        kind = item.kind or "",
        filename = item.filename,
        contentType = item.contentType or "",
      },
    }
  end
  return out
end

-- 0.3 parity (F17/F125): host calls downloadAttachment ONLY after the conversation is approved
-- and the message is newly recorded; streams with maxBytes = 0 (unlimited, bounded only by Telegram).
local function downloadAttachment(req)
  local att = type(req) == "table" and type(req.attachment) == "table" and req.attachment or {}
  local filename = (type(att.filename) == "string" and #att.filename > 0) and att.filename or "attachment"
  local contentType = (type(att.contentType) == "string" and #att.contentType > 0) and att.contentType or ""
  if not client then
    return {
      filename = filename,
      contentType = contentType,
      errorReason = "telegram_attachment_failed:ChannelStopped",
    }
  end
  if not attachments then
    return {
      filename = filename,
      contentType = contentType,
      errorReason = "telegram_attachment_failed:PermissionError",
    }
  end
  local ref = nil
  if type(att.remoteRef) == "table" then
    ref = att.remoteRef
  elseif type(att.remoteRef) == "string" and #att.remoteRef > 0 then
    local decOk, parsed = pcall(json.decode, att.remoteRef)
    if decOk and type(parsed) == "table" then
      ref = parsed
    end
  end
  local fileId = (ref and type(ref.fileId) == "string" and #ref.fileId > 0) and ref.fileId or ""
  if fileId == "" then
    return {
      filename = filename,
      contentType = contentType,
      errorReason = "telegram_attachment_failed:MissingFileId",
    }
  end
  local ok, metaOrErr = pcall(function()
    local fileInfo = client:call("getFile", { file_id = fileId }, { timeoutMs = api.FILE_TIMEOUT_MS })
    if type(fileInfo.file_path) ~= "string" or #fileInfo.file_path == 0 then
      error("Telegram getFile omitted file_path")
    end
    local dlOpts = {
      url = client:fileUrl(fileInfo.file_path),
      filename = filename,
      timeoutMs = api.FILE_TIMEOUT_MS,
      maxBytes = 0,
    }
    if #contentType > 0 then
      dlOpts.contentType = contentType
    end
    return attachments.download(dlOpts)
  end)
  if ok then
    local meta = metaOrErr
    return {
      attachmentId = meta.attachmentId,
      filename = (type(meta.filename) == "string" and #meta.filename > 0) and meta.filename or filename,
      contentType = (type(meta.contentType) == "string" and #meta.contentType > 0) and meta.contentType or contentType,
      sizeBytes = meta.size,
      sha256 = meta.sha256,
    }
  end
  local reason = client and client:redact(api.errorMessage(metaOrErr)) or api.errorMessage(metaOrErr)
  local sanitizedReason = "telegram_attachment_failed:" .. classifyAttachmentErrorKind(metaOrErr)
  log.warn("telegram attachment download failed", {
    fileId = fileId,
    filename = filename,
    error = reason,
  })
  return {
    filename = filename,
    contentType = contentType,
    errorReason = sanitizedReason,
  }
end

local function filterPlainObjects(list)
  local out = {}
  if not api.isArray(list) then
    return out
  end
  for i = 1, #list do
    if api.isPlainObject(list[i]) then
      out[#out + 1] = list[i]
    end
  end
  return out
end

local function extractInboundContent(msg, opts)
  opts = type(opts) == "table" and opts or {}
  local body = nil
  local entities = {}

  if type(msg.text) == "string" and #msg.text > 0 then
    body = msg.text
    entities = filterPlainObjects(msg.entities)
  elseif type(msg.caption) == "string" and #msg.caption > 0 then
    body = msg.caption
    entities = filterPlainObjects(msg.caption_entities)
  end

  local richMentionsAgent = false
  if api.isPlainObject(msg.rich_message) then
    local richView = markdown.renderRichMessage(msg.rich_message, {
      botId = botIdentity and botIdentity.id or "",
      botUsername = botIdentity and botIdentity.username or "",
    })
    richMentionsAgent = richView.mentionsAgent
    -- 0.3 parity: preserve inbound rich_message even when rendered text is empty.
    if body == nil then
      body = richView.body
    end
  end

  local sources = collectAttachmentSources(msg)
  local attList = buildLazyAttachments(sources)

  if body == nil then
    if #attList == 0 and #sources == 0 then
      return nil
    end
    body = ""
  end

  return {
    body = body,
    entities = entities,
    richMentionsAgent = richMentionsAgent,
    attachments = attList,
  }
end

local function emitReplyBackfill(reply, ctx)
  if not api.isPlainObject(reply) or not api.isPlainObject(reply.chat) or reply.chat.id ~= ctx.chatId then
    return ""
  end
  local replyMsgId = reply.message_id
  if not api.isSafeInteger(replyMsgId) or replyMsgId < 0 then
    return ""
  end
  local replyTopicId = extractTopicId(reply, ctx.topicId)
  if replyTopicId == nil or replyTopicId ~= ctx.topicId then
    return ""
  end

  cacheSenderHandle(reply)

  -- 0.3 parity (channel.py:891-914, F17/F116): preserve lazy attachment descriptors on quoted messages;
  -- host deduplication skips re-downloading already imported messages.
  local content = extractInboundContent(reply)
  if not content then
    return api.intToString(replyMsgId)
  end

  local sender = extractSender(reply, ctx.chatId)
  local replyDate = reply.date
  local timestampMs = (api.isSafeInteger(replyDate) and replyDate >= 0) and (replyDate * 1000) or time.nowMs()

  local ev = {
    type = "message",
    target = ctx.target,
    conversationKey = ctx.convKey,
    kind = ctx.kind,
    displayName = ctx.displayName,
    providerMsgId = api.intToString(replyMsgId),
    senderId = sender.senderId,
    senderHandle = sender.senderHandle,
    senderName = sender.senderName,
    senderType = sender.senderType,
    body = content.body,
    replyToId = "",
    editOfId = "",
    editVersion = "",
    mentionsAgent = false,
    silent = true,
    timestampMs = timestampMs,
    attachments = content.attachments,
  }
  if ctx.parentConvKey and #ctx.parentConvKey > 0 then
    ev.parentConversationKey = ctx.parentConvKey
    if ctx.parentTarget and #ctx.parentTarget > 0 then
      ev.parentTarget = ctx.parentTarget
    end
    if ctx.parentDisplayName and #ctx.parentDisplayName > 0 then
      ev.parentDisplayName = ctx.parentDisplayName
    end
  end
  if ctx.approved then
    ev.meta = { review = "approved" }
  end
  emitFn(ev)
  return api.intToString(replyMsgId)
end

local function handleMessageUpdate(msg, isEdit, updateId)
  if not api.isPlainObject(msg) or not api.isPlainObject(msg.chat) or not emitFn then
    emitAudit("channel.update.filtered", { update_id = updateId, reason = "missing_chat" }, nil, "debug")
    return
  end
  if
    api.isPlainObject(msg.from)
    and botIdentity
    and type(msg.from.id) == "number"
    and api.intToString(msg.from.id) == tostring(botIdentity.id)
  then
    emitAudit("channel.update.filtered", { update_id = updateId, reason = "self_message" }, nil, "debug")
    return
  end

  local chat = msg.chat
  if not ALLOWED_CHAT_TYPES[chat.type] then
    emitAudit("channel.update.filtered", { update_id = updateId, reason = "unsupported_chat_type", chat_type = tostring(chat.type or "") }, nil, "debug")
    return
  end

  local chatId = chat.id
  local messageId = msg.message_id
  if isEdit and (api.isNull(msg.edit_date) or not api.isSafeInteger(msg.edit_date) or msg.edit_date < 0) then
    emitAudit("channel.update.filtered", { update_id = updateId, reason = "missing_edit_date" }, nil, "debug")
    return
  end
  local tsSec = isEdit and msg.edit_date or msg.date
  local topicId = extractTopicId(msg, 0)
  if
    not api.isSafeInteger(chatId)
    or chatId == 0
    or not api.isSafeInteger(messageId)
    or messageId < 0
    or not api.isSafeInteger(tsSec)
    or tsSec < 0
    or topicId == nil
  then
    emitAudit("channel.update.filtered", { update_id = updateId, reason = "invalid_message_fields" }, nil, "debug")
    return
  end

  if topicId == 0 and api.isPlainObject(msg.forum_topic_created) and messageId > 0 then
    topicId = math.tointeger(messageId) or messageId
  end

  -- Update topic name and username caches even on service messages without text/attachments.
  local topicName = resolveTopicName(msg, chatId, topicId)
  cacheSenderHandle(msg)

  -- 0.3 parity (channel.py:819-835, F17/F116): include lazy attachment descriptors on BOTH normal and edited messages.
  local content = extractInboundContent(msg)
  if not content then
    emitAudit("channel.update.filtered", { update_id = updateId, reason = "empty_content" }, nil, "debug")
    return
  end

  local botId = botIdentity and botIdentity.id or ""
  -- 0.3 parity: preserve private-chat message_thread_id (Bot API 9.x private topics) as well as group topics.
  local effectiveTopicId = topicId
  local target = api.formatTarget(chat.type, chatId, effectiveTopicId)
  local convKey = api.canonicalConversationKey(target, botId)
  local parentConvKey = api.parentConversationKeyFor(chat.type, chatId, effectiveTopicId, botId)
  local parentTarget = #parentConvKey > 0 and api.formatTarget("group", chatId, 0) or ""
  local parentDisplayName = #parentConvKey > 0 and displayNameForChat(chat, "") or ""
  local kind = chat.type == "private" and "dm" or (effectiveTopicId > 0 and "thread" or "group")
  local displayName = displayNameForChat(chat, topicName)
  local sender = extractSender(msg, chatId)

  local explicitMention = content.richMentionsAgent or explicitlyMentionsBot(content.body, content.entities, botIdentity)
  local replyToBot = api.isPlainObject(msg.reply_to_message)
    and api.isPlainObject(msg.reply_to_message.from)
    and botIdentity ~= nil
    and type(msg.reply_to_message.from.id) == "number"
    and api.intToString(msg.reply_to_message.from.id) == tostring(botIdentity.id)
  local addressedToBot = explicitMention or replyToBot

  local historical = startedAtSec > 0 and tsSec < startedAtSec
  local silent = historical and (not addressedToBot)

  -- 0.3 parity (channel.py:678-686,740-805): for forum topic messages, check parent group review
  -- status; if the parent group has no conversation yet, emit a main-group placeholder message first,
  -- and only auto-approve the topic when the parent group is already approved.
  local topicApproved = false
  if chat.type ~= "private" and effectiveTopicId > 0 and #parentConvKey > 0 then
    local parentReview = nil
    if reviewMod and type(reviewMod.status) == "function" then
      local rOk, rStatus = pcall(reviewMod.status, parentConvKey)
      if rOk and type(rStatus) == "string" and #rStatus > 0 then
        parentReview = rStatus
      end
    end
    if parentReview == nil and not groupMessagesEmitted[chatId] then
      groupMessagesEmitted[chatId] = true
      emitFn({
        type = "message",
        target = parentTarget,
        conversationKey = parentConvKey,
        kind = "group",
        displayName = parentDisplayName,
        providerMsgId = "group:" .. api.intToString(chatId),
        senderId = sender.senderId,
        senderHandle = sender.senderHandle,
        senderName = sender.senderName,
        senderType = sender.senderType,
        body = #parentDisplayName > 0 and parentDisplayName or api.intToString(chatId),
        replyToId = "",
        editOfId = "",
        editVersion = "",
        mentionsAgent = true,
        silent = false,
        timestampMs = time.nowMs(),
        meta = {
          telegram_event_type = "group",
          sender_kind = sender.senderType,
        },
      })
    end
    topicApproved = (parentReview == "approved")
  end

  local replyToId = ""
  if api.isPlainObject(msg.reply_to_message) then
    replyToId = emitReplyBackfill(msg.reply_to_message, {
      chatId = chatId,
      topicId = effectiveTopicId,
      target = target,
      convKey = convKey,
      parentConvKey = parentConvKey,
      parentTarget = parentTarget,
      parentDisplayName = parentDisplayName,
      kind = kind,
      displayName = displayName,
      approved = topicApproved,
    })
  end

  local editVersion = ""
  if isEdit then
    local v = tonumber(msg.edit_date) or tonumber(tsSec) or 1
    if v == 0 then
      v = 1
    end
    editVersion = api.intToString(math.tointeger(v) or math.floor(v))
  end

  local ev = {
    type = "message",
    target = target,
    conversationKey = convKey,
    kind = kind,
    displayName = displayName,
    providerMsgId = api.intToString(messageId),
    senderId = sender.senderId,
    senderHandle = sender.senderHandle,
    senderName = sender.senderName,
    senderType = sender.senderType,
    body = content.body,
    replyToId = replyToId,
    editOfId = isEdit and api.intToString(messageId) or "",
    editVersion = editVersion,
    mentionsAgent = addressedToBot,
    silent = silent,
    timestampMs = tsSec * 1000,
    attachments = content.attachments,
  }
  if #parentConvKey > 0 then
    ev.parentConversationKey = parentConvKey
    if #parentTarget > 0 then
      ev.parentTarget = parentTarget
    end
    if #parentDisplayName > 0 then
      ev.parentDisplayName = parentDisplayName
    end
  end
  if topicApproved then
    ev.meta = { review = "approved" }
  end
  emitFn(ev)
end

local function answerCallbackSafe(queryId, text, showAlert)
  if not client or not queryId or #queryId == 0 then
    emitAudit("channel.approval.callback.answer_failed", {}, { kind = "channel_stopped", message = "channel stopped" })
    return
  end
  local ok, err = pcall(function()
    local payload = {
      callback_query_id = queryId,
      show_alert = showAlert == true,
    }
    if (not api.isNull(text)) and #tostring(text) > 0 then
      payload.text = api.utf16Slice(tostring(text), 200)
    end
    client:call("answerCallbackQuery", payload, { timeoutMs = api.CALLBACK_TIMEOUT_MS })
  end)
  if not ok then
    emitAudit("channel.approval.callback.answer_failed", {}, err)
    log.warn("telegram answerCallbackQuery failed", {
      error = client and client:redact(api.errorMessage(err)) or api.errorMessage(err),
    })
  end
end

local function closePromptMessage(entry, statusLabel, timeoutMs)
  timeoutMs = timeoutMs or api.CALLBACK_TIMEOUT_MS
  if not client or not entry or not entry.chatId or not entry.messageId then
    return
  end
  local updatedMarkdown = entry.baseMarkdown .. "\n\n" .. tostring(statusLabel)
  local ok, err = pcall(function()
    local richOk, richErr = pcall(function()
      client:call("editMessageText", {
        chat_id = entry.chatId,
        message_id = entry.messageId,
        reply_markup = { inline_keyboard = api.jsonArray({}) },
        rich_message = {
          markdown = updatedMarkdown,
          skip_entity_detection = true,
        },
      }, { timeoutMs = timeoutMs })
    end)
    if richOk then
      return
    end
    if not outbound.isRichMarkdownRejection(richErr) then
      error(richErr)
    end
    client:call("editMessageText", {
      chat_id = entry.chatId,
      message_id = entry.messageId,
      reply_markup = { inline_keyboard = api.jsonArray({}) },
      rich_message = outbound.plainRichMessage(updatedMarkdown),
    }, { timeoutMs = timeoutMs })
  end)
  if not ok then
    emitAudit("channel.approval.edit_failed", {
      provider_thread_id = entry.target,
      prompt_id = entry.promptId,
    }, err)
    log.warn("telegram editMessageText cleanup failed", {
      promptId = entry.promptId,
      error = client and client:redact(api.errorMessage(err)) or api.errorMessage(err),
    })
  end
end

local function clearPromptEntry(token)
  local entry = activePrompts[token]
  if not entry then
    return nil
  end
  activePrompts[token] = nil
  if promptTokensById[entry.promptId] == token then
    promptTokensById[entry.promptId] = nil
  end
  if entry.timeoutTimer then
    pcall(function()
      entry.timeoutTimer:cancel()
    end)
    entry.timeoutTimer = nil
  end
  return entry
end

-- 0.3 parity (approval.py:292-303, 477-481, F120/F121): audit rejection and schedule callback ACK
-- asynchronously on a background task so pollLoop never stalls waiting on Telegram network round-trips.
local function rejectCallbackAsync(queryId, reason, text, showAlert, entry)
  emitAudit("channel.approval.callback.rejected", {
    reason = reason,
    provider_thread_id = entry and entry.target or nil,
  }, nil, "warn")
  if queryId and #queryId > 0 then
    task.fork(function()
      answerCallbackSafe(queryId, text, showAlert)
    end)
  end
end

local function handleCallbackQuery(query)
  if not api.isPlainObject(query) or not emitFn then
    return
  end
  local queryId = (type(query.id) == "string" and #query.id > 0) and query.id or ""
  if queryId == "" then
    emitAudit("channel.approval.callback.rejected", { reason = "invalid_callback_query_id" }, nil, "warn")
    return
  end

  local data = type(query.data) == "string" and query.data or ""
  if data:sub(1, 4) ~= "bcn:" then
    emitAudit("channel.approval.callback.rejected", { reason = "unrecognized_callback_data" }, nil, "debug")
    return
  end
  local secondColon = data:find(":", 5, true)
  if not secondColon then
    rejectCallbackAsync(queryId, "invalid_callback_data", "Unknown action", false, nil)
    return
  end
  local token = data:sub(5, secondColon - 1)
  local actionKey = data:sub(secondColon + 1)
  if token == "" or actionKey == "" then
    rejectCallbackAsync(queryId, "invalid_callback_data", "Unknown action", false, nil)
    return
  end

  local entry = activePrompts[token]
  if not entry then
    local reason = resolvedPromptTokens[token] ~= nil and "approval_callback_already_resolved" or "approval_callback_unknown_token"
    local replyText = resolvedPromptTokens[token] ~= nil and "Already decided" or "This prompt has expired."
    rejectCallbackAsync(queryId, reason, replyText, false, nil)
    return
  end

  local msg = query.message
  local sender = query.from
  if not api.isPlainObject(msg) or not api.isPlainObject(sender) then
    rejectCallbackAsync(queryId, "approval_callback_route_mismatch", "This prompt is no longer valid.", false, entry)
    return
  end

  -- Verify chat.id, topic_id, and message_id match the original prompt message.
  local msgChatId = api.isPlainObject(msg.chat) and msg.chat.id or nil
  local msgId = msg.message_id
  local msgTopicId = extractTopicId(msg, 0)
  local expectedTopicId = entry.topicId or 0
  if
    not api.isSafeInteger(msgChatId)
    or api.intToString(msgChatId) ~= tostring(entry.chatId)
    or not api.isSafeInteger(msgId)
    or msgId <= 0
    or msgTopicId == nil
    or msgTopicId ~= expectedTopicId
    or (entry.messageId ~= nil and msgId ~= entry.messageId)
  then
    local reason = (entry.messageId ~= nil and msgId ~= entry.messageId)
      and "approval_callback_message_mismatch"
      or "approval_callback_route_mismatch"
    rejectCallbackAsync(queryId, reason, "This prompt is no longer valid.", false, entry)
    return
  end
  entry.messageId = math.tointeger(msgId) or msgId

  -- Fail-closed actor verification: reject when allowedActorId is missing or mismatched.
  local responderId = api.isSafeInteger(sender.id) and api.intToString(sender.id) or ""
  if entry.allowedActorId == "" or responderId == "" or responderId ~= entry.allowedActorId then
    rejectCallbackAsync(queryId, "approval_callback_sender_mismatch", "Only the requester can respond to this prompt.", true, entry)
    return
  end

  local action = entry.actionByKey[actionKey]
  if not action then
    rejectCallbackAsync(queryId, "unknown_action", "Unknown action", false, entry)
    return
  end

  clearPromptEntry(token)
  rememberResolvedToken(token, action.label)

  emitFn({
    type = "interaction_response",
    promptId = entry.promptId,
    actionId = action.id,
    responderId = responderId,
    target = entry.target,
    timestampMs = time.nowMs(),
  })

  -- 0.3 parity (approval.py:371-394): run callback ACK and card cleanup asynchronously so pollLoop never stalls.
  task.fork(function()
    awaitAllSettled({
      function()
        answerCallbackSafe(queryId, action.label, false)
      end,
      function()
        closePromptMessage(entry, action.label)
      end,
    })
  end)
end

local function clearTypingState()
  typingInFlight = {}
end

local function pollLoop()
  local offset = nil
  local backoffMs = 1000
  local hadPollError = false
  local pollHttpTimeoutMs = (pollTimeoutSec + 10) * 1000

  while (not stopping) and client do
    local currentAbort = api.newAbortSignal()
    pollAbort = currentAbort

    local reqPayload = {
      limit = 100,
      timeout = pollTimeoutSec,
      allowed_updates = api.jsonArray({ "message", "edited_message", "callback_query" }),
    }
    if offset ~= nil then
      reqPayload.offset = offset
    end

    local ok, updatesOrErr = pcall(function()
      return client:call("getUpdates", reqPayload, {
        timeoutMs = pollHttpTimeoutMs,
        signal = currentAbort,
      })
    end)
    if pollAbort == currentAbort then
      pollAbort = nil
    end

    if ok then
      local updates = updatesOrErr
      backoffMs = 1000
      if hadPollError then
        hadPollError = false
        if emitFn and botIdentity and not stopping then
          emitAudit("channel.connection.connected", { identity = botIdentity }, nil, "info")
          emitFn({
            type = "connected",
            identity = botIdentity,
            timestampMs = time.nowMs(),
          })
        end
      end

      for i = 1, #updates do
        if stopping then
          break
        end
        local upd = updates[i]
        local updateId = upd.update_id
        if not api.isSafeInteger(updateId) or updateId < 0 then
          emitAudit("channel.update.filtered", { update_id = nil, reason = "invalid_update_id" }, nil, "warn")
          log.warn("telegram update filtered: invalid update_id")
        else
          local hOk, hErr = pcall(function()
            if api.isPlainObject(upd.message) then
              handleMessageUpdate(upd.message, false, updateId)
            elseif api.isPlainObject(upd.edited_message) then
              handleMessageUpdate(upd.edited_message, true, updateId)
            elseif api.isPlainObject(upd.callback_query) then
              handleCallbackQuery(upd.callback_query)
            else
              emitAudit("channel.update.filtered", { update_id = updateId, reason = "unsupported_update_type" }, nil, "debug")
            end
          end)
          if not hOk then
            emitAudit("channel.update.filtered", { update_id = updateId, reason = "handler_error" }, hErr)
            log.warn("telegram update handler error", {
              updateId = updateId,
              error = client and client:redact(api.errorMessage(hErr)) or api.errorMessage(hErr),
            })
          end

          local nextOffset = (math.tointeger(updateId) or updateId) + 1
          if offset == nil or nextOffset > offset then
            offset = nextOffset
          end
        end
      end
    else
      local err = updatesOrErr
      if stopping or (api.isTransportError(err) and err.aborted) then
        break
      end
      hadPollError = true
      local retryMs = (api.isApiError(err) and err.retryAfter ~= nil and err.retryAfter > 0)
        and (err.retryAfter * 1000)
        or backoffMs
      backoffMs = math.min(backoffMs * 2, MAX_BACKOFF_MS)
      local safeErr = client and client:redact(api.errorMessage(err)) or api.errorMessage(err)
      emitAudit("channel.connection.failed", { retry_in_ms = retryMs }, err)
      log.warn("telegram getUpdates error, retrying", {
        error = safeErr,
        retryMs = retryMs,
      })
      if emitFn then
        emitFn({
          type = "error",
          error = safeErr,
          retryInMs = retryMs,
          timestampMs = time.nowMs(),
        })
      end
      interruptibleSleep(retryMs)
    end
  end
end

local function validateBotIdentity(me)
  if not api.isPlainObject(me) then
    error("telegram: getMe returned an invalid bot identity")
  end
  local id = me.id
  local isBot = me.is_bot
  local firstName = me.first_name
  local username = me.username
  if
    not api.isSafeInteger(id)
    or id <= 0
    or isBot ~= true
    or type(firstName) ~= "string"
    or #firstName == 0
    or ((not api.isNull(username)) and (type(username) ~= "string" or #username == 0))
  then
    error("telegram: getMe returned an invalid bot identity")
  end
  local cleanUsername = type(username) == "string" and username or ""
  return {
    id = api.intToString(id),
    name = #cleanUsername > 0 and (cleanUsername .. "(" .. firstName .. ")") or firstName,
    username = cleanUsername,
    firstName = firstName,
  }
end

local function connect(_ctx, config, emit)
  local cfg = type(config) == "table" and config or {}
  local secretToken = secrets.get("token")
  local token = api.trim((type(secretToken) == "string" and #secretToken > 0) and secretToken or cfg.token)
  if token == "" then
    error("telegram: token is required")
  end
  secrets.register(token)

  local apiBase = "https://api.telegram.org"
  pollTimeoutSec = DEFAULT_POLL_TIMEOUT_SEC

  client = api.newClient(token, apiBase)
  emitFn = emit
  stopping = false
  startedAtSec = math.floor(time.nowMs() / 1000)
  topicNameCache = {}
  handleCache = {}
  activePrompts = {}
  promptTokensById = {}
  resolvedPromptTokens = {}
  resolvedTokenOrder = {}
  groupMessagesEmitted = {}
  clearTypingState()

  local deadlineMs = timers.nowMs() + STARTUP_TIMEOUT_MS
  local backoffMs = 1000
  local me = nil

  local ok, err = pcall(function()
    while true do
      if stopping then
        error("telegram: disconnected during startup")
      end
      local remainingMs = deadlineMs - timers.nowMs()
      if remainingMs <= 0 then
        error("telegram: startup deadline expired")
      end

      -- 0.3 parity (channel.py:215-239, F118): pass full remaining startup budget to getMe and
      -- retry ALL TelegramApiError (including 401) and transport errors with exponential backoff.
      local currentAbort = api.newAbortSignal()
      connectAbort = currentAbort
      local callOk, resOrErr = pcall(function()
        return client:call("getMe", {}, {
          timeoutMs = remainingMs,
          signal = currentAbort,
        })
      end)
      if connectAbort == currentAbort then
        connectAbort = nil
      end

      if callOk then
        me = resOrErr
        break
      end

      if stopping or (api.isTransportError(resOrErr) and resOrErr.aborted) then
        error("telegram: disconnected during startup")
      end
      local safeErr = client:redact(api.errorMessage(resOrErr))
      local delayMs = (api.isApiError(resOrErr) and resOrErr.retryAfter ~= nil and resOrErr.retryAfter > 0)
        and (resOrErr.retryAfter * 1000)
        or backoffMs
      if timers.nowMs() + delayMs >= deadlineMs then
        emitAudit("channel.connection.failed", { retry_in_ms = nil }, resOrErr)
        if emitFn then
          emitFn({
            type = "error",
            error = safeErr,
            timestampMs = time.nowMs(),
          })
        end
        error(safeErr)
      end
      backoffMs = math.min(backoffMs * 2, MAX_BACKOFF_MS)
      emitAudit("channel.connection.failed", { retry_in_ms = delayMs }, resOrErr)
      if emitFn then
        emitFn({
          type = "error",
          error = safeErr,
          retryInMs = delayMs,
          timestampMs = time.nowMs(),
        })
      end
      log.warn("telegram getMe failed, retrying", { error = safeErr, retryMs = delayMs })
      interruptibleSleep(delayMs)
    end

    botIdentity = validateBotIdentity(me)
  end)

  if not ok then
    client = nil
    emitFn = nil
    botIdentity = nil
    error(api.errorMessage(err))
  end

  emitAudit("channel.connection.connected", { identity = botIdentity }, nil, "info")
  emit({
    type = "connected",
    identity = botIdentity,
    timestampMs = time.nowMs(),
  })
  task.fork(pollLoop)
end

local function send(request, onDelivery)
  return outbound.sendOutbound(client, request, {
    botId = botIdentity and botIdentity.id or "",
    onDelivery = onDelivery,
    isStopping = function()
      return stopping
    end,
  })
end

local function disconnect()
  stopping = true
  if connectAbort then
    pcall(function()
      connectAbort:abort()
    end)
    connectAbort = nil
  end
  if pollAbort then
    pcall(function()
      pollAbort:abort()
    end)
    pollAbort = nil
  end
  if activeSleepTimer then
    pcall(function()
      activeSleepTimer:cancel()
    end)
    activeSleepTimer = nil
  end

  clearTypingState()
  groupMessagesEmitted = {}

  -- Clean up all active prompts by clearing their inline keyboards and appending status text.
  local pendingEntries = {}
  for _, entry in pairs(activePrompts) do
    pendingEntries[#pendingEntries + 1] = entry
  end
  for i = 1, #pendingEntries do
    local entry = pendingEntries[i]
    clearPromptEntry(entry.token)
    rememberResolvedToken(entry.token, "Channel disconnected")
  end
  activePrompts = {}
  promptTokensById = {}

  if client and #pendingEntries > 0 then
    local fns = {}
    for i = 1, #pendingEntries do
      local entry = pendingEntries[i]
      fns[i] = function()
        closePromptMessage(entry, "Channel disconnected", DISCONNECT_EDIT_TIMEOUT_MS)
      end
    end
    awaitAllSettled(fns)
  end

  if emitFn then
    emitFn({
      type = "disconnected",
      timestampMs = time.nowMs(),
    })
  end
  client = nil
  emitFn = nil
  botIdentity = nil
end

-- 0.3 parity (channel.py:320-346, F119): trigger sendChatAction("typing") ONLY on the exact 0.3
-- activity allowlist, deduplicating strictly by per-target in-flight request (no fixed 4s cooldown).
local TYPING_TRIGGER_EVENTS = {
  content_delta = true,
  text_delta = true,
  thought_delta = true,
  context_compaction_started = true,
  context_compaction_completed = true,
  compaction_started = true,
  compaction_completed = true,
  tool_started = true,
  tool_call_started = true,
  tool_completed = true,
  tool_call_completed = true,
  tool_failed = true,
  tool_call_failed = true,
  tool_text_delta = true,
  tool_call_text_delta = true,
  tool_patch_updated = true,
  tool_call_patch_updated = true,
  tool_interaction = true,
  tool_call_interaction = true,
  usage_updated = true,
}

local function onTurnEvent(event)
  if type(event) ~= "table" or not client or stopping then
    return
  end
  local evType = api.trim(event.type):lower()
  if not TYPING_TRIGGER_EVENTS[evType] then
    return
  end
  local target = api.trim(event.target)
  if target == "" then
    return
  end
  local ok, parsed, targetKey = pcall(function()
    local botId = botIdentity and botIdentity.id or ""
    return api.parseTarget(target), api.canonicalConversationKey(target, botId)
  end)
  if not ok then
    return
  end
  if typingInFlight[targetKey] then
    return
  end
  typingInFlight[targetKey] = true

  local activeClient = client
  task.fork(function()
    local sendOk, sendErr = pcall(function()
      if stopping or client ~= activeClient or not activeClient then
        return
      end
      local payload = {
        chat_id = parsed.chatId,
        action = "typing",
      }
      if parsed.topicId then
        payload.message_thread_id = parsed.topicId
      end
      activeClient:call("sendChatAction", payload, { timeoutMs = api.TYPING_TIMEOUT_MS })
    end)
    typingInFlight[targetKey] = nil
    if not sendOk then
      emitAudit("channel.typing.failed", {
        provider_thread_id = targetKey,
        target_kind = parsed.kind,
      }, sendErr)
      log.warn("telegram sendChatAction failed", {
        target = target,
        error = activeClient:redact(api.errorMessage(sendErr)),
      })
    end
  end)
end

-- Dynamic Markdown code fence strictly longer than any backtick run in text
-- (0.3 approval.py:539-577 parity so shell commands render verbatim without Markdown mangling).
local function markdownFence(text)
  local maxRun = 2
  for run in tostring(text or ""):gmatch("`+") do
    if #run > maxRun then
      maxRun = #run
    end
  end
  return string.rep("`", maxRun + 1)
end

local CANCEL_REASON_LABELS = {
  turn_ended = "Turn ended",
  timeout = "Timed out",
  session_closed = "Session closed",
  channel_stopped = "Channel disconnected",
  cancelled = "Cancelled",
  canceled = "Cancelled",
}

local function formatCancelLabel(reason)
  local raw = api.trim(reason)
  if raw == "" then
    return "Cancelled"
  end
  local mapped = CANCEL_REASON_LABELS[raw:lower()]
  if mapped then
    return mapped
  end
  return "Cancelled: " .. raw
end

local function promptInteraction(prompt)
  if not client then
    error("telegram: not connected")
  end
  prompt = type(prompt) == "table" and prompt or {}
  local promptId = api.trim(prompt.promptId)
  if promptId == "" then
    error("telegram: promptId is required")
  end
  if promptTokensById[promptId] ~= nil then
    error("telegram: interaction prompt is already pending")
  end

  local parsed = api.parseTarget(prompt.target)
  local currentBotId = botIdentity and botIdentity.id or ""
  if parsed.botId and parsed.botId ~= "" and currentBotId ~= "" and parsed.botId ~= currentBotId then
    error("telegram: approval route belongs to another bot")
  end
  local token = generatePromptToken()
  local actions = api.isArray(prompt.actions) and prompt.actions or {}
  local actionByKey = {}
  local buttons = {}

  for i = 1, #actions do
    local a = actions[i]
    if type(a) == "table" then
      local id = (not api.isNull(a.id)) and tostring(a.id) or ""
      local label = (not api.isNull(a.label) and tostring(a.label) ~= "") and tostring(a.label) or id
      if id ~= "" then
        local actionKey = id
        local callbackData = "bcn:" .. token .. ":" .. actionKey
        if #callbackData > 64 then
          actionKey = "a" .. tostring(i - 1)
          callbackData = "bcn:" .. token .. ":" .. actionKey
        end
        actionByKey[actionKey] = { id = id, label = label }
        buttons[#buttons + 1] = {
          text = label,
          callback_data = callbackData,
        }
      end
    end
  end

  local inlineKeyboard = api.jsonArray({})
  if #buttons > 0 then
    if #buttons <= 3 then
      inlineKeyboard[1] = api.jsonArray(buttons)
    else
      for i = 1, #buttons, 2 do
        local row = api.jsonArray({})
        row[1] = buttons[i]
        if buttons[i + 1] then
          row[2] = buttons[i + 1]
        end
        inlineKeyboard[#inlineKeyboard + 1] = row
      end
    end
  end

  local rawTitle = api.trim(prompt.title)
  local rawBody = api.trim(prompt.body)
  local titlePart = rawTitle ~= "" and ("## " .. api.utf8ByteSlice(rawTitle, 1024)) or ""
  -- Reserve space for title, separator, dynamic fence wrapper, and later status redraw footer
  -- while enforcing outbound.MAX_RICH_MARKDOWN_BYTES in UTF-8 bytes (not UTF-16 code units).
  local maxApprovalBytes = outbound.MAX_RICH_MARKDOWN_BYTES - 512
  local fence = rawBody ~= "" and markdownFence(rawBody) or ""
  local overhead = (titlePart ~= "" and (#titlePart + 2) or 0) + (rawBody ~= "" and (#fence * 2 + 2) or 0)
  local bodyBudget = math.max(0, maxApprovalBytes - overhead)
  local clippedBody = rawBody
  if #clippedBody > bodyBudget then
    local ellipsis = "…"
    local sliceBudget = math.max(0, bodyBudget - #ellipsis)
    clippedBody = api.utf8ByteSlice(clippedBody, sliceBudget) .. ellipsis
    fence = markdownFence(clippedBody)
  end
  local mdParts = {}
  if titlePart ~= "" then
    mdParts[#mdParts + 1] = titlePart
  end
  if clippedBody ~= "" then
    mdParts[#mdParts + 1] = fence .. "\n" .. clippedBody .. "\n" .. fence
  end
  local baseMarkdown = #mdParts > 0 and table.concat(mdParts, "\n\n") or "## Confirmation required"

  local basePayload = {
    chat_id = parsed.chatId,
    reply_markup = { inline_keyboard = inlineKeyboard },
  }
  if parsed.topicId then
    basePayload.message_thread_id = parsed.topicId
  end
  if (not api.isNull(prompt.replyToId)) and api.trim(prompt.replyToId) ~= "" then
    -- 0.3 parity (approval.py:206-207, F123): reject invalid non-positive replyToId instead of swallowing it,
    -- and pass only message_id (no allow_sending_without_reply).
    local replyId = outbound.parseReplyToId(prompt.replyToId)
    if replyId ~= nil then
      basePayload.reply_parameters = {
        message_id = replyId,
      }
    end
  end

  local entry = {
    token = token,
    promptId = promptId,
    allowedActorId = (not api.isNull(prompt.allowedActorId)) and api.trim(prompt.allowedActorId) or "",
    target = tostring(prompt.target),
    chatId = parsed.chatId,
    topicId = parsed.topicId or 0,
    messageId = nil,
    baseMarkdown = baseMarkdown,
    actionByKey = actionByKey,
    timeoutTimer = nil,
  }

  activePrompts[token] = entry
  promptTokensById[promptId] = token

  local sendOk, sendErr = pcall(function()
    local richPayload = {}
    for k, v in pairs(basePayload) do
      richPayload[k] = v
    end
    richPayload.rich_message = {
      markdown = baseMarkdown,
      skip_entity_detection = true,
    }

    local res
    local rOk, rRes = pcall(function()
      return client:call("sendRichMessage", richPayload)
    end)
    if rOk then
      res = rRes
    else
      if not outbound.isRichMarkdownRejection(rRes) then
        error(rRes)
      end
      local plainPayload = {}
      for k, v in pairs(basePayload) do
        plainPayload[k] = v
      end
      plainPayload.rich_message = outbound.plainRichMessage(baseMarkdown)
      res = client:call("sendRichMessage", plainPayload)
    end

    local messageId = (type(res) == "table" and api.isSafeInteger(res.message_id) and res.message_id > 0)
      and (math.tointeger(res.message_id) or res.message_id)
      or nil
    if messageId == nil then
      error("telegram: interaction prompt has no valid message_id")
    end
    if entry.messageId ~= nil and entry.messageId ~= messageId then
      error("telegram: interaction prompt message correlation mismatch")
    end
    entry.messageId = messageId
  end)

  if not sendOk then
    clearPromptEntry(token)
    error(client:redact(api.errorMessage(sendErr)))
  end

  -- If already resolved or cancelled while sendMessage was in flight, do not arm timeout timer.
  if activePrompts[token] ~= entry then
    return
  end

  local timeoutMs = (not api.isNull(prompt.timeoutMs)) and tonumber(prompt.timeoutMs) or nil
  if api.isFiniteNumber(timeoutMs) and timeoutMs > 0 then
    entry.timeoutTimer = task.timeout(api.clampDelayMs(timeoutMs), function()
      if activePrompts[token] ~= entry then
        return
      end
      clearPromptEntry(token)
      rememberResolvedToken(token, "Timed out")
      closePromptMessage(entry, "Timed out")
    end)
  end
end

local function cancelInteraction(promptId, reason)
  local id = api.trim(promptId)
  if id == "" then
    return
  end
  local token = promptTokensById[id]
  if not token then
    return
  end
  local entry = clearPromptEntry(token)
  if not entry then
    return
  end
  local label = formatCancelLabel(reason)
  rememberResolvedToken(token, label)
  closePromptMessage(entry, label)
end

local function resolveDM(query, contact)
  if api.isPlainObject(contact) then
    -- 0.3 parity (channel.py:391-409): bot-to-bot DM initiation sends via @username when senderType == "agent",
    -- while preserving the numeric senderId mapping so conversationKey stays canonical (numeric chatId).
    if type(contact.senderType) == "string" and contact.senderType:lower() == "agent" then
      local handle = type(contact.senderHandle) == "string" and api.trim(contact.senderHandle):gsub("^@+", "") or ""
      if handle ~= "" then
        if not api.isNull(contact.senderId) then
          local sid = api.trim(contact.senderId)
          if sid:match("^[1-9]%d*$") then
            local lowerHandle = handle:lower()
            handleCache[lowerHandle] = sid
            pcall(function()
              kv.set(KV_HANDLE_PREFIX .. lowerHandle, sid)
            end)
          end
        end
        return "dm:@" .. handle
      end
    end
    if not api.isNull(contact.senderId) then
      local sid = api.trim(contact.senderId)
      if sid:match("^[1-9]%d*$") then
        return "dm:" .. sid
      end
    end
  end

  local raw = api.trim(query)
  local stripped = raw
  if stripped:sub(1, 3):lower() == "dm:" then
    stripped = api.trim(stripped:sub(4))
  end
  -- Direct numeric DM queries must be positive user IDs (negative Telegram IDs are groups).
  if stripped:match("^[1-9]%d*$") then
    return "dm:" .. stripped
  end

  local candidateHandles = {}
  local seen = {}
  if api.isPlainObject(contact) and type(contact.senderHandle) == "string" then
    local h = api.trim(contact.senderHandle):gsub("^@+", ""):lower()
    if h ~= "" and not seen[h] then
      seen[h] = true
      candidateHandles[#candidateHandles + 1] = h
    end
  end
  if stripped ~= "" then
    local h = stripped:gsub("^@+", ""):lower()
    if h ~= "" and not seen[h] then
      seen[h] = true
      candidateHandles[#candidateHandles + 1] = h
    end
  end

  if #candidateHandles == 0 then
    error("telegram: empty DM query")
  end

  for i = 1, #candidateHandles do
    local handle = candidateHandles[i]
    if handleCache[handle] ~= nil then
      return "dm:" .. handleCache[handle]
    end
    local cached = kv.get(KV_HANDLE_PREFIX .. handle)
    if type(cached) == "string" and api.trim(cached) ~= "" then
      local val = api.trim(cached)
      handleCache[handle] = val
      return "dm:" .. val
    end
  end

  error("telegram: unknown DM handle @" .. candidateHandles[1] .. " (user must interact with bot first)")
end

local function conversationKey(target)
  local botId = botIdentity and botIdentity.id or ""
  local ok, parsed = pcall(api.parseTarget, target)
  if ok and parsed and parsed.kind == "dm" and type(parsed.chatId) == "string" and parsed.chatId:sub(1, 1) == "@" then
    local handle = parsed.chatId:sub(2):lower()
    if handle ~= "" then
      local sid = handleCache[handle]
      if not sid then
        local kvOk, cached = pcall(function()
          return kv.get(KV_HANDLE_PREFIX .. handle)
        end)
        if kvOk and type(cached) == "string" and api.trim(cached) ~= "" then
          sid = api.trim(cached)
          handleCache[handle] = sid
        end
      end
      if sid and sid:match("^[1-9]%d*$") then
        local numericTarget = (parsed.topicId and parsed.topicId > 0)
            and ("dm:" .. sid .. ":topic:" .. api.intToString(parsed.topicId))
          or ("dm:" .. sid)
        return api.canonicalConversationKey(numericTarget, botId)
      end
    end
  end
  return api.canonicalConversationKey(target, botId)
end

return {
  connect = connect,
  send = send,
  downloadAttachment = downloadAttachment,
  disconnect = disconnect,
  onTurnEvent = onTurnEvent,
  promptInteraction = promptInteraction,
  cancelInteraction = cancelInteraction,
  resolveDM = resolveDM,
  conversationKey = conversationKey,
}
