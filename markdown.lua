-- Inbound Telegram rich_message renderer (port of 0.3 markdown.py) and
-- outbound Markdown -> Telegram Bot API HTML formatter + code-fence-aware chunker.

local api = require("./api")

local M = {}

local MAX_RICH_BLOCKS = 500
local MAX_RICH_DEPTH = 16

local RICH_TEXT_WRAPPERS = {
  bold = { "**", "**" },
  italic = { "*", "*" },
  underline = { "<u>", "</u>" },
  strikethrough = { "~~", "~~" },
  spoiler = { "||", "||" },
  subscript = { "<sub>", "</sub>" },
  superscript = { "<sup>", "</sup>" },
  marked = { "==", "==" },
}

local function longestRun(text, ch)
  local target = ch:byte(1)
  local longest = 0
  local current = 0
  for i = 1, #text do
    if text:byte(i) == target then
      current = current + 1
      if current > longest then
        longest = current
      end
    else
      current = 0
    end
  end
  return longest
end

local function splitLinesCRLF(str)
  local normalized = (api.isNull(str) and "" or tostring(str)):gsub("\r\n", "\n")
  local lines = {}
  local start = 1
  while true do
    local nl = normalized:find("\n", start, true)
    if not nl then
      lines[#lines + 1] = normalized:sub(start)
      break
    end
    lines[#lines + 1] = normalized:sub(start, nl - 1)
    start = nl + 1
  end
  return lines
end

local function splitLinesAll(str)
  local normalized = (api.isNull(str) and "" or tostring(str)):gsub("\r\n", "\n"):gsub("\r", "\n")
  local lines = {}
  local start = 1
  while true do
    local nl = normalized:find("\n", start, true)
    if not nl then
      lines[#lines + 1] = normalized:sub(start)
      break
    end
    lines[#lines + 1] = normalized:sub(start, nl - 1)
    start = nl + 1
  end
  return lines
end

local function quoteLines(text)
  if not text or #text == 0 then
    return ""
  end
  local lines = splitLinesCRLF(text)
  for i = 1, #lines do
    if #lines[i] > 0 then
      lines[i] = "> " .. lines[i]
    else
      lines[i] = ">"
    end
  end
  return table.concat(lines, "\n")
end

local function joinNonEmpty(list, sep)
  local out = {}
  for i = 1, #list do
    if type(list[i]) == "string" and #list[i] > 0 then
      out[#out + 1] = list[i]
    end
  end
  return table.concat(out, sep)
end

function M.renderRichMessage(richMessage, opts)
  if not api.isPlainObject(richMessage) then
    return { body = "", mentionsAgent = false }
  end
  opts = opts or {}
  local botIdStr = (not api.isNull(opts.botId) and opts.botId ~= "") and api.intToString(opts.botId) or ""
  local botUsernameLower = (not api.isNull(opts.botUsername)) and tostring(opts.botUsername):lower() or ""
  local remainingBlocks = MAX_RICH_BLOCKS
  local mentionsAgent = false

  local renderBlocks

  local function plainText(value, depth)
    if depth > MAX_RICH_DEPTH then
      return ""
    end
    if type(value) == "string" then
      return value
    end
    if api.isArray(value) then
      local out = {}
      local limit = math.min(#value, 500)
      for i = 1, limit do
        out[#out + 1] = plainText(value[i], depth + 1)
      end
      return table.concat(out)
    end
    if not api.isPlainObject(value) then
      return ""
    end
    local textType = value.type
    if textType == "custom_emoji" then
      return type(value.alternative_text) == "string" and value.alternative_text or ""
    end
    if textType == "mathematical_expression" then
      return type(value.expression) == "string" and value.expression or ""
    end
    return plainText(value.text, depth + 1)
  end

  local function renderMention(value, text, textType)
    if textType == "mention" then
      local username = value.username
      if type(username) == "string" and #botUsernameLower > 0 then
        if username:gsub("^@+", ""):lower() == botUsernameLower then
          mentionsAgent = true
        end
      end
      if #text > 0 then
        return text
      end
      if type(username) == "string" and #username > 0 then
        return "@" .. username:gsub("^@+", "")
      end
      return ""
    end
    if textType == "text_mention" then
      local user = value.user
      if api.isPlainObject(user) and (not api.isNull(user.id)) and #botIdStr > 0 and api.intToString(user.id) == botIdStr then
        mentionsAgent = true
      end
      local userId = api.isPlainObject(user) and user.id or nil
      if #text > 0 and api.isInteger(userId) then
        return "[" .. text .. "](tg://user?id=" .. api.intToString(userId) .. ")"
      end
      return text
    end
    local command = value.bot_command
    if type(command) == "string" then
      local atIdx = nil
      for i = #command, 1, -1 do
        if command:byte(i) == 64 then -- '@'
          atIdx = i
          break
        end
      end
      if atIdx and #botUsernameLower > 0 then
        local target = command:sub(atIdx + 1):lower()
        if target == botUsernameLower then
          mentionsAgent = true
        end
      end
    end
    if #text > 0 then
      return text
    end
    return type(command) == "string" and command or ""
  end

  local function renderText(value, depth)
    if depth > MAX_RICH_DEPTH then
      return ""
    end
    if type(value) == "string" then
      return value
    end
    if api.isArray(value) then
      local out = {}
      local limit = math.min(#value, 500)
      for i = 1, limit do
        out[#out + 1] = renderText(value[i], depth + 1)
      end
      return table.concat(out)
    end
    if not api.isPlainObject(value) then
      return ""
    end
    local textType = value.type
    if textType == "custom_emoji" then
      return type(value.alternative_text) == "string" and value.alternative_text or ""
    end
    if textType == "mathematical_expression" then
      if type(value.expression) == "string" and #value.expression > 0 then
        return "$" .. value.expression .. "$"
      end
      return ""
    end
    if textType == "anchor" then
      if type(value.name) == "string" and #value.name > 0 then
        return '<a name="' .. value.name .. '"></a>'
      end
      return ""
    end

    local text = renderText(value.text, depth + 1)
    if textType == "mention" or textType == "text_mention" or textType == "bot_command" then
      return renderMention(value, text, textType)
    end
    local wrapper = type(textType) == "string" and RICH_TEXT_WRAPPERS[textType] or nil
    if wrapper then
      return #text > 0 and (wrapper[1] .. text .. wrapper[2]) or ""
    end
    if textType == "code" then
      if #text == 0 then
        return ""
      end
      local fence = string.rep("`", math.max(1, longestRun(text, "`") + 1))
      return fence .. text .. fence
    end
    if textType == "url" then
      if #text > 0 and type(value.url) == "string" and #value.url > 0 then
        return "[" .. text .. "](" .. value.url .. ")"
      end
      return text
    end
    if textType == "email_address" then
      if #text > 0 and type(value.email_address) == "string" and #value.email_address > 0 then
        return "[" .. text .. "](mailto:" .. value.email_address .. ")"
      end
      return text
    end
    if textType == "phone_number" then
      if #text > 0 and type(value.phone_number) == "string" and #value.phone_number > 0 then
        return "[" .. text .. "](tel:" .. value.phone_number .. ")"
      end
      return text
    end
    if textType == "anchor_link" then
      if #text > 0 and type(value.anchor_name) == "string" then
        return "[" .. text .. "](#" .. value.anchor_name .. ")"
      end
      return text
    end
    if textType == "reference" then
      return text
    end
    if textType == "reference_link" then
      if #text > 0 and type(value.reference_name) == "string" then
        return "[" .. text .. "](#" .. value.reference_name .. ")"
      end
      return text
    end
    return text
  end

  local function renderCaption(value, depth)
    if not api.isPlainObject(value) then
      return ""
    end
    local text = renderText(value.text, depth)
    local credit = renderText(value.credit, depth)
    if #text > 0 and #credit > 0 then
      return text .. "\n— " .. credit
    end
    return #text > 0 and text or credit
  end

  local function renderList(block, depth)
    local items = block.items
    if not api.isArray(items) then
      return ""
    end
    local lines = {}
    for i = 1, #items do
      if remainingBlocks <= 0 then
        break
      end
      local item = items[i]
      if api.isPlainObject(item) then
        remainingBlocks = remainingBlocks - 1
        local label = (type(item.label) == "string" and #item.label > 0) and item.label or "-"
        if item.has_checkbox == true then
          label = label .. " [" .. (item.is_checked == true and "x" or " ") .. "]"
        end
        local content = renderBlocks(item.blocks, depth)
        if #content == 0 then
          lines[#lines + 1] = label
        else
          local contentLines = splitLinesCRLF(content)
          lines[#lines + 1] = label .. " " .. contentLines[1]
          for j = 2, #contentLines do
            lines[#lines + 1] = "  " .. contentLines[j]
          end
        end
      end
    end
    return table.concat(lines, "\n")
  end

  local function renderMap(block, depth)
    local loc = block.location
    local mapText = ""
    if api.isPlainObject(loc) then
      local lat = loc.latitude
      local lon = loc.longitude
      if api.isFiniteNumber(lat) and api.isFiniteNumber(lon) then
        mapText = "[Map: " .. tostring(lat) .. ", " .. tostring(lon) .. "]"
      end
    end
    local caption = renderCaption(block.caption, depth)
    return joinNonEmpty({ mapText, caption }, "\n\n")
  end

  local function renderTable(block, depth)
    local cells = block.cells
    if not api.isArray(cells) then
      return ""
    end
    local rows = {}
    for i = 1, #cells do
      if remainingBlocks <= 0 then
        break
      end
      local row = cells[i]
      if api.isArray(row) then
        remainingBlocks = remainingBlocks - 1
        local renderedRow = {}
        for j = 1, #row do
          local cell = row[j]
          if not api.isPlainObject(cell) then
            renderedRow[#renderedRow + 1] = ""
          else
            renderedRow[#renderedRow + 1] = renderText(cell.text, depth):gsub("|", "\\|")
          end
        end
        if #renderedRow > 0 then
          rows[#rows + 1] = renderedRow
        end
      end
    end
    if #rows == 0 then
      return renderText(block.caption, depth)
    end
    local width = 0
    for i = 1, #rows do
      if #rows[i] > width then
        width = #rows[i]
      end
    end
    local padded = {}
    for i = 1, #rows do
      local copy = {}
      for j = 1, width do
        copy[j] = rows[i][j] or ""
      end
      padded[i] = copy
    end
    local sepRow = {}
    for j = 1, width do
      sepRow[j] = "---"
    end
    local lines = {
      "| " .. table.concat(padded[1], " | ") .. " |",
      "| " .. table.concat(sepRow, " | ") .. " |",
    }
    for i = 2, #padded do
      lines[#lines + 1] = "| " .. table.concat(padded[i], " | ") .. " |"
    end
    local tbl = table.concat(lines, "\n")
    local caption = renderText(block.caption, depth)
    return #caption > 0 and (caption .. "\n\n" .. tbl) or tbl
  end

  local function renderBlock(block, depth)
    if depth > MAX_RICH_DEPTH then
      return ""
    end
    local blockType = block.type
    if blockType == "paragraph" then
      return renderText(block.text, depth)
    end
    if blockType == "heading" then
      local rawSize = block.size
      local level = api.isInteger(rawSize) and math.min(6, math.max(1, math.tointeger(rawSize) or rawSize)) or 1
      local text = renderText(block.text, depth)
      return #text > 0 and (string.rep("#", level) .. " " .. text) or ""
    end
    if blockType == "pre" then
      local text = plainText(block.text, depth)
      if #text == 0 then
        return ""
      end
      local language = type(block.language) == "string" and block.language or ""
      local fence = string.rep("`", math.max(3, longestRun(text, "`") + 1))
      return fence .. language .. "\n" .. text .. "\n" .. fence
    end
    if blockType == "footer" then
      local text = renderText(block.text, depth)
      return #text > 0 and ("_" .. text .. "_") or ""
    end
    if blockType == "divider" then
      return "---"
    end
    if blockType == "mathematical_expression" then
      if type(block.expression) == "string" and #block.expression > 0 then
        return "$$\n" .. block.expression .. "\n$$"
      end
      return ""
    end
    if blockType == "anchor" then
      if type(block.name) == "string" and #block.name > 0 then
        return '<a name="' .. block.name .. '"></a>'
      end
      return ""
    end
    if blockType == "list" then
      return renderList(block, depth)
    end
    if blockType == "blockquote" then
      local content = renderBlocks(block.blocks, depth)
      local credit = renderText(block.credit, depth)
      if #credit > 0 then
        content = #content > 0 and (content .. "\n— " .. credit) or ("— " .. credit)
      end
      return quoteLines(content)
    end
    if blockType == "pullquote" then
      local text = renderText(block.text, depth)
      local credit = renderText(block.credit, depth)
      if #credit > 0 then
        text = #text > 0 and (text .. "\n— " .. credit) or ("— " .. credit)
      end
      return quoteLines(text)
    end
    if blockType == "collage" or blockType == "slideshow" then
      local content = renderBlocks(block.blocks, depth)
      local caption = renderCaption(block.caption, depth)
      return joinNonEmpty({ content, caption }, "\n\n")
    end
    if blockType == "table" then
      return renderTable(block, depth)
    end
    if blockType == "details" then
      local summary = renderText(block.summary, depth)
      local content = renderBlocks(block.blocks, depth)
      if #summary == 0 and #content == 0 then
        return ""
      end
      return "<details>\n<summary>" .. summary .. "</summary>\n\n" .. content .. "\n\n</details>"
    end
    if blockType == "map" then
      return renderMap(block, depth)
    end
    if
      blockType == "animation"
      or blockType == "audio"
      or blockType == "photo"
      or blockType == "video"
      or blockType == "voice_note"
    then
      return renderCaption(block.caption, depth)
    end

    local text = renderText(block.text, depth)
    local nested = renderBlocks(block.blocks, depth)
    local caption = renderCaption(block.caption, depth)
    return joinNonEmpty({ text, nested, caption }, "\n\n")
  end

  renderBlocks = function(blocks, depth)
    if depth > MAX_RICH_DEPTH or not api.isArray(blocks) then
      return ""
    end
    local parts = {}
    for i = 1, #blocks do
      if remainingBlocks <= 0 then
        break
      end
      local block = blocks[i]
      if api.isPlainObject(block) then
        remainingBlocks = remainingBlocks - 1
        local part = api.trim(renderBlock(block, depth + 1))
        if #part > 0 then
          parts[#parts + 1] = part
        end
      end
    end
    return table.concat(parts, "\n\n")
  end

  local body = api.isArray(richMessage.blocks) and api.trim(renderBlocks(richMessage.blocks, 0)) or ""
  return { body = body, mentionsAgent = mentionsAgent }
end

-- --- Outbound Markdown -> Telegram Bot API HTML ---

function M.escapeHtml(text)
  local s = api.isNull(text) and "" or tostring(text)
  return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

function M.escapeHtmlAttr(text)
  return (M.escapeHtml(text):gsub('"', "&quot;"))
end

local function matchFence(line)
  local marker, rest = line:match("^%s*(```+)(.*)$")
  if marker then
    return marker, rest
  end
  marker, rest = line:match("^%s*(~~~+)(.*)$")
  if marker then
    return marker, rest
  end
  return nil, nil
end

local function isClosingFence(line, fenceChar, fenceLen)
  local marker, rest = matchFence(line)
  if not marker then
    return false
  end
  return marker:sub(1, 1) == fenceChar and #marker >= fenceLen and api.trim(rest) == ""
end

local function matchHeading(line)
  local lead, hashes, rest = line:match("^(%s*)(#+)(.*)$")
  if not lead or #lead > 3 or #hashes < 1 or #hashes > 6 then
    return nil, nil
  end
  local content = rest:match("^%s+(.*)$")
  if not content then
    return nil, nil
  end
  content = content:gsub("%s*#*%s*$", "")
  return hashes, content
end

local function isHorizontalRule(line)
  local stripped = line:gsub("%s+", "")
  if #stripped < 3 then
    return false
  end
  local ch = stripped:sub(1, 1)
  if ch ~= "-" and ch ~= "*" and ch ~= "_" then
    return false
  end
  return stripped:find("[^%" .. ch .. "]") == nil
end

local function matchUnorderedList(line)
  return line:match("^(%s*)[%-%*%+]%s+(.*)$")
end

local function matchCheckbox(itemBody)
  return itemBody:match("^%[([ xX])%]%s+(.*)$")
end

local function isSafeTelegramHref(url)
  local trimmed = api.trim(url)
  if trimmed == "" then
    return false
  end
  if trimmed:find('[%s<>"]') then
    return false
  end
  local lower = trimmed:lower()
  return lower:sub(1, 7) == "http://"
    or lower:sub(1, 8) == "https://"
    or lower:sub(1, 5) == "tg://"
    or lower:sub(1, 7) == "mailto:"
end

local function isValidLang(lang)
  return type(lang) == "string" and #lang > 0 and lang:match("^[A-Za-z0-9_+#%.%-]+$") ~= nil
end

local function isWordByte(b)
  if not b then
    return false
  end
  return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95
end

local function isSpaceByte(b)
  return b == 32 or b == 9 or b == 13 or b == 10 or b == 11 or b == 12
end

local function replaceWordBoundedUnderscore(s, delimLen, openTag, closeTag, noEdgeSpace)
  local delim = string.rep("_", delimLen)
  local out = {}
  local i = 1
  local len = #s
  while i <= len do
    local pos = s:find(delim, i, true)
    if not pos then
      out[#out + 1] = s:sub(i)
      break
    end
    local leftOk = (pos == 1) or (not isWordByte(s:byte(pos - 1)))
    if leftOk then
      local innerStart = pos + delimLen
      local stop = s:find("[_\n]", innerStart)
      if stop and stop > innerStart and s:sub(stop, stop + delimLen - 1) == delim then
        local endPos = stop + delimLen - 1
        local rightOk = (endPos == len) or (not isWordByte(s:byte(endPos + 1)))
        local edgeOk = true
        if noEdgeSpace then
          if isSpaceByte(s:byte(innerStart)) or isSpaceByte(s:byte(stop - 1)) then
            edgeOk = false
          end
        end
        if rightOk and edgeOk then
          if pos > i then
            out[#out + 1] = s:sub(i, pos - 1)
          end
          out[#out + 1] = openTag .. s:sub(innerStart, stop - 1) .. closeTag
          i = endPos + 1
        else
          out[#out + 1] = s:sub(i, pos)
          i = pos + 1
        end
      else
        out[#out + 1] = s:sub(i, pos)
        i = pos + 1
      end
    else
      out[#out + 1] = s:sub(i, pos)
      i = pos + 1
    end
  end
  return table.concat(out)
end

local function replaceStarItalic(s)
  local out = {}
  local i = 1
  local len = #s
  while i <= len do
    local pos = s:find("*", i, true)
    if not pos then
      out[#out + 1] = s:sub(i)
      break
    end
    local nextB = s:byte(pos + 1)
    if nextB and nextB ~= 42 and nextB ~= 10 and not isSpaceByte(nextB) then
      local stop = s:find("[*\n]", pos + 1)
      if stop and s:byte(stop) == 42 and not isSpaceByte(s:byte(stop - 1)) then
        if pos > i then
          out[#out + 1] = s:sub(i, pos - 1)
        end
        out[#out + 1] = "<i>" .. s:sub(pos + 1, stop - 1) .. "</i>"
        i = stop + 1
      else
        out[#out + 1] = s:sub(i, pos)
        i = pos + 1
      end
    else
      out[#out + 1] = s:sub(i, pos)
      i = pos + 1
    end
  end
  return table.concat(out)
end

local function applyEmphasis(escaped)
  local s = escaped
  -- Bold + italic: ***text***
  s = s:gsub("%*%*%*([^%*\n][^%*\n]-)%*%*%*", "<b><i>%1</i></b>")
  -- Bold: **text**
  s = s:gsub("%*%*([^%*\n][^%*\n]-)%*%*", "<b>%1</b>")
  -- Bold: __text__ (word-boundary safe)
  s = replaceWordBoundedUnderscore(s, 2, "<b>", "</b>", false)
  -- Strikethrough: ~~text~~
  s = s:gsub("~~([^~\n][^~\n]-)~~", "<s>%1</s>")
  -- Spoiler: ||text||
  s = s:gsub("||([^|\n][^|\n]-)||", "<tg-spoiler>%1</tg-spoiler>")
  -- Italic: *text* (avoid matching stray list/math asterisks adjacent to whitespace)
  s = replaceStarItalic(s)
  -- Italic: _text_ (word-boundary safe so snake_case_identifiers remain intact)
  s = replaceWordBoundedUnderscore(s, 1, "<i>", "</i>", true)
  return s
end

local function makeSentinel(text)
  local prefix = "\u{E000}TG"
  while text:find(prefix, 1, true) do
    prefix = prefix .. "X"
  end
  return prefix
end

local function escapeLuaPattern(s)
  return (s:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

local function replaceMarkdownLinks(text, stash)
  local out = {}
  local i = 1
  local len = #text
  while i <= len do
    local openBracket = text:find("[", i, true)
    if not openBracket then
      out[#out + 1] = text:sub(i)
      break
    end
    if openBracket > i then
      out[#out + 1] = text:sub(i, openBracket - 1)
    end
    local closeBracket = text:find("]", openBracket + 1, true)
    if closeBracket and closeBracket > openBracket + 1 and text:byte(closeBracket + 1) == 40 then -- '('
      local uStart = closeBracket + 2
      local j = uStart
      local hasChars = false
      while j <= len do
        local b = text:byte(j)
        if b == 41 or isSpaceByte(b) then -- ')' or whitespace
          break
        end
        if b == 40 then -- '(' nested paren group
          local closeInner = j + 1
          while closeInner <= len do
            local ib = text:byte(closeInner)
            if ib == 41 or isSpaceByte(ib) then
              break
            end
            closeInner = closeInner + 1
          end
          if closeInner <= len and text:byte(closeInner) == 41 then
            hasChars = true
            j = closeInner + 1
          else
            hasChars = true
            j = j + 1
          end
        else
          hasChars = true
          j = j + 1
        end
      end
      if hasChars and j <= len and text:byte(j) == 41 then
        local label = text:sub(openBracket + 1, closeBracket - 1)
        local url = text:sub(uStart, j - 1)
        if isSafeTelegramHref(url) then
          local renderedLabel = applyEmphasis(M.escapeHtml(label))
          out[#out + 1] = stash('<a href="' .. M.escapeHtmlAttr(api.trim(url)) .. '">' .. renderedLabel .. "</a>")
        else
          out[#out + 1] = text:sub(openBracket, j)
        end
        i = j + 1
      else
        out[#out + 1] = "["
        i = openBracket + 1
      end
    else
      out[#out + 1] = "["
      i = openBracket + 1
    end
  end
  return table.concat(out)
end

local function renderInlineMarkdown(line)
  if not line or #line == 0 then
    return ""
  end
  local sentinel = makeSentinel(line)
  local tokens = {}
  local function stash(html)
    local id = #tokens + 1
    tokens[id] = html
    return sentinel .. tostring(id) .. "\u{E001}"
  end

  -- 1. Extract inline code spans (supporting multi-backtick fences like ``a`b``).
  local parts = {}
  local i = 1
  local len = #line
  while i <= len do
    if line:byte(i) == 96 then -- '`'
      local ticks = 0
      while i + ticks <= len and line:byte(i + ticks) == 96 do
        ticks = ticks + 1
      end
      local fence = string.rep("`", ticks)
      local closeIdx = line:find(fence, i + ticks, true)
      if closeIdx then
        local code = line:sub(i + ticks, closeIdx - 1)
        if #code >= 2 and code:sub(1, 1) == " " and code:sub(-1) == " " and code:find("[^ ]") then
          code = code:sub(2, -2)
        end
        parts[#parts + 1] = stash("<code>" .. M.escapeHtml(code) .. "</code>")
        i = closeIdx + ticks
      else
        parts[#parts + 1] = fence
        i = i + ticks
      end
    else
      local nextTick = line:find("`", i, true)
      if nextTick then
        parts[#parts + 1] = line:sub(i, nextTick - 1)
        i = nextTick
      else
        parts[#parts + 1] = line:sub(i)
        break
      end
    end
  end
  local out = table.concat(parts)

  -- 2. Extract Markdown links [label](url) with safe URL schemes.
  out = replaceMarkdownLinks(out, stash)

  -- 3. Escape remaining HTML and apply inline emphasis.
  out = applyEmphasis(M.escapeHtml(out))

  -- 4. Restore stashed inline code / link HTML tokens (up to 3 passes for code inside links).
  if #tokens > 0 then
    local restorePat = escapeLuaPattern(sentinel) .. "(%d+)\u{E001}"
    for _ = 1, 3 do
      if not out:find(sentinel, 1, true) then
        break
      end
      out = out:gsub(restorePat, function(idxStr)
        return tokens[tonumber(idxStr)] or ""
      end)
    end
  end

  return out
end

function M.markdownToTelegramHtml(markdown)
  local lines = splitLinesAll(markdown)
  local out = {}

  local inFence = false
  local fenceChar = ""
  local fenceLen = 0
  local fenceLang = ""
  local fenceLines = {}
  local quoteBuf = {}

  local function flushQuote()
    if #quoteBuf == 0 then
      return
    end
    out[#out + 1] = "<blockquote>" .. table.concat(quoteBuf, "\n") .. "</blockquote>"
    quoteBuf = {}
  end

  local function flushFence()
    local code = M.escapeHtml(table.concat(fenceLines, "\n"))
    if isValidLang(fenceLang) then
      out[#out + 1] = '<pre><code class="language-' .. M.escapeHtmlAttr(fenceLang) .. '">' .. code .. "</code></pre>"
    else
      out[#out + 1] = "<pre>" .. code .. "</pre>"
    end
    inFence = false
    fenceChar = ""
    fenceLen = 0
    fenceLang = ""
    fenceLines = {}
  end

  for i = 1, #lines do
    local line = lines[i]
    if inFence then
      if isClosingFence(line, fenceChar, fenceLen) then
        flushFence()
      else
        fenceLines[#fenceLines + 1] = line
      end
    else
      local marker, fenceRest = matchFence(line)
      if marker then
        flushQuote()
        inFence = true
        fenceChar = marker:sub(1, 1)
        fenceLen = #marker
        fenceLang = api.trim(fenceRest):match("^(%S+)") or ""
        fenceLines = {}
      else
        local quoteBody = line:match("^%s*>%s?(.*)$")
        if quoteBody then
          quoteBuf[#quoteBuf + 1] = renderInlineMarkdown(quoteBody)
        else
          flushQuote()
          if isHorizontalRule(line) then
            out[#out + 1] = "———"
          else
            local _, headingBody = matchHeading(line)
            if headingBody then
              out[#out + 1] = "<b>" .. renderInlineMarkdown(headingBody) .. "</b>"
            else
              local indent, itemBody = matchUnorderedList(line)
              if indent then
                local cbMark, cbBody = matchCheckbox(itemBody)
                if cbMark then
                  local mark = cbMark:lower() == "x" and "☑" or "☐"
                  out[#out + 1] = indent .. mark .. " " .. renderInlineMarkdown(cbBody)
                else
                  out[#out + 1] = indent .. "• " .. renderInlineMarkdown(itemBody)
                end
              else
                out[#out + 1] = renderInlineMarkdown(line)
              end
            end
          end
        end
      end
    end
  end

  if inFence then
    flushFence()
  end
  flushQuote()

  return table.concat(out, "\n")
end

-- --- Code-Fence-Aware Chunking (<= 4096 UTF-16 chars for BOTH HTML and plain text) ---

local function fitsTelegramLimit(md, maxChars)
  if api.utf16Len(md) > maxChars then
    return false
  end
  return api.utf16Len(M.markdownToTelegramHtml(md)) <= maxChars
end

-- Returns an array of end-byte offsets for each UTF-8 codepoint in str (so slicing never splits a char/surrogate pair).
local function utf8CharEndBytes(str)
  local ends = {}
  local len = #str
  local i = 1
  while i <= len do
    local b = str:byte(i)
    local step = 1
    if b < 0x80 then
      step = 1
    elseif b >= 0xC2 and b <= 0xDF and i + 1 <= len then
      step = 2
    elseif b >= 0xE0 and b <= 0xEF and i + 2 <= len then
      step = 3
    elseif b >= 0xF0 and b <= 0xF4 and i + 3 <= len then
      step = 4
    end
    local endByte = i + step - 1
    ends[#ends + 1] = endByte
    i = endByte + 1
  end
  return ends
end

local function splitLongText(text, testFits)
  local pieces = {}
  local rest = text
  while #rest > 0 do
    if testFits(rest) then
      pieces[#pieces + 1] = rest
      break
    end
    local ends = utf8CharEndBytes(rest)
    local totalChars = #ends
    if totalChars == 0 then
      break
    end
    -- Binary search over complete UTF-8 codepoints (never splits multi-byte chars or surrogate pairs).
    local lo = 1
    local hi = totalChars
    local best = 0
    while lo <= hi do
      local mid = math.floor((lo + hi) / 2)
      if testFits(rest:sub(1, ends[mid])) then
        best = mid
        lo = mid + 1
      else
        hi = mid - 1
      end
    end
    if best <= 0 then
      -- Single code point fallback so we always make progress.
      best = 1
    end
    local cutByte = ends[best]
    -- Prefer cutting on whitespace if it stays in the upper half of the chunk.
    if cutByte < #rest then
      local minByte = math.floor(cutByte * 0.5)
      local searchStart = math.min(cutByte + 1, #rest)
      for p = searchStart, minByte + 2, -1 do
        if rest:byte(p) == 32 then -- ' '
          local wsCut = p - 1
          if wsCut > minByte and testFits(rest:sub(1, wsCut)) then
            cutByte = wsCut
            break
          end
        end
      end
    end
    pieces[#pieces + 1] = rest:sub(1, cutByte)
    rest = rest:sub(cutByte + 1):gsub("^ ", "")
  end
  return pieces
end

local function trimBlankEdgeNewlines(s)
  return (s:gsub("^\n+", ""):gsub("\n+$", ""))
end

local function splitIntoMarkdownBlocks(markdown)
  local lines = splitLinesAll(markdown)
  local blocks = {}
  local current = {}
  local fenceChar = nil
  local fenceLen = 0

  for i = 1, #lines do
    local line = lines[i]
    if fenceChar == nil then
      local marker = matchFence(line)
      if marker then
        if #current > 0 then
          local prev = trimBlankEdgeNewlines(table.concat(current, "\n"))
          if #prev > 0 then
            blocks[#blocks + 1] = prev
          end
          current = {}
        end
        fenceChar = marker:sub(1, 1)
        fenceLen = #marker
        current[#current + 1] = line
      elseif api.trim(line) == "" then
        if #current > 0 then
          local prev = trimBlankEdgeNewlines(table.concat(current, "\n"))
          if #prev > 0 then
            blocks[#blocks + 1] = prev
          end
          current = {}
        end
      else
        current[#current + 1] = line
      end
    else
      current[#current + 1] = line
      if isClosingFence(line, fenceChar, fenceLen) then
        blocks[#blocks + 1] = table.concat(current, "\n")
        current = {}
        fenceChar = nil
        fenceLen = 0
      end
    end
  end
  if #current > 0 then
    local tail = trimBlankEdgeNewlines(table.concat(current, "\n"))
    if #tail > 0 then
      blocks[#blocks + 1] = tail
    end
  end
  return blocks
end

local function splitOversizedBlock(block, maxChars)
  local lines = splitLinesAll(block)
  local openMarker = matchFence(lines[1] or "")
  if openMarker then
    local fenceChar = openMarker:sub(1, 1)
    local fenceLen = #openMarker
    local hasClosing = #lines >= 2 and isClosingFence(lines[#lines], fenceChar, fenceLen)
    local openLine = lines[1]
    local closeLine = hasClosing and lines[#lines] or string.rep(fenceChar, fenceLen)
    local innerLast = hasClosing and (#lines - 1) or #lines
    local function wrap(body)
      return openLine .. "\n" .. body .. "\n" .. closeLine
    end

    if fitsTelegramLimit(wrap(""), maxChars) then
      local pieces = {}
      local current = ""
      for i = 2, innerLast do
        local line = lines[i]
        local candidate = #current > 0 and (current .. "\n" .. line) or line
        if fitsTelegramLimit(wrap(candidate), maxChars) then
          current = candidate
        else
          if #current > 0 then
            pieces[#pieces + 1] = wrap(current)
            current = ""
          end
          if fitsTelegramLimit(wrap(line), maxChars) then
            current = line
          else
            local subLines = splitLongText(line, function(part)
              return fitsTelegramLimit(wrap(part), maxChars)
            end)
            for j = 1, #subLines do
              pieces[#pieces + 1] = wrap(subLines[j])
            end
          end
        end
      end
      if #current > 0 then
        pieces[#pieces + 1] = wrap(current)
      end
      if #pieces > 0 then
        return pieces
      end
    end
  end

  -- Non-fence block: split by lines, then by safe characters.
  local pieces = {}
  local current = ""
  for i = 1, #lines do
    local line = lines[i]
    local candidate = #current > 0 and (current .. "\n" .. line) or line
    if fitsTelegramLimit(candidate, maxChars) then
      current = candidate
    else
      if #current > 0 then
        pieces[#pieces + 1] = current
        current = ""
      end
      if fitsTelegramLimit(line, maxChars) then
        current = line
      else
        local subParts = splitLongText(line, function(part)
          return fitsTelegramLimit(part, maxChars)
        end)
        for j = 1, #subParts do
          pieces[#pieces + 1] = subParts[j]
        end
      end
    end
  end
  if #current > 0 then
    pieces[#pieces + 1] = current
  end
  local nonEmpty = {}
  for i = 1, #pieces do
    if #pieces[i] > 0 then
      nonEmpty[#nonEmpty + 1] = pieces[i]
    end
  end
  return nonEmpty
end

function M.splitMarkdownForTelegram(markdown, maxChars)
  maxChars = maxChars or 4096
  local text = api.isNull(markdown) and "" or tostring(markdown)
  if api.trim(text) == "" then
    return api.jsonArray({})
  end

  local pieces = {}
  local blocks = splitIntoMarkdownBlocks(text)
  for i = 1, #blocks do
    local block = blocks[i]
    if fitsTelegramLimit(block, maxChars) then
      pieces[#pieces + 1] = block
    else
      local split = splitOversizedBlock(block, maxChars)
      for j = 1, #split do
        pieces[#pieces + 1] = split[j]
      end
    end
  end

  local rawChunks = {}
  local current = ""
  for i = 1, #pieces do
    local piece = pieces[i]
    local candidate = #current > 0 and (current .. "\n\n" .. piece) or piece
    if fitsTelegramLimit(candidate, maxChars) then
      current = candidate
    else
      if #current > 0 then
        rawChunks[#rawChunks + 1] = current
      end
      current = piece
    end
  end
  if #current > 0 then
    rawChunks[#rawChunks + 1] = current
  end

  local result = api.jsonArray({})
  for i = 1, #rawChunks do
    local md = rawChunks[i]
    result[i] = {
      ordinal = i,
      markdown = md,
      html = M.markdownToTelegramHtml(md),
    }
  end
  return result
end

local PARSE_ERROR_MARKERS = {
  "can't parse",
  "cannot parse",
  "parse error",
  "message entity",
  "can't find end",
  "unsupported start tag",
  "unexpected end tag",
  "tag must be closed",
  "invalid start tag",
}

function M.isTelegramParseError(err)
  if type(err) ~= "table" then
    return false
  end
  local code = (not api.isNull(err.errorCode)) and err.errorCode or err.status
  if code ~= 400 then
    return false
  end
  local rawDesc = (not api.isNull(err.description) and tostring(err.description) ~= "")
    and tostring(err.description)
    or ((not api.isNull(err.message)) and tostring(err.message) or "")
  local desc = rawDesc:lower()
  for i = 1, #PARSE_ERROR_MARKERS do
    if desc:find(PARSE_ERROR_MARKERS[i], 1, true) then
      return true
    end
  end
  return false
end

return M
