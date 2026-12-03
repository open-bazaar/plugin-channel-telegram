-- Existing Telegram request and lifecycle budgets are retained.
local bcn = require "bcn"
local api = require "api"
local attachments = require "attachments"
local errors = require "errors"
local identity = require "identity"
local markdown = require "markdown"
local values = require "values"

local channel = {}

local MAX_RECONNECT_DELAY_SECONDS <const> = 30.0
local TYPING_REQUEST_TIMEOUT_SECONDS <const> = 10.0

function channel.audit_error(e)
	local kind
	if errors.is(e, "TelegramApiError") then
		kind = e.error_code ~= nil and "telegram_api_" .. e.error_code or "telegram_api_error"
	elseif errors.is(e, "TelegramTransportError") then
		kind = "telegram_transport_" .. e.error_type
	else
		kind = errors.class(e)
	end
	return { kind = kind, message = errors.message(e) }
end

local audit_error = channel.audit_error

local function retry_delay(e, backoff)
	if errors.is(e, "TelegramApiError") and e.retry_after ~= nil and e.retry_after > 0 then
		return e.retry_after + 0.0
	end
	return backoff
end

local function safe_display_name(value)
	if not values.str(value) or bcn.text.is_blank(value) or value:find("]", 1, true) then
		return nil
	end
	if utf8.len(value) then
		for _, c in utf8.codes(value) do
			-- categories Cc, Zl and Zp
			if c < 0x20 or (c >= 0x7F and c <= 0x9F) or c == 0x2028 or c == 0x2029 then
				return nil
			end
		end
	end
	return value
end

-- message_topic_id is message_thread_id, fallback when absent, nil when invalid.
function channel.message_topic_id(message, fallback)
	local value = message.message_thread_id
	if values.null(value) then
		return fallback
	end
	if not values.int(value) or value < 0 then
		return nil
	end
	return value
end

local message_topic_id = channel.message_topic_id

local Channel = {}
Channel.__index = Channel
channel.Channel = Channel

function Channel.init(self, input, token)
	self.input = input
	self.token = token
	self.started_at_s = bcn.now() // 1000
	self.stopping = false
	self.running = false
	self.api = nil
	self.bot_id = nil
	self.bot_id_str = nil
	self.bot_username = nil
	self.bot_username_lower = nil
	self.bot_at_username = nil
	self.bot_first_name = nil
	self.identity_table = nil
	self.renderer = nil
	self.typing = {}
	self.topic_display_names = {}
	self.reviews = {}
	self.group_threads = {}
	self.group_messages = {}
	self.agent_addr = ".agent." .. bcn.instance.agent
	return self
end

function Channel:name()
	return "telegram"
end

function Channel:publish(event_name, payload, target_kind, err)
	bcn.audit.publish(event_name, {
		agent_id = bcn.instance.agent,
		channel = self:name(),
		target_kind = target_kind,
	}, payload, nil, err)
end

-- deliver hands an inbound message to the agent.
function Channel:deliver(message)
	bcn.send(self.agent_addr, "inbound", message)
end

function Channel:get_identity()
	if self.identity_table == nil then
		errors.raise("RuntimeError", "Telegram bot identity is not initialized")
	end
	return self.identity_table
end

function Channel:forget_review(event)
	if event.agent_id ~= self.input.agent_id then
		return
	end
	local chat_id = self.group_threads[event.thread_id]
	self.group_threads[event.thread_id] = nil
	if chat_id ~= nil then
		self.reviews[chat_id] = nil
	end
end

