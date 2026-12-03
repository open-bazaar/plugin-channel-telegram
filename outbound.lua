local bcn = require "bcn"
local approval = require "approval"
local attachments = require "attachments"
local errors = require "errors"
local identity = require "identity"
local values = require "values"

local outbound = {}

local MAX_RICH_MARKDOWN_BYTES <const> = 32768
local MAX_RICH_BLOCKS <const> = 500

-- space_width returns the byte width (1..3) of a Python/bcn.text Unicode space at
-- line[pos], or 0 when line[pos] does not start one.
local function space_width(line, pos, n)
	local b = line:byte(pos)
	if b == nil then
		return 0
	end
	if b < 0x80 then
		if b == 32 or (b >= 9 and b <= 13) or (b >= 28 and b <= 31) then
			return 1
		end
		return 0
	end
	if b == 0xC2 then
		if pos + 1 <= n then
			local b2 = line:byte(pos + 1)
			if b2 == 0x85 or b2 == 0xA0 then
				return 2
			end
		end
		return 0
	end
	if pos + 2 <= n then
		if b == 0xE2 then
			local b2, b3 = line:byte(pos + 1, pos + 2)
			if b2 == 0x80 then
				if (b3 >= 0x80 and b3 <= 0x8A) or b3 == 0xA8 or b3 == 0xA9 or b3 == 0xAF then
					return 3
				end
			elseif b2 == 0x81 and b3 == 0x9F then
				return 3
			end
		elseif b == 0xE3 then
			local b2, b3 = line:byte(pos + 1, pos + 2)
			if b2 == 0x80 and b3 == 0x80 then
				return 3
			end
		elseif b == 0xE1 then
			local b2, b3 = line:byte(pos + 1, pos + 2)
			if b2 == 0x9A and b3 == 0x80 then
				return 3
			end
		end
	end
	return 0
end

local function first_non_space(line)
	local n = #line
	local i = line:find("[^%s\28-\31]")
	while i ~= nil do
		if line:byte(i) < 0x80 then
			return i
		end
		local w = space_width(line, i, n)
		if w == 0 then
			return i
		end
		i = line:find("[^%s\28-\31]", i + w)
	end
	return nil
end

local function rest_is_blank(line, pos)
	local n = #line
	local i = line:find("[^%s\28-\31]", pos)
	while i ~= nil do
		if line:byte(i) < 0x80 then
			return false
		end
		local w = space_width(line, i, n)
		if w == 0 then
			return false
		end
		i = line:find("[^%s\28-\31]", i + w)
	end
	return true
end

-- fence returns the opening fence byte ('`' or '~'), run length (>= 3), and the byte
-- position immediately after the fence run; nil if line does not open a fence.
local function fence(line, first)
	local i = first
	if i == nil then
		i = first_non_space(line)
	end
	if i == nil then
		return nil
	end
	local b = line:byte(i)
	if b ~= 96 and b ~= 126 then
		return nil
	end
	local n = #line
	local j = i + 1
	while j <= n and line:byte(j) == b do
		j = j + 1
	end
	local len = j - i
	if len < 3 then
		return nil
	end
	return b, len, j
end

-- list_item matches 0.3's ^\s*(?:[-*+]|\d+[.)])\s starting at the known first non-space byte.
local function list_item(line, first)
	local n = #line
	local b = line:byte(first)
	local after
	if b == 45 or b == 42 or b == 43 then -- '-', '*', '+'
		after = first + 1
	elseif b >= 48 and b <= 57 then -- '0'..'9'
		local j = first + 1
		while j <= n do
			local d = line:byte(j)
			if d < 48 or d > 57 then
				break
			end
			j = j + 1
		end
		local sep = line:byte(j)
		if sep ~= 46 and sep ~= 41 then -- '.' or ')'
			return false
		end
		after = j + 1
	else
		return false
	end
	return space_width(line, after, n) > 0
end

-- only_byte reports whether line[start_pos..end_pos] is non-empty and all byte b.
local function only_byte(text, b, start_pos, end_pos)
	local s = start_pos or 1
	local e = end_pos or #text
	if s > e then
		return false
	end
	for i = s, e do
		if text:byte(i) ~= b then
			return false
		end
	end
	return true
end

