-- Telegram as an agent's channel.
local bcn = require "bcn"
local attachments = require "attachments"
local errors = require "errors"
local identity = require "identity"
local outbound = require "outbound"
local values = require "values"

local channel
-- send_id → the prepared parts of one send
local sends = {}

local function current()
	if channel == nil then
		errors.raise("RuntimeError", "Telegram bot identity is not initialized")
	end
	return channel
end

local function unwrap_guard(ok, ...)
	if not ok then
		error(errors.message((...)), 0)
	end
	return ...
end

-- guard raises what fn raised as its message, so the caller's log reads it.
local function guard(fn)
	return function(...)
		return unwrap_guard(pcall(fn, ...))
	end
end

local function prepare_send_call(request)
	return current():prepare_send(request)
end

local function release_send(send_id)
	local entry = sends[send_id]
	if entry == nil then
		return
	end
	sends[send_id] = nil
	attachments.release_stamps(entry.prepared)
end

local quit = bcn.quit
bcn.quit = function()
	local pending = sends
	sends = {}
	for _, entry in pairs(pending) do
		attachments.release_stamps(entry.prepared)
	end
	if channel ~= nil then
		channel:stop(5)
	end
	quit()
end

bcn.start {
	connect = guard(function(input, options)
		options = options or values.EMPTY
		-- token_env is read by the node, which hands the value over as token
		local token = options.token
		if token == nil or bcn.text.is_blank(token) then
			errors.raise("ValueError", "telegram credential is missing: configure token or token_env")
		end
		if channel == nil or not channel.running then
			channel = outbound.new(input, token)
			channel:start(60)
		end
		return channel:get_identity()
	end),
	identity = guard(function()
		return current():get_identity()
	end),
	conversation_key = guard(function(target)
		return identity.conversation_key(target)
	end),
	dm_address = guard(function(request)
		return current():dm_address(request)
	end),
	backfill_provider_thread_id = guard(function(provider_thread_id, kind, channel_identity)
		return current():backfill_provider_thread_id(provider_thread_id, kind, channel_identity)
	end),
	prepare_send = function(request)
		local ok, parts, prepared = pcall(prepare_send_call, request)
		if not ok then
			return nil, errors.detail(parts, "prepare", "not_sent")
		end
		local send_id = bcn.uuid.v7()
		sends[send_id] = { parts = parts, prepared = prepared }
		local out = table.create(#parts, 0)
		for i, part in ipairs(parts) do
			out[i] = { kind = part.message ~= nil and "message" or "upload", message = part.message, idempotent = part.idempotent == true }
		end
		return send_id, out
	end,
	send_part = function(send_id, index, attempt)
		local entry = sends[send_id]
		local part = entry and entry.parts[index]
		if part == nil then
			return nil, errors.channel("ChannelError", "Telegram send part is not prepared",
				{ phase = "send", delivery = "not_sent" }).detail
		end
		local ok, receipt = pcall(part.send, attempt)
		if not ok then
			local upload = part.message == nil
			return nil, errors.detail(receipt, upload and "upload" or "send", upload and "not_sent" or "unknown")
		end
		return receipt
	end,
	release = function(send_id)
		release_send(send_id)
	end,
	request_approval = guard(function(request, timeout_ms)
		return current():request_approval(request, timeout_ms)
	end),
	-- CHANNEL_TURN
	turn = guard(function(target, event)
		current():show_typing(event, target)
	end),
	-- CONTACT_REVIEWED
	reviewed = guard(function(event)
		current():forget_review(event)
	end),
	attachment = function(ref, opts)
		local client = channel and channel.api
		if client == nil then
			return nil, "Telegram API client is not initialized"
		end
		return attachments.materialize(client, ref, opts)
	end,
}
