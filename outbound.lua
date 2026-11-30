local approval = require "approval"
local attachments = require "attachments"
local errors = require "errors"
local identity = require "identity"
local values = require "values"

local outbound = {}

local MAX_RICH_MARKDOWN_BYTES = 32768
local MAX_RICH_BLOCKS = 500

-- fence is _FENCE: the opening run of backticks or tildes, and the rest of the line.
local function fence(line)
	local marker, rest = line:match "^%s*(```+)(.*)$"
	if not marker then
		marker, rest = line:match "^%s*(~~~+)(.*)$"
	end
	return marker, rest
end

local function list_item(line)
	return line:find "^%s*[-*+]%s" or line:find "^%s*%d+[.)]%s"
end

-- only reports whether text is one or more of character and nothing else.
local function only(text, character)
	return text ~= "" and text:gsub((character:gsub("%p", "%%%0")), "") == ""
end

-- block_count is at least as many blocks as Telegram counts for this Markdown.
--
-- A fenced block is one block. Any other line counts as the blocks it can open: a list
-- item with its paragraph and list, a quoted or table line with its container, and a
-- paragraph line as itself.
local function block_count(markdown)
	local count = 0
	local open
	for _, line in ipairs(values.splitlines(markdown)) do
		local marker, rest = fence(line)
		if open ~= nil then
			if marker ~= nil and marker:sub(1, 1) == open:sub(1, 1) and #marker >= #open and values.strip(rest) == "" then
				open = nil
			end
		elseif marker ~= nil then
			open = marker
			count = count + 1
		else
			local stripped = values.strip(line)
			if stripped ~= "" then
				if list_item(line) then
					count = count + 3
				elseif values.starts(stripped, ">") or values.starts(stripped, "|") then
					count = count + 2
				else
					count = count + 1
				end
			end
		end
	end
	return count
end

local function fits(markdown)
	return #markdown <= MAX_RICH_MARKDOWN_BYTES and block_count(markdown) <= MAX_RICH_BLOCKS
end

