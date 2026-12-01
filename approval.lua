-- Existing Telegram request and lifecycle budgets are retained.
local bcn = require "bcn"
local channel = require "channel"
local errors = require "errors"
local identity = require "identity"
local values = require "values"

local approval = {}

local CALLBACK_PREFIX = "bcn"
local CALLBACK_ANSWER_TIMEOUT_SECONDS = 10.0
local RESOLVED_TOKEN_LIMIT = 256

local TEXT = {
	["approval.action.command_execution"] = "command execution",
	["approval.action.file_change"] = "file change",
	["approval.action.permissions"] = "permissions",
	["approval.button.approve"] = "✅ Approve",
	["approval.button.reject"] = "❎ Reject",
	["approval.callback.already_approved"] = "Already approved",
	["approval.callback.already_rejected"] = "Already rejected",
	["approval.callback.approved"] = "Approved",
	["approval.callback.invalid"] = "Approval is no longer valid",
	["approval.callback.rejected"] = "Rejected",
	["approval.callback.sender_mismatch"] = "This approval belongs to another user",
	["approval.callback.unknown_action"] = "Unknown approval action",
	["approval.card.status.approved"] = "Approved",
	["approval.card.status.rejected"] = "Rejected",
	["approval.feedback.approved"] = "Action approved",
	["approval.feedback.cancelled"] = "Action rejected: the approval request was cancelled",
	["approval.feedback.channel_stopped"] = "Action rejected: the Telegram channel stopped",
	["approval.feedback.rejected"] = "Action rejected",
}

local function resolved_callback_text(state)
	if state == "approved" then
		return TEXT["approval.callback.already_approved"]
	end
	if state == "rejected" then
		return TEXT["approval.callback.already_rejected"]
	end
	return TEXT["approval.callback.invalid"]
end

local BASE64URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