local function step_block_count(line, count, open_byte, open_len)
	local first = first_non_space(line)
	if first == nil then
		if open_byte ~= nil then
			return count, open_byte, open_len
		end
		return count, nil, 0
	end
	local fbyte, flen, rest_pos = fence(line, first)
	if open_byte ~= nil then
		if fbyte == open_byte and flen >= open_len and rest_is_blank(line, rest_pos) then
			return count, nil, 0
		end
		return count, open_byte, open_len
	elseif fbyte ~= nil then
		return count + 1, fbyte, flen
	end
	if list_item(line, first) then
		return count + 3, nil, 0
	end
	local b = line:byte(first)
	if b == 62 or b == 124 then -- '>' or '|'
		return count + 2, nil, 0
	end
	return count + 1, nil, 0
end

-- block_count_state is at least as many blocks as Telegram counts for this Markdown,
-- advancing from an optional prior fence state.
--
-- A fenced block is one block. Any other line counts as the blocks it can open: a list
-- item with its paragraph and list, a quoted or table line with its container, and a
-- paragraph line as itself.
local function block_count_state(markdown, count, open_byte, open_len)
	count = count or 0
	open_len = open_len or 0
	for _, line in ipairs(bcn.text.splitlines(markdown)) do
		count, open_byte, open_len = step_block_count(line, count, open_byte, open_len)
	end
	return count, open_byte, open_len
end