function Channel:start(timeout)
	if self.running then
		return
	end
	if timeout <= 0 then
		errors.raise("TimeoutError", "Telegram channel startup deadline expired")
	end
	local deadline = bcn.monotonic_ms() + timeout * 1000
	self.stopping = false
	self.topic_display_names = {}
	self.reviews = {}
	self.group_threads = {}
	self.group_messages = {}
	local client = api.new(self.token)
	self.api = client
	local ok, err = pcall(function()
		local backoff = 1.0
		local bot
		while true do
			local remaining = (deadline - bcn.monotonic_ms()) / 1000
			if remaining <= 0 then
				errors.raise("TimeoutError", "Telegram channel startup deadline expired")
			end
			local got, result = pcall(client.get_me, client, remaining)
			if got then
				bot = result
				break
			end
			if not errors.is(result, "TelegramApiError") and not errors.is(result, "TelegramTransportError") then
				error(result, 0)
			end
			local delay = retry_delay(result, backoff)
			if bcn.monotonic_ms() + delay * 1000 >= deadline then
				error(result, 0)
			end
			backoff = math.min(backoff * 2, MAX_RECONNECT_DELAY_SECONDS)
			self:publish("channel.connection.failed", { retry_in_ms = math.ceil(delay * 1000) }, nil, audit_error(result))
			bcn.sleep(math.ceil(delay * 1000))
		end
		local bot_id, is_bot, username, first_name = bot.id, bot.is_bot, bot.username, bot.first_name
		if not values.int(bot_id) or is_bot ~= true
			or (not values.null(username) and (not values.str(username) or username == ""))
			or not values.str(first_name) or first_name == "" then
			errors.raise("ValueError", "Telegram getMe returned an invalid bot identity")
		end
		self.bot_id = bot_id
		self.bot_id_str = tostring(bot_id)
		self.bot_username = values.str(username) and username or nil
		self.bot_username_lower = self.bot_username and self.bot_username:lower() or ""
		self.bot_at_username = self.bot_username_lower ~= "" and ("@" .. self.bot_username_lower) or ""
		self.bot_first_name = first_name
		self.identity_table = {
			id = self.bot_id_str,
			name = self.bot_username and self.bot_username .. "(" .. first_name .. ")" or first_name,
		}
		self.renderer = markdown.renderer(bot_id, self.bot_username or "")
		if deadline - bcn.monotonic_ms() <= 0 then
			errors.raise("TimeoutError", "Telegram channel startup deadline expired")
		end
		self.running = true
		bcn.fork(function()
			local ran, failure = pcall(self.run, self)
			if not self.stopping then
				bcn.log.error("Telegram channel runner failed: %s",
					ran and "Telegram channel runner stopped unexpectedly" or errors.message(failure))
			end
		end)
	end)
	if not ok then
		self.stopping = true
		self.running = false
		self.typing = {}
		self.api = nil
		self.bot_id = nil
		self.bot_id_str = nil
		self.bot_username = nil
		self.bot_username_lower = nil
		self.bot_at_username = nil
		self.bot_first_name = nil
		self.identity_table = nil
		self.renderer = nil
		error(err, 0)
	end
end

-- stop ends polling; the host cancels a poll still in flight when the instance exits.
function Channel:stop(_)
	self.stopping = true
	self.running = false
	self.typing = {}
	self.api = nil
	self.bot_id = nil
	self.bot_id_str = nil
	self.bot_username = nil
	self.bot_username_lower = nil
	self.bot_at_username = nil
	self.bot_first_name = nil
	self.identity_table = nil
	self.renderer = nil
end

local TYPING = {
	["content.delta"] = true,
	["compaction.started"] = true,
	["compaction.completed"] = true,
	["tool.started"] = true,
	["tool.completed"] = true,
	["tool.failed"] = true,
	["tool.text.delta"] = true,
	["tool.patch.updated"] = true,
	["tool.interaction"] = true,
	["usage.updated"] = true,
}

function Channel:show_typing(item, target)
	local payload = item.payload
	if type(payload) == "table" and TYPING[payload.type] and not self.typing[target.thread_id] then
		local thread = identity.parse_provider_thread_id(target.thread_id)
		local typing = self.typing
		typing[target.thread_id] = true
		bcn.fork(function()
			local ok, err = pcall(self.send_typing_action, self, thread, target.kind)
			typing[target.thread_id] = nil
			if not ok then
				error(err, 0)
			end
		end)
	end
end

function Channel:send_typing_action(thread, target_kind)
	local client = self.api
	if client == nil then
		return
	end
	local ok, err = pcall(client.send_chat_action, client, thread.chat_id, "typing",
		thread.topic_id ~= 0 and thread.topic_id or nil, TYPING_REQUEST_TIMEOUT_SECONDS)
	if not ok then
		self:publish("channel.typing.failed", { provider_thread_id = thread:provider_thread_id() }, target_kind,
			audit_error(err))
	end
end

function Channel:backfill_provider_thread_id(provider_thread_id)
	return provider_thread_id
end