local function markdown_blocks(markdown)
	local blocks, lines = {}, {}
	local fence_character
	local fence_length = 0
	local details_depth = 0

	for _, line in ipairs(values.splitlines(markdown)) do
		local stripped = values.strip(line)
		local marker = fence(line)
		if fence_character == nil and marker ~= nil then
			fence_character = marker:sub(1, 1)
			fence_length = #marker
		elseif fence_character ~= nil and values.starts(stripped, string.rep(fence_character, fence_length)) then
			local first = stripped:match "^(%S+)"
			if first and only(first, fence_character) and #first >= fence_length then
				fence_character = nil
				fence_length = 0
			end
		end

		if fence_character == nil then
			local folded = stripped:lower()
			details_depth = details_depth + values.count(folded, "<details")
			details_depth = details_depth - values.count(folded, "</details>")
			details_depth = math.max(0, details_depth)
		end

		if stripped == "" and fence_character == nil and details_depth == 0 then
			if #lines > 0 then
				blocks[#blocks + 1] = values.strip_newlines(table.concat(lines, "\n"))
				lines = {}
			end
		else
			lines[#lines + 1] = line
		end
	end

	if #lines > 0 then
		blocks[#blocks + 1] = values.strip_newlines(table.concat(lines, "\n"))
	end
	local out = {}
	for _, block in ipairs(blocks) do
		if block ~= "" then
			out[#out + 1] = block
		end
	end
	return out
end

local function split_utf8_text(text, byte_limit)
	if byte_limit <= 0 then
		errors.raise("ValueError", "Telegram markdown byte limit must be positive")
	end
	local parts, current = {}, {}
	local current_bytes = 0
	for _, character in ipairs(values.chars(text)) do
		local size = #character
		if size > byte_limit then
			errors.raise("ValueError", "Telegram markdown contains an oversized character")
		end
		if #current > 0 and current_bytes + size > byte_limit then
			parts[#parts + 1] = table.concat(current)
			current = {}
			current_bytes = 0
		end
		current[#current + 1] = character
		current_bytes = current_bytes + size
	end
	if #current > 0 then
		parts[#parts + 1] = table.concat(current)
	end
	return parts
end

local function split_oversized_block(block)
	local lines = values.splitlines(block)
	if #lines >= 3 then
		local marker = fence(lines[1])
		if marker ~= nil then
			local closing = values.strip(lines[#lines])
			if only(closing, marker:sub(1, 1)) and #closing >= #marker then
				local prefix = lines[1] .. "\n"
				local suffix = "\n" .. lines[#lines]
				local budget = MAX_RICH_MARKDOWN_BYTES - #prefix - #suffix
				if budget <= 0 then
					errors.raise("ValueError", "Telegram code fence exceeds provider limit")
				end
				local content = table.concat(lines, "\n", 2, #lines - 1)
				local out = {}
				for i, part in ipairs(split_utf8_text(content, budget)) do
					out[i] = prefix .. part .. suffix
				end
				return out
			end
		end
	end

	local pieces = {}
	local current = ""
	for _, line in ipairs(lines) do
		local candidate = current == "" and line or current .. "\n" .. line
		if fits(candidate) then
			current = candidate
		else
			if current ~= "" then
				pieces[#pieces + 1] = current
				current = ""
			end
			if #line <= MAX_RICH_MARKDOWN_BYTES then
				current = line
			else
				for _, piece in ipairs(split_utf8_text(line, MAX_RICH_MARKDOWN_BYTES)) do
					pieces[#pieces + 1] = piece
				end
			end
		end
	end
	if current ~= "" then
		pieces[#pieces + 1] = current
	end
	local out = {}
	for _, piece in ipairs(pieces) do
		if piece ~= "" then
			out[#out + 1] = piece
		end
	end
	return out
end

-- split_rich_markdown is markdown as the parts it is sent in: {ordinal, markdown}.
function outbound.split_rich_markdown(markdown)
	if not values.str(markdown) then
		errors.raise("TypeError", "Telegram outbound markdown must be text")
	end
	if values.strip(markdown) == "" then
		return {}
	end

	local pieces = {}
	for _, block in ipairs(markdown_blocks(markdown)) do
		if fits(block) then
			pieces[#pieces + 1] = block
		else
			for _, piece in ipairs(split_oversized_block(block)) do
				pieces[#pieces + 1] = piece
			end
		end
	end

	local parts = {}
	local current = ""
	for _, piece in ipairs(pieces) do
		local candidate = current == "" and piece or current .. "\n\n" .. piece
		if fits(candidate) then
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

	if #parts == 0 then
		errors.raise("ValueError", "Telegram outbound markdown produced no visible part")
	end
	local out = {}
	for index, part in ipairs(parts) do
		if part == "" or not fits(part) then
			errors.raise("ValueError", "Telegram outbound markdown part exceeds provider limit")
		end
		out[index] = { ordinal = index, markdown = part }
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
		if e.retry_after ~= nil then
			errors.raise_channel("ChannelRateLimitError", e.message,
				{ phase = "send", code = code, retry_after = e.retry_after })
		end
		errors.raise_channel("ChannelRejectedError", e.message, { phase = "send", code = code })
	end
	if errors.is(e, "TelegramTransportError") then
		errors.raise_channel("ChannelConnectionError", e.message, { phase = "send", delivery = "not_sent" })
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
	if tostring(thread.bot_id) ~= self:get_identity().id then
		errors.raise_channel("ChannelRejectedError", "Telegram outbound route belongs to another bot",
			{ phase = "prepare" })
	end
	if request.delivery_handle ~= nil then
		thread = thread:with_chat("@" .. request.delivery_handle)
	end
	local reply = approval.provider_message_id(request.target.reply_to_message_id)
	local parts = values.strip(request.body) ~= "" and outbound.split_rich_markdown(request.body) or {}
	local prepared = request.attachments and #request.attachments > 0
		and attachments.prepare_outbound(request.attachments) or {}
	local operations = {}
	for _, part in ipairs(parts) do
		local message = copy(request)
		message.body = part.markdown
		message.attachments = {}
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
	return operations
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
	local timeout = attempt.timeout_ms / 1000
	local delivery_format = "markdown"
	local ok, message = pcall(client.send_rich_message, client, payload, timeout)
	if not ok and errors.is(message, "TelegramApiError")
		and outbound.is_rich_markdown_rejection(message.error_code, message.message) then
		payload.rich_message = outbound.plain_rich_message(part.markdown)
		delivery_format = "blocks"
		ok, message = pcall(client.send_rich_message, client, payload, timeout)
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
