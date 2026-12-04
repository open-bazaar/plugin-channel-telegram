local bcn = require "bcn"
local errors = require "errors"
local values = require "values"

local identity = {}

local PROVIDER_PREFIX <const> = "telegram"

-- A Telegram conversation, addressed the way Telegram itself addresses it.
--
-- chat_id is the numeric id of a chat this bot has seen, or an @username for a peer
-- it has not: Bot API accepts either as chat_id, and a username is the only address
-- available before the first message arrives.
local Identity = {}
Identity.__index = Identity

function identity.new(bot_id, chat_id, topic_id)
	if bot_id <= 0 then
		errors.raise("ValueError", "Telegram bot_id must be positive")
	end
	if type(chat_id) == "string" then
		if not values.starts(chat_id, "@") or values.length(chat_id) < 2 then
			errors.raise("ValueError", "Telegram chat_id text must be an @username")
		end
	elseif chat_id == 0 then
		errors.raise("ValueError", "Telegram chat_id must be non-zero")
	end
	if topic_id < 0 then
		errors.raise("ValueError", "Telegram topic_id must be non-negative")
	end
	return setmetatable({ bot_id = bot_id, chat_id = chat_id, topic_id = topic_id }, Identity)
end

-- replace is dataclasses.replace with another chat_id.
function Identity:with_chat(chat_id)
	return identity.new(self.bot_id, chat_id, self.topic_id)
end

function Identity:provider_thread_id()
	return string.format("%s:%s:%s:%s", PROVIDER_PREFIX, self.bot_id, self.chat_id, self.topic_id)
end

function Identity:thread_identity()
	return string.format("telegram:bot:%s:chat:%s:topic:%s", self.bot_id, self.chat_id, self.topic_id)
end

function Identity:channel_session_id()
	return bcn.uuid.v5(bcn.uuid.url, self:thread_identity())
end

function Identity:session_id()
	return bcn.uuid.v5(bcn.uuid.url, "bcn:" .. self:thread_identity())
end

function Identity:message_id(provider_message_id)
	if provider_message_id < 0 then
		errors.raise("ValueError", "Telegram message_id must be non-negative")
	end
	return bcn.uuid.v5(bcn.uuid.url,
		string.format("telegram:bot:%s:chat:%s:message:%s", self.bot_id, self.chat_id, provider_message_id))
end

function identity.parse_provider_thread_id(value)
	if not values.str(value) or value == "" then
		errors.raise("ValueError", "Telegram provider_thread_id must be non-empty")
	end
	local c1 = value:find(":", 1, true)
	local c2 = c1 and value:find(":", c1 + 1, true)
	local c3 = c2 and value:find(":", c2 + 1, true)
	if not c3 or value:find(":", c3 + 1, true) or c1 ~= #PROVIDER_PREFIX + 1 or not values.starts(value, PROVIDER_PREFIX) then
		errors.raise("ValueError", "Telegram provider_thread_id has invalid format")
	end
	local bot_part = value:sub(c1 + 1, c2 - 1)
	local chat_part = value:sub(c2 + 1, c3 - 1)
	local topic_part = value:sub(c3 + 1)
	local bot_id, topic_id = values.integer(bot_part), values.integer(topic_part)
	if bot_id == nil or topic_id == nil then
		errors.raise("ValueError", "Telegram provider_thread_id contains invalid integers")
	end
	local chat_id = values.integer(chat_part)
	if chat_id == nil then
		chat_id = chat_part
	end
	return identity.new(bot_id, chat_id, topic_id)
end

-- conversation_key derives a shared cross-bot key for a group/topic conversation
-- offline, returning nil for non-group targets or @username addresses.
function identity.conversation_key(target)
	if type(target) ~= "table" or target.kind ~= "group" then
		return nil
	end
	local address = identity.parse_provider_thread_id(target.thread_id)
	if type(address.chat_id) == "string" then
		return nil
	end
	return string.format("[%d, %d]", address.chat_id, address.topic_id)
end

return identity