function Channel:dm_address(request)
	if (request.sender_kind ~= "human" and request.sender_kind ~= "agent") or request.sender_id == nil then
		return nil
	end
	local chat_id = values.integer(request.sender_id)
	if chat_id == nil then
		return nil
	end
	if self.bot_id == nil or self.bot_id_str == nil then
		errors.raise("RuntimeError", "Telegram bot identity is not initialized")
	end
	local thread = identity.new(self.bot_id, chat_id, 0)
	return {
		channel_session_id = thread:channel_session_id(),
		thread_id = thread:session_id(),
		provider_thread_id = thread:provider_thread_id(),
		delivery_handle = request.sender_kind == "agent" and request.sender_name or nil,
		channel_identity = self.bot_id_str,
	}
end

function Channel:run()
	local client = self.api
	if client == nil then
		errors.raise("RuntimeError", "Telegram API client is not initialized")
	end
	local offset
	local delay_seconds = 1.0
	local failed = false
	self:publish("channel.connection.connected", { identity = self:get_identity() })
	while not self.stopping do
		local ok, updates = pcall(client.get_updates, client, offset)
		if self.stopping then
			return
		end
		if not ok then
			local delay = retry_delay(updates, delay_seconds)
			delay_seconds = math.min(delay_seconds * 2, MAX_RECONNECT_DELAY_SECONDS)
			failed = true
			self:publish("channel.connection.failed", { retry_in_ms = math.ceil(delay * 1000) }, nil,
				audit_error(updates))
			bcn.sleep(math.ceil(delay * 1000))
		else
			delay_seconds = 1.0
			if failed then
				failed = false
				self:publish("channel.connection.connected", { identity = self:get_identity() })
			end
			for _, update in ipairs(updates) do
				if self.stopping then
					return
				end
				local update_id = update.update_id
				if not values.int(update_id) or update_id < 0 then
					self:publish("channel.update.filtered", { update_id = bcn.json.null, reason = "invalid_update_id" })
				else
					local handled, err = pcall(self.dispatch_update, self, update, update_id)
					if not handled then
						self:publish("channel.update.filtered", { update_id = update_id, reason = "handler_error" }, nil,
							audit_error(err))
					end
					offset = update_id + 1
				end
			end
		end
	end
end

function Channel:dispatch_update(update, update_id)
	if values.map(update.message) then
		self:handle_message(update.message, update_id, false)
		return
	end
	if values.map(update.edited_message) then
		self:handle_message(update.edited_message, update_id, true)
		return
	end
	if values.map(update.callback_query) then
		return
	end
	self:publish("channel.update.filtered", { update_id = update_id, reason = "unsupported_update" })
end

-- presentation says how a target should be named, by what kind of chat it is.
function Channel:presentation(chat, target_kind, topic_id, topic_presentation)
	if target_kind == "dm" then
		local username = chat.username
		local handle = nil
		if values.str(username) then
			handle = username:byte(1) == 64 and username:sub(2) or username
		end
		return { handle = handle ~= "" and handle or nil }
	end
	if topic_id ~= 0 then
		return topic_presentation
	end
	return { display_name = safe_display_name(chat.title) }
end

-- activation decides whether a message is addressed to this bot, and whether it is old.
function Channel:activation(message, content, bot_id, bot_username, provider_time_s)
	local use_cached = self.bot_at_username ~= nil and (self.bot_username or "") == bot_username
	local explicit_mention = content.rich_mentions_agent
		or (#content.entities > 0 and channel.explicitly_mentions_current_bot(
			content.body,
			content.entities,
			bot_id,
			use_cached and self.bot_username_lower or bot_username,
			use_cached and self.bot_at_username or nil
		))
	local reply = message.reply_to_message
	local reply_to_current_bot = false
	if values.map(reply) then
		local reply_sender = reply.from
		reply_to_current_bot = values.map(reply_sender) and reply_sender.id == bot_id
	end
	local activates_agent = explicit_mention or reply_to_current_bot
	local historical = provider_time_s < self.started_at_s
	return {
		activates_agent = activates_agent,
		notifies_runtime = not historical or activates_agent,
		historical = historical,
		reason = explicit_mention and "mention" or reply_to_current_bot and "reply_to_bot" or "none",
	}
end

local CHAT_TYPES = { private = true, group = true, supergroup = true }