local function markdown_blocks(markdown)
	local blocks, lines = {}, {}
	local fence_byte
	local fence_length = 0
	local details_depth = 0

	for _, line in ipairs(bcn.text.splitlines(markdown)) do
		local first = first_non_space(line)
		local blank = first == nil
		if fence_byte == nil then
			if not blank then
				local fbyte, flen = fence(line, first)
				if fbyte ~= nil then
					fence_byte = fbyte
					fence_length = flen
				end
			end
		elseif not blank and line:byte(first) == fence_byte then
			-- Closing fence starts with >= fence_length fence bytes followed by end or Unicode whitespace.
			local n = #line
			local j = first + 1
			while j <= n and line:byte(j) == fence_byte do
				j = j + 1
			end
			if j - first >= fence_length and (j > n or space_width(line, j, n) > 0) then
				fence_byte = nil
				fence_length = 0
			end
		end

		if fence_byte == nil and not blank and line:find("<", first, true) then
			local folded = line:lower()
			details_depth = details_depth + values.count(folded, "<details")
			details_depth = details_depth - values.count(folded, "</details>")
			details_depth = math.max(0, details_depth)
		end

		if blank and fence_byte == nil and details_depth == 0 then
			if #lines > 0 then
				local block = values.strip_newlines(table.concat(lines, "\n"))
				if block ~= "" then
					blocks[#blocks + 1] = block
				end
				lines = {}
			end
		else
			lines[#lines + 1] = line
		end
	end

	if #lines > 0 then
		local block = values.strip_newlines(table.concat(lines, "\n"))
		if block ~= "" then
			blocks[#blocks + 1] = block
		end
	end
	return blocks
end

local function split_utf8_text(text, byte_limit)
	if byte_limit <= 0 then
		errors.raise("ValueError", "Telegram markdown byte limit must be positive")
	end
	local n = #text
	if n == 0 then
		return {}
	end
	if n <= byte_limit then
		return { text }
	end
	local parts = {}
	if utf8.len(text) then
		local pos = 1
		while pos <= n do
			local stop = pos + byte_limit
			if stop > n + 1 then
				parts[#parts + 1] = text:sub(pos, n)
				break
			end
			local cut = stop <= n and utf8.offset(text, 0, stop) or (n + 1)
			if cut <= pos then
				errors.raise("ValueError", "Telegram markdown contains an oversized character")
			end
			parts[#parts + 1] = text:sub(pos, cut - 1)
			pos = cut
		end
	else
		local pos = 1
		while pos <= n do
			local stop = math.min(n, pos + byte_limit - 1)
			parts[#parts + 1] = text:sub(pos, stop)
			pos = stop + 1
		end
	end
	return parts
end

local function split_oversized_block(block)
	local lines = bcn.text.splitlines(block)
	if #lines >= 3 then
		local fbyte, flen = fence(lines[1])
		if fbyte ~= nil then
			local closing = bcn.text.trim(lines[#lines])
			if #closing >= flen and only_byte(closing, fbyte) then
				local prefix = lines[1] .. "\n"
				local suffix = "\n" .. lines[#lines]
				local budget = MAX_RICH_MARKDOWN_BYTES - #prefix - #suffix
				if budget <= 0 then
					errors.raise("ValueError", "Telegram code fence exceeds provider limit")
				end
				local content = table.concat(lines, "\n", 2, #lines - 1)
				local chunks = split_utf8_text(content, budget)
				local out = table.create(#chunks, 0)
				for i, part in ipairs(chunks) do
					out[i] = prefix .. part .. suffix
				end
				return out
			end
		end
	end

	local pieces = {}
	local current_lines = {}
	local current_bytes = 0
	local current_blocks = 0
	local open_byte = nil
	local open_len = 0

	local function flush_current()
		if #current_lines > 0 then
			local text = table.concat(current_lines, "\n")
			if text ~= "" then
				pieces[#pieces + 1] = text
			end
			current_lines = {}
			current_bytes = 0
			current_blocks = 0
			open_byte = nil
			open_len = 0
		end
	end

	for _, line in ipairs(lines) do
		if #current_lines == 0 and line == "" then
			-- Leading blank lines stay empty, matching empty-string accumulation.
		else
			local next_bytes = #current_lines == 0 and #line or (current_bytes + 1 + #line)
			local next_blocks, next_open_byte, next_open_len = step_block_count(line, current_blocks, open_byte, open_len)
			if next_bytes <= MAX_RICH_MARKDOWN_BYTES and next_blocks <= MAX_RICH_BLOCKS then
				current_lines[#current_lines + 1] = line
				current_bytes = next_bytes
				current_blocks = next_blocks
				open_byte = next_open_byte
				open_len = next_open_len
			else
				flush_current()
				if #line <= MAX_RICH_MARKDOWN_BYTES then
					if line ~= "" then
						current_lines[1] = line
						current_bytes = #line
						current_blocks, open_byte, open_len = step_block_count(line, 0, nil, 0)
					end
				else
					for _, piece in ipairs(split_utf8_text(line, MAX_RICH_MARKDOWN_BYTES)) do
						if piece ~= "" then
							pieces[#pieces + 1] = piece
						end
					end
				end
			end
		end
	end
	flush_current()
	return pieces
end

-- split_rich_markdown is markdown as the parts it is sent in: {ordinal, markdown}.
function outbound.split_rich_markdown(markdown)
	if not values.str(markdown) then
		errors.raise("TypeError", "Telegram outbound markdown must be text")
	end
	if bcn.text.is_blank(markdown) then
		return values.EMPTY
	end

	local pieces = {}
	for _, block in ipairs(markdown_blocks(markdown)) do
		local bcount, bopen_byte, bopen_len = block_count_state(block, 0, nil, 0)
		if #block <= MAX_RICH_MARKDOWN_BYTES and bcount <= MAX_RICH_BLOCKS then
			pieces[#pieces + 1] = { text = block, blocks = bcount, open_byte = bopen_byte, open_len = bopen_len }
		else
			for _, piece in ipairs(split_oversized_block(block)) do
				local pcount, popen_byte, popen_len = block_count_state(piece, 0, nil, 0)
				pieces[#pieces + 1] = { text = piece, blocks = pcount, open_byte = popen_byte, open_len = popen_len }
			end
		end
	end

	local parts = {}
	local current_pieces = {}
	local current_bytes = 0
	local current_blocks = 0
	local open_byte = nil
	local open_len = 0

	local function flush_part()
		if #current_pieces > 0 then
			parts[#parts + 1] = {
				text = #current_pieces == 1 and current_pieces[1] or table.concat(current_pieces, "\n\n"),
				bytes = current_bytes,
				blocks = current_blocks,
			}
			current_pieces = {}
			current_bytes = 0
			current_blocks = 0
			open_byte = nil
			open_len = 0
		end
	end

	for _, piece in ipairs(pieces) do
		if #current_pieces == 0 then
			current_pieces[1] = piece.text
			current_bytes = #piece.text
			current_blocks = piece.blocks
			open_byte = piece.open_byte
			open_len = piece.open_len
		else
			local next_bytes = current_bytes + 2 + #piece.text
			local next_blocks, next_open_byte, next_open_len
			if next_bytes <= MAX_RICH_MARKDOWN_BYTES then
				if open_byte == nil then
					next_blocks = current_blocks + piece.blocks
					next_open_byte = piece.open_byte
					next_open_len = piece.open_len
				else
					next_blocks, next_open_byte, next_open_len = block_count_state(piece.text, current_blocks, open_byte, open_len)
				end
			end
			if next_bytes <= MAX_RICH_MARKDOWN_BYTES and next_blocks <= MAX_RICH_BLOCKS then
				current_pieces[#current_pieces + 1] = piece.text
				current_bytes = next_bytes
				current_blocks = next_blocks
				open_byte = next_open_byte
				open_len = next_open_len
			else
				flush_part()
				current_pieces[1] = piece.text
				current_bytes = #piece.text
				current_blocks = piece.blocks
				open_byte = piece.open_byte
				open_len = piece.open_len
			end
		end
	end
	flush_part()

	if #parts == 0 then
		errors.raise("ValueError", "Telegram outbound markdown produced no visible part")
	end
	local out = table.create(#parts, 0)
	for index, part in ipairs(parts) do
		if part.text == "" or part.bytes > MAX_RICH_MARKDOWN_BYTES or part.blocks > MAX_RICH_BLOCKS then
			errors.raise("ValueError", "Telegram outbound markdown part exceeds provider limit")
		end
		out[index] = { ordinal = index, markdown = part.text }
	end
	return out
end

function outbound.plain_rich_message(markdown)
	return {
		blocks = { { type = "paragraph", text = markdown } },
		skip_entity_detection = true,
	}
end

local REJECTION_MARKERS = {
	"can't parse",
	"cannot parse",
	"parse error",
	"markdown",
	"message entity",
	"rich message entity",
}

function outbound.is_rich_markdown_rejection(error_code, message)
	if error_code ~= 400 then
		return false
	end
	local description = message:lower()
	for _, marker in ipairs(REJECTION_MARKERS) do
		if description:find(marker, 1, true) then
			return true
		end
	end
	return false
end

local function copy(t)
	local out = {}
	for k, v in pairs(t) do
		out[k] = v
	end
	return out
end

-- provider_failure raises what a failed Bot API call means for the send.
local function provider_failure(e)
	if errors.is(e, "TelegramApiError") then
		local code = tostring(e.error_code or e.http_status)
		if e.malformed then
			errors.raise_channel("ChannelError", e.message, { phase = "send", delivery = "unknown", code = code })
		end
		if e.retry_after ~= nil then
			errors.raise_channel("ChannelRateLimitError", e.message,
				{ phase = "send", code = code, retry_after = e.retry_after })
		end
		errors.raise_channel("ChannelRejectedError", e.message, { phase = "send", code = code })
	end
	if errors.is(e, "TelegramTransportError") then
		local cls = e.error_type == "TimeoutError" and "ChannelTimeoutError" or "ChannelConnectionError"
		errors.raise_channel(cls, e.message, { phase = "send" })
	end
	error(e, 0)
end

local function receipt(message, thread, details)
	local provider_message_id = message.message_id
	if not values.int(provider_message_id) or provider_message_id <= 0 then
		return {
			status = "unknown",
			error = "Telegram send acknowledgement omitted message_id",
			error_kind = "invalid_send_ack",
			receipt = details,
		}
	end
	local chat = message.chat
	local chat_id = values.map(chat) and chat.id or nil
	local provider_thread_id
	if values.int(chat_id) and chat_id ~= 0 then
		provider_thread_id = thread:with_chat(chat_id):provider_thread_id()
	end
	return {
		status = "confirmed",
		provider_message_id = tostring(provider_message_id),
		provider_thread_id = provider_thread_id,
		receipt = details,
	}
end

local Outbound = setmetatable({}, { __index = approval.Approval })
Outbound.__index = Outbound

function outbound.new(input, token)
	return approval.Approval.init(setmetatable({}, Outbound), input, token)
end

-- prepare_send is the parts of request: {send(attempt), message, idempotent}.
function Outbound:prepare_send(request)
	local thread = identity.parse_provider_thread_id(request.target.thread_id)
	if self.bot_id == nil then
		errors.raise("RuntimeError", "Telegram bot identity is not initialized")
	end
	if thread.bot_id ~= self.bot_id then
		errors.raise_channel("ChannelRejectedError", "Telegram outbound route belongs to another bot",
			{ phase = "prepare" })
	end
	if request.delivery_handle ~= nil then
		thread = thread:with_chat("@" .. request.delivery_handle)
	end
	local reply = approval.provider_message_id(request.target.reply_to_message_id)
	local parts = outbound.split_rich_markdown(request.body)
	local prepared = request.attachments and #request.attachments > 0
		and attachments.prepare_outbound(request.attachments) or values.EMPTY
	local operations = table.create(#parts + #prepared, 0)
	for _, part in ipairs(parts) do
		local message = copy(request)
		message.body = part.markdown
		message.attachments = values.EMPTY
		if part.ordinal ~= 1 then
			message.target = copy(request.target)
			message.target.reply_to_message_id = nil
		end
		local part_reply = part.ordinal == 1 and reply or nil
		operations[#operations + 1] = {
			send = function(attempt)
				return self:send_rich_part(thread, part_reply, part, attempt)
			end,
			message = message,
		}
	end
	for index, attachment in ipairs(prepared) do
		reply = (#parts == 0 and index == 1) and reply or nil
		local message = copy(request)
		message.body = ""
		message.attachments = { attachment.descriptor }
		message.target = copy(request.target)
		message.target.reply_to_message_id = reply ~= nil and tostring(reply) or nil
		local document_reply, ordinal = reply, #parts + index
		operations[#operations + 1] = {
			send = function(attempt)
				return self:send_document_part(thread, document_reply, ordinal, attachment, attempt)
			end,
			message = message,
		}
	end
	return operations, prepared
end

function Outbound:send_rich_part(thread, reply, part, attempt)
	local client = self.api
	if client == nil then
		errors.raise_channel("ChannelConnectionError", "Telegram channel is not ready",
			{ phase = "connect", delivery = "not_sent" })
	end
	local payload = { chat_id = thread.chat_id, rich_message = { markdown = part.markdown } }
	if thread.topic_id ~= 0 then
		payload.message_thread_id = thread.topic_id
	end
	if reply ~= nil then
		payload.reply_parameters = { message_id = reply }
	end
	local deadline_ms = bcn.monotonic_ms() + attempt.timeout_ms
	local timeout = attempt.timeout_ms / 1000
	local delivery_format = "markdown"
	local ok, message = pcall(client.send_rich_message, client, payload, timeout)
	if not ok and errors.is(message, "TelegramApiError")
		and outbound.is_rich_markdown_rejection(message.error_code, message.message) then
		local remaining_ms = deadline_ms - bcn.monotonic_ms()
		if remaining_ms <= 0 then
			errors.raise_channel("ChannelTimeoutError", "Telegram sendRichMessage deadline expired",
				{ phase = "send", delivery = "not_sent" })
		end
		payload.rich_message = outbound.plain_rich_message(part.markdown)
		delivery_format = "blocks"
		ok, message = pcall(client.send_rich_message, client, payload, remaining_ms / 1000)
	end
	if not ok then
		provider_failure(message)
	end
	return receipt(message, thread, { ordinal = part.ordinal, kind = "rich_message", format = delivery_format })
end

local INVALID_ATTACHMENT = { OSError = true, TypeError = true, ValueError = true }

function Outbound:send_document_part(thread, reply, ordinal, attachment, attempt)
	local client = self.api
	if client == nil then
		errors.raise_channel("ChannelConnectionError", "Telegram channel is not ready",
			{ phase = "connect", delivery = "not_sent" })
	end
	local payload = { chat_id = thread.chat_id }
	if thread.topic_id ~= 0 then
		payload.message_thread_id = thread.topic_id
	end
	if reply ~= nil then
		payload.reply_parameters = { message_id = reply }
	end
	local ok, message = pcall(client.send_document, client, payload, attachment.descriptor.path,
		attachment.stamp, attachment.descriptor.name, attachment.media_type, attempt.timeout_ms / 1000)
	if not ok then
		if INVALID_ATTACHMENT[errors.class(message)] then
			errors.raise_channel("ChannelRejectedError", "Telegram attachment changed after preflight",
				{ phase = "prepare", code = "invalid_attachment" })
		end
		provider_failure(message)
	end
	return receipt(message, thread, {
		ordinal = ordinal,
		kind = "document",
		name = attachment.descriptor.name,
		media_type = attachment.media_type,
		size_bytes = attachment.size_bytes,
	})
end

return outbound