-- token_urlsafe is secrets.token_urlsafe(12): 12 random bytes, base64url.
local function token_urlsafe()
	local hex = bcn.sha256(bcn.uuid.v7() .. bcn.uuid.v7())
	local out = {}
	for i = 1, 24, 6 do
		local n = tonumber(hex:sub(i, i + 5), 16)
		for shift = 18, 0, -6 do
			local index = (n >> shift) & 63
			out[#out + 1] = BASE64URL:sub(index + 1, index + 1)
		end
	end
	return table.concat(out)
end

local function now_ms()
	return bcn.now()
end

local Approval = setmetatable({}, { __index = channel.Channel })
Approval.__index = Approval
approval.Approval = Approval

function Approval.init(self, input, token)
	channel.Channel.init(self, input, token)
	self.pending_approvals = {}
	self.approval_tokens_by_request = {}
	self.resolved_tokens = {}
	self.resolved_order = {}
	self.resolved_head = 1
	self.resolved_tail = 0
	self.tasks = { n = 0 }
	return self
end

-- spawn runs fn as an approval callback task the stop waits for.
function Approval:spawn(fn)
	local tasks = self.tasks
	tasks.n = tasks.n + 1
	bcn.fork(function()
		local ok, err = pcall(fn)
		tasks.n = tasks.n - 1
		if tasks.n == 0 and tasks.waiter then
			local waiter = tasks.waiter
			tasks.waiter = nil
			bcn.wakeup(waiter)
		end
		if not ok then
			error(err, 0)
		end
	end)
end

-- join waits up to ms for the running callback tasks.
function Approval:join(ms)
	local tasks = self.tasks
	if tasks.n == 0 or ms <= 0 then
		return
	end
	local waiter = {}
	tasks.waiter = waiter
	local timer = bcn.timeout(ms, function()
		if tasks.waiter == waiter then
			tasks.waiter = nil
			bcn.wakeup(waiter)
		end
	end)
	bcn.wait(waiter)
	timer.cancel()
end

local function resolve(pending, result)
	pending.result = result
	local waiter = pending.waiter
	if waiter then
		pending.waiter = nil
		bcn.wakeup(waiter)
	end
end

-- await waits for pending's decision until deadline_ms; nil once it has passed.
local function await(pending, deadline_ms)
	local remaining = deadline_ms - now_ms()
	if remaining <= 0 then
		return nil
	end
	local waiter = {}
	pending.waiter = waiter
	local timer = bcn.timeout(remaining, function()
		if pending.waiter == waiter then
			pending.waiter = nil
			bcn.wakeup(waiter)
		end
	end)
	bcn.wait(waiter)
	timer.cancel()
	return pending.result
end

function Approval:stop(timeout)
	local deadline = now_ms() + timeout * 1000
	self.stopping = true
	local decided_at_ms = now_ms()
	for _, pending in pairs(self.pending_approvals) do
		self:remember_resolved(pending.token, "stopped")
		if pending.result == nil then
			resolve(pending, {
				request_id = pending.request_id,
				decision = "rejected",
				scope = "once",
				decided_at_ms = decided_at_ms,
				reason = "channel_stopped",
			})
			self:close_approval_card(pending, TEXT["approval.feedback.channel_stopped"])
		end
	end
	self.pending_approvals = {}
	self.approval_tokens_by_request = {}
	self:join(math.max(0, deadline - now_ms()))
	channel.Channel.stop(self, math.max(0, deadline - now_ms()) / 1000)
end

function Approval:request_approval(request, timeout_ms)
	local request_id = request.approval.request_id
	if self.approval_tokens_by_request[request_id] ~= nil then
		errors.raise("ValueError", "Telegram approval request is already pending")
	end
	local client = self.api
	local bot_id = self.bot_id
	if client == nil or bot_id == nil then
		errors.raise("RuntimeError", "Telegram channel is not ready for approvals")
	end

	local thread = identity.parse_provider_thread_id(request.target.thread_id)
	if thread.bot_id ~= bot_id then
		errors.raise("ValueError", "Telegram approval route belongs to another bot")
	end
	if request.sender_id == nil then
		errors.raise("ValueError", "Telegram approval requires the original sender id")
	end

	local reply_to_message_id = approval.provider_message_id(request.target.reply_to_message_id)
	local started_ms = now_ms()
	local token = token_urlsafe()
	local text = self:approval_markdown(request)
	local pending = {
		request_id = request_id,
		token = token,
		provider_thread_id = request.target.thread_id,
		chat_id = thread.chat_id,
		topic_id = thread.topic_id,
		markdown = text,
		prompt_message_id = nil,
		expected_sender_id = request.sender_id,
	}
	self.pending_approvals[token] = pending
	self.approval_tokens_by_request[request_id] = token

	local payload = {
		chat_id = thread.chat_id,
		rich_message = { markdown = text, skip_entity_detection = true },
		reply_markup = {
			inline_keyboard = {
				{
					{ text = TEXT["approval.button.approve"], callback_data = CALLBACK_PREFIX .. ":approve:" .. token },
					{ text = TEXT["approval.button.reject"], callback_data = CALLBACK_PREFIX .. ":reject:" .. token },
				},
			},
		},
	}
	if thread.topic_id ~= 0 then
		payload.message_thread_id = thread.topic_id
	end
	if reply_to_message_id ~= nil then
		payload.reply_parameters = { message_id = reply_to_message_id }
	end

	local ok, result = pcall(function()
		local prompt = client:send_rich_message(payload, timeout_ms / 1000)
		local provider_prompt_message_id = prompt.message_id
		if not values.int(provider_prompt_message_id) or provider_prompt_message_id <= 0 then
			errors.raise("ValueError", "Telegram approval prompt has no message_id")
		end
		if pending.prompt_message_id ~= nil and pending.prompt_message_id ~= provider_prompt_message_id then
			errors.raise("ValueError", "Telegram approval prompt message correlation mismatch")
		end
		pending.prompt_message_id = provider_prompt_message_id
		if pending.result ~= nil then
			return pending.result
		end
		return await(pending, started_ms + timeout_ms)
	end)
	if self.pending_approvals[token] == pending then
		self.pending_approvals[token] = nil
	end
	if self.approval_tokens_by_request[request_id] == token then
		self.approval_tokens_by_request[request_id] = nil
	end
	if not ok then
		error(result, 0)
	end
	if result == nil then
		-- let the deadline expire the in-flight approval request
		self:remember_resolved(token, "rejected")
		self:close_approval_card(pending, TEXT["approval.feedback.cancelled"])
		return {
			request_id = request_id,
			decision = "rejected",
			scope = "once",
			decided_at_ms = now_ms(),
			reason = "timeout",
		}
	end
	return result
end

function Approval:dispatch_update(update, update_id)
	if values.map(update.callback_query) then
		self:handle_callback_query(update.callback_query)
		return
	end
	channel.Channel.dispatch_update(self, update, update_id)
end

-- callback_route confirms a callback came from the message and person it claims: the
-- message id, or the reason and text key it was turned down with.
function Approval:callback_route(pending, message, sender)
	local chat = message.chat
	local chat_id = values.map(chat) and chat.id or nil
	local message_id = message.message_id
	local topic_id = channel.message_topic_id(message, 0)
	local sender_id = sender.id
	if not values.int(chat_id) or chat_id ~= pending.chat_id
		or not values.int(message_id) or message_id <= 0
		or topic_id == nil or topic_id ~= pending.topic_id then
		return nil, "approval_callback_route_mismatch", "approval.callback.invalid"
	end
	if pending.prompt_message_id ~= nil and message_id ~= pending.prompt_message_id then
		return nil, "approval_callback_message_mismatch", "approval.callback.invalid"
	end
	if not values.int(sender_id) or tostring(sender_id) ~= pending.expected_sender_id then
		return nil, "approval_callback_sender_mismatch", "approval.callback.sender_mismatch"
	end
	return message_id
end

function Approval:callback_rejected(reason, pending)
	self:publish("channel.approval.callback.rejected", {
		reason = reason,
		provider_thread_id = pending == nil and bcn.json.null or pending.provider_thread_id,
	})
end

-- reject_callback turns down a callback, telling the person why.
function Approval:reject_callback(query_id, reason, text, pending)
	self:callback_rejected(reason, pending)
	self:schedule_callback_answer(query_id, text)
end

function Approval:handle_callback_query(callback_query)
	local query_id = callback_query.id
	if not values.str(query_id) or query_id == "" then
		self:callback_rejected("invalid_callback_query_id", nil)
		return
	end

	local decision, token = approval.callback_action(callback_query.data)
	if decision == nil then
		self:reject_callback(query_id, "unsupported_callback_query", TEXT["approval.callback.unknown_action"], nil)
		return
	end
	local pending = self.pending_approvals[token]
	if pending == nil then
		self:reject_callback(query_id, "resolved_approval_callback",
			resolved_callback_text(self.resolved_tokens[token]), nil)
		return
	end

	local message = callback_query.message
	local sender = callback_query.from
	if not values.map(message) or not values.map(sender) then
		self:reject_callback(query_id, "invalid_approval_callback", TEXT["approval.callback.invalid"], pending)
		return
	end
	local message_id, reason, text_key = self:callback_route(pending, message, sender)
	if message_id == nil then
		self:reject_callback(query_id, reason, TEXT[text_key], pending)
		return
	end

	pending.prompt_message_id = message_id
	if pending.result ~= nil then
		self:reject_callback(query_id, "duplicate_approval_callback",
			resolved_callback_text(self.resolved_tokens[token]), pending)
		return
	end

	local result = {
		request_id = pending.request_id,
		decision = decision,
		scope = "once",
		decided_at_ms = now_ms(),
	}
	self:remember_resolved(token, decision == "approved" and "approved" or "rejected")
	resolve(pending, result)
	self:spawn(function()
		self:complete_approval_resolution(pending, query_id, message_id, decision)
	end)
end

function Approval:close_approval_card(pending, feedback)
	if pending.prompt_message_id ~= nil then
		self:spawn(function()
			self:edit_approval_message(pending, pending.prompt_message_id, feedback)
		end)
	end
end

function Approval:complete_approval_resolution(pending, query_id, message_id, decision)
	local approved = decision == "approved"
	self:answer_callback(query_id, TEXT[approved and "approval.callback.approved" or "approval.callback.rejected"])
	self:edit_approval_message(pending, message_id,
		TEXT[approved and "approval.feedback.approved" or "approval.feedback.rejected"])
end

local HANDLED = { TelegramApiError = true, TelegramTransportError = true, TimeoutError = true, ValueError = true }

function Approval:edit_approval_message(pending, message_id, feedback)
	local client = self.api
	if client == nil then
		self:edit_failed(pending, { kind = "channel_stopped" })
		return
	end
	local payload = {
		chat_id = pending.chat_id,
		message_id = message_id,
		rich_message = {
			markdown = pending.markdown .. "\n\n" .. feedback,
			skip_entity_detection = true,
		},
		reply_markup = { inline_keyboard = bcn.json.array() },
	}
	local ok, err = pcall(client.edit_message_text, client, payload, CALLBACK_ANSWER_TIMEOUT_SECONDS)
	if not ok then
		if not HANDLED[errors.class(err)] then
			error(err, 0)
		end
		self:edit_failed(pending, channel.audit_error(err))
	end
end

function Approval:edit_failed(pending, err)
	self:publish("channel.approval.edit_failed", { provider_thread_id = pending.provider_thread_id }, nil, err)
end

function Approval:schedule_callback_answer(query_id, text)
	self:spawn(function()
		self:answer_callback(query_id, text)
	end)
end

function Approval:answer_callback(query_id, text)
	local client = self.api
	if client == nil then
		self:answer_failed { kind = "channel_stopped" }
		return
	end
	local ok, err = pcall(client.answer_callback_query, client, query_id, text, false, CALLBACK_ANSWER_TIMEOUT_SECONDS)
	if not ok then
		if not HANDLED[errors.class(err)] then
			error(err, 0)
		end
		self:answer_failed(channel.audit_error(err))
	end
end

function Approval:answer_failed(err)
	self:publish("channel.approval.callback.answer_failed", {}, nil, err)
end

function Approval:remember_resolved(token, state)
	if self.resolved_tokens[token] == nil then
		local tail = self.resolved_tail + 1
		self.resolved_tail = tail
		self.resolved_order[tail] = token
	end
	self.resolved_tokens[token] = state
	while self.resolved_tail - self.resolved_head + 1 > RESOLVED_TOKEN_LIMIT do
		local head = self.resolved_head
		local oldest = self.resolved_order[head]
		self.resolved_order[head] = nil
		self.resolved_head = head + 1
		self.resolved_tokens[oldest] = nil
	end
	if self.resolved_head > self.resolved_tail then
		self.resolved_head = 1
		self.resolved_tail = 0
	end
end

function approval.provider_message_id(value)
	if value == nil or values.starts(value, "group:") then
		return nil
	end
	local message_id = values.integer(value)
	if message_id == nil then
		errors.raise("ValueError", "Telegram reply message id must be an integer")
	end
	if message_id <= 0 then
		errors.raise("ValueError", "Telegram reply message id must be positive")
	end
	return message_id
end

-- callback_action is the decision and token a button's callback_data carries.
function approval.callback_action(data)
	if not values.str(data) then
		return nil
	end
	local prefix, separator, rest = values.partition(data, ":")
	local action, separator2, token = values.partition(rest, ":")
	if prefix ~= CALLBACK_PREFIX or separator == "" or separator2 == "" or token == "" then
		return nil
	end
	if action == "approve" then
		return "approved", token
	end
	if action == "reject" then
		return "rejected", token
	end
	return nil
end

local function markdown_fence(value)
	local longest, current = 0, 0
	for i = 1, #value do
		if value:byte(i) == 96 then
			current = current + 1
			if current > longest then
				longest = current
			end
		else
			current = 0
		end
	end
	return string.rep("`", math.max(3, longest + 1))
end

local DETAILS = {
	{ "reason", "" },
	{ "command", "Command: " },
	{ "grant_root", "Grant root: " },
	{ "cwd", "Working directory: " },
	{ "tool_name", "Tool: " },
	{ "tool_input", "Input: " },
	{ "permissions", "Permissions: " },
}

local ACTIONS = {
	command_execution = "command execution",
	file_change = "file change",
	permissions = "permissions",
}

function Approval:approval_markdown(request)
	local action = ACTIONS[request.approval.action] or request.approval.action:gsub("_", " ")
	local details = request.approval.details or {}
	local lines = {}
	for _, item in ipairs(DETAILS) do
		local key, label = item[1], item[2]
		if values.truthy(details[key]) then
			lines[#lines + 1] = label .. values.str_of(details[key])
		end
	end
	local description = values.strip(table.concat(lines, "\n"))
	if values.length(description) > 4000 then
		description = values.prefix(description, 3999) .. "…"
	end
	local text = "## Approval required\n\n**Action:** " .. action
	if description ~= "" then
		local fence = markdown_fence(description)
		text = text .. "\n\n" .. fence .. "\n" .. description .. "\n" .. fence
	end
	return text
end

return approval