-- read_message reads a message update, or names the reason it was filtered.
function Channel:read_message(message, bot_id, bot_username, edited)
	local provider_sender = message.from
	if values.map(provider_sender) and provider_sender.id == bot_id then
		return "current_bot_message"
	end
	local chat = message.chat
	if not values.map(chat) then
		return "invalid_chat"
	end
	local chat_type = chat.type
	if not values.str(chat_type) or not CHAT_TYPES[chat_type] then
		return "unsupported_chat_type"
	end
	local chat_id = chat.id
	local provider_message_id = message.message_id
	local provider_time_s = edited and message.edit_date or message.date
	local topic_id = message_topic_id(message, 0)
	if not values.int(chat_id) or chat_id == 0
		or not values.int(provider_message_id) or provider_message_id < 0
		or not values.int(provider_time_s) or provider_time_s < 0
		or topic_id == nil then
		return "invalid_message_identity"
	end

	if topic_id == 0 and values.map(message.forum_topic_created) then
		topic_id = provider_message_id
	end

	local topic_presentation = self:topic_presentation(message, chat_id, topic_id)

	local content = self:content(message, bot_id, bot_username)
	if content == nil then
		return "unsupported_message_content"
	end
	return {
		chat = chat,
		chat_type = chat_type,
		chat_id = chat_id,
		provider_message_id = provider_message_id,
		provider_time_s = provider_time_s,
		edit_version = edited and tostring(provider_time_s) or nil,
		topic_id = topic_id,
		topic_presentation = topic_presentation,
		content = content,
	}
end

function Channel:handle_message(message, update_id, edited)
	local bot_id = self.bot_id
	local bot_username = self.bot_username or ""
	if bot_id == nil then
		errors.raise("RuntimeError", "Telegram bot identity is not initialized")
	end

	local update = self:read_message(message, bot_id, bot_username, edited)
	if type(update) == "string" then
		self:publish("channel.update.filtered", { update_id = update_id, reason = update })
		return
	end

	local thread = identity.new(bot_id, update.chat_id, update.topic_id)
	local target_kind = update.chat_type == "private" and "dm" or "group"
	local presentation = self:presentation(update.chat, target_kind, update.topic_id, update.topic_presentation)
	local sender = self:sender(message)
	local activation = self:activation(message, update.content, bot_id, bot_username, update.provider_time_s)
	local reply = message.reply_to_message

	local approved = false
	if target_kind == "group" and thread.topic_id ~= 0 then
		local main = identity.new(bot_id, update.chat_id, 0)
		local review = self:group_review(main)
		if review == nil then
			self:group_message(main, update.chat, sender)
		end
		approved = review == "approved"
	end

	local received_at_ms = bcn.now()
	local reference
	if values.map(reply) then
		reference = self:queue_reply_backfill(reply, update_id, thread, target_kind, presentation, update.chat_type,
			received_at_ms, approved)
	end

	self:deliver {
		id = thread:message_id(update.provider_message_id),
		thread_id = thread:session_id(),
		channel_session_id = thread:channel_session_id(),
		provider_chat_id = tostring(thread.chat_id),
		provider_message_id = tostring(update.provider_message_id),
		edit_version = update.edit_version,
		received_at_ms = received_at_ms,
		sender = sender,
		message_type = update.content.message_type,
		target = { kind = target_kind, thread_id = thread:provider_thread_id(), reply_to_message_id = reference },
		body = update.content.body,
		target_presentation = presentation,
		mentions_agent = activation.activates_agent,
		notifies_runtime = activation.notifies_runtime,
		attachments = update.content.attachments,
		occurred_at_ms = update.provider_time_s * 1000,
		metadata = {
			review = approved and "approved" or nil,
			provider_reply_to_message_id = reference,
			telegram_update_id = update_id,
			telegram_chat_id = update.chat_id,
			telegram_message_thread_id = update.topic_id,
			threaded = true,
			telegram_chat_type = update.chat_type,
			sender_kind = sender.kind,
			historical = activation.historical,
			activation_reason = activation.reason,
			rich_message = update.content.rich_message,
		},
	}
end

-- group_review is the review of a group's main conversation, as the agent keeps it.
function Channel:group_review(main)
	local review = self.reviews[main.chat_id]
	if review ~= nil then
		return review
	end
	local session = bcn.call(self.agent_addr, "channel_session", main:channel_session_id(),
		main:session_id())
	if session == nil then
		return nil
	end
	self.reviews[main.chat_id] = session.review
	self.group_threads[session.thread_id] = main.chat_id
	return session.review
end

function Channel:group_message(main, chat, sender)
	if self.group_messages[main.chat_id] then
		return
	end
	self.group_messages[main.chat_id] = true
	local presentation = self:presentation(chat, "group", 0, nil)
	self:deliver {
		id = bcn.uuid.v5(bcn.uuid.url, main:provider_thread_id() .. ":group"),
		thread_id = main:session_id(),
		channel_session_id = main:channel_session_id(),
		provider_chat_id = tostring(main.chat_id),
		provider_message_id = "group:" .. main.chat_id,
		received_at_ms = bcn.now(),
		sender = sender,
		target = { kind = "group", thread_id = main:provider_thread_id() },
		body = presentation ~= nil and presentation.display_name or tostring(main.chat_id),
		target_presentation = presentation,
		mentions_agent = true,
		notifies_runtime = true,
		attachments = values.EMPTY,
		message_type = "text",
		metadata = { telegram_event_type = "group", sender_kind = sender.kind },
	}
end

function Channel:queue_reply_backfill(reply, update_id, thread, target_kind, presentation, chat_type, received_at_ms,
	approved)
	local reply_chat = reply.chat
	if not values.map(reply_chat) or reply_chat.id ~= thread.chat_id then
		return nil
	end
	local provider_message_id = reply.message_id
	if not values.int(provider_message_id) or provider_message_id < 0 then
		return nil
	end
	local topic_id = message_topic_id(reply, thread.topic_id)
	if topic_id == nil or topic_id ~= thread.topic_id then
		return nil
	end
	local bot_id = self.bot_id
	local bot_username = self.bot_username or ""
	if bot_id == nil then
		errors.raise("RuntimeError", "Telegram bot identity is not initialized")
	end
	local content = self:content(reply, bot_id, bot_username)
	if content == nil then
		return tostring(provider_message_id)
	end

	local sender = self:sender(reply)
	local provider_time_s = reply.date
	local provider_time_ms, historical
	if values.int(provider_time_s) and provider_time_s >= 0 then
		provider_time_ms = provider_time_s * 1000
		historical = provider_time_s < self.started_at_s
	end

	self:deliver {
		id = thread:message_id(provider_message_id),
		thread_id = thread:session_id(),
		channel_session_id = thread:channel_session_id(),
		provider_chat_id = tostring(thread.chat_id),
		provider_message_id = tostring(provider_message_id),
		received_at_ms = received_at_ms,
		sender = sender,
		message_type = content.message_type,
		target = { kind = target_kind, thread_id = thread:provider_thread_id() },
		body = content.body,
		target_presentation = presentation,
		mentions_agent = false,
		notifies_runtime = false,
		attachments = content.attachments,
		occurred_at_ms = provider_time_ms,
		metadata = {
			review = approved and "approved" or nil,
			telegram_update_id = update_id,
			telegram_chat_id = thread.chat_id,
			telegram_message_thread_id = thread.topic_id,
			threaded = true,
			telegram_chat_type = chat_type,
			sender_kind = sender.kind,
			historical = historical,
			activation_reason = "none",
			quoted_backfill = true,
			rich_message = content.rich_message,
		},
	}
	return tostring(provider_message_id)
end

function Channel:content(message, bot_id, bot_username)
	local body, message_type, entities = channel.text_projection(message)
	local rich_message = message.rich_message
	local rich_mentions_agent = false
	local has_rich_message = values.map(rich_message)
	if has_rich_message then
		local renderer = (self.renderer ~= nil and self.bot_id == bot_id and (self.bot_username or "") == bot_username)
			and self.renderer or markdown.renderer(bot_id, bot_username)
		local rich_view = renderer:render(rich_message)
		rich_mentions_agent = rich_view.mentions_agent
		if body == nil then
			body = rich_view.body
			message_type = "rich_message"
		end
	end

	local sources = attachments.sources(message)
	local inbound = attachments.inbound(sources)
	if body == nil then
		if #inbound == 0 then
			return nil
		end
		body = ""
		message_type = has_rich_message and "rich_message" or sources[1].kind
	end
	return {
		body = body,
		message_type = message_type,
		entities = entities,
		rich_mentions_agent = rich_mentions_agent,
		rich_message = has_rich_message,
		attachments = inbound,
	}
end

function Channel:topic_presentation(message, chat_id, topic_id)
	if topic_id == 0 then
		return nil
	end
	local key = chat_id .. ":" .. topic_id
	local present, observed_name = channel.observed_topic_name(message)
	if present then
		local display_name = safe_display_name(observed_name)
		if display_name == nil then
			self.topic_display_names[key] = nil
			return {}
		end
		self.topic_display_names[key] = display_name
	end
	local display_name = self.topic_display_names[key]
	if display_name == nil then
		return nil
	end
	return { display_name = display_name }
end

-- observed_topic_name is whether the message names its topic, and the name.
function channel.observed_topic_name(message)
	local created = message.forum_topic_created
	if values.map(created) and created.name ~= nil then
		return true, created.name
	end
	local edited = message.forum_topic_edited
	if values.map(edited) and edited.name ~= nil then
		return true, edited.name
	end
	return false
end

local function username(sender)
	return values.str(sender.username) and sender.username ~= "" and sender.username or nil
end

local function profile_name(sender)
	local first = safe_display_name(sender.first_name)
	local last = safe_display_name(sender.last_name)
	if first ~= nil and last ~= nil then
		return first .. " " .. last
	end
	return first or last
end

local function sender_kind(message)
	local provider_sender = message.from
	if values.map(provider_sender) then
		if provider_sender.is_bot == true then
			return "agent"
		end
		if provider_sender.is_bot == false then
			return "human"
		end
	end
	return "unknown"
end

function Channel:sender(message)
	local from = message.from
	if values.map(from) and values.int(from.id) then
		return {
			id = tostring(from.id),
			name = username(from),
			display_name = profile_name(from),
			kind = sender_kind(message),
		}
	end
	local sender_chat = message.sender_chat
	if values.map(sender_chat) and values.int(sender_chat.id) then
		return {
			id = tostring(sender_chat.id),
			name = username(sender_chat),
			display_name = safe_display_name(sender_chat.title),
			kind = sender_kind(message),
		}
	end
	return {
		id = self:get_identity().id,
		name = self.bot_username,
		display_name = self.bot_first_name,
		kind = "agent",
	}
end

local function entity_list(raw)
	if values.list(raw) and #raw > 0 then
		return raw
	end
	return values.EMPTY
end

function channel.text_projection(message)
	local text = message.text
	if values.str(text) and text ~= "" then
		return text, "text", entity_list(message.entities)
	end
	local caption = message.caption
	if values.str(caption) and caption ~= "" then
		return caption, "caption", entity_list(message.caption_entities)
	end
	return nil, "message", values.EMPTY
end

function channel.explicitly_mentions_current_bot(text, entities, bot_id, bot_username, at_name)
	if #entities == 0 then
		return false
	end
	local name = at_name ~= nil and bot_username or bot_username:lower()
	if at_name == nil then
		at_name = name ~= "" and ("@" .. name) or ""
	end
	for _, entity in ipairs(entities) do
		if values.map(entity) then
			local entity_type = entity.type
			if entity_type == "text_mention" then
				local user = entity.user
				if values.map(user) and user.id == bot_id then
					return true
				end
			elseif entity_type == "mention" or entity_type == "bot_command" then
				local entity_text = channel.utf16_entity_text(text, entity)
				if entity_text ~= nil then
					if entity_type == "mention" then
						if at_name ~= "" and entity_text:lower() == at_name then
							return true
						end
					else
						local _, separator, target = values.rpartition(entity_text, "@")
						if separator ~= "" and name ~= "" and target:lower() == name then
							return true
						end
					end
				end
			end
		end
	end
	return false
end

-- utf16_entity_text is the text an entity covers, counted in UTF-16 code units as
-- Telegram counts them; nil when it splits a surrogate pair or runs past the end.
function channel.utf16_entity_text(text, entity)
	local offset, length = entity.offset, entity.length
	if not values.int(offset) or offset < 0 or not values.int(length) or length <= 0 then
		return nil
	end
	if not utf8.len(text) then
		return nil
	end
	local target_end = offset + length
	local unit = 0
	local first, stop
	for position, code in utf8.codes(text) do
		if unit == offset then
			first = position
		end
		if unit == target_end then
			stop = position
			break
		end
		if code >= 0x10000 then
			if unit + 1 == offset or unit + 1 == target_end then
				return nil
			end
			unit = unit + 2
		else
			unit = unit + 1
		end
		if unit > target_end then
			return nil
		end
	end
	if unit == target_end and stop == nil then
		stop = #text + 1
	end
	if not first or not stop then
		return nil
	end
	return text:sub(first, stop - 1)
end

return channel
