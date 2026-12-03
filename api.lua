-- Existing Telegram request and lifecycle budgets are retained.
local bcn = require "bcn"
local http = require "bcn.http"
local attachments = require "bcn.attachments"
local errors = require "errors"
local values = require "values"

local api = {}

local API_BASE_URL <const> = "https://api.telegram.org"
local POLL_TIMEOUT_SECONDS <const> = 50
local POLL_HTTP_TIMEOUT_SECONDS <const> = 60
local FILE_HTTP_TIMEOUT_SECONDS <const> = 60
local CONNECT_TIMEOUT_MS <const> = 10000
local FILE_READ_TIMEOUT_MS <const> = 60000
local MAX_ERROR_DESCRIPTION <const> = 256
local ALLOWED_UPDATES = { "message", "edited_message", "callback_query" }
local JSON_HEADERS = { ["content-type"] = "application/json" }

-- api_error is TelegramApiError.
function api.api_error(method, http_status, error_code, description, retry_after, malformed)
	local code = error_code ~= nil and error_code or http_status
	return errors.new("TelegramApiError", string.format("Telegram %s failed (%s): %s", method, code, description), {
		method = method,
		http_status = http_status,
		error_code = error_code,
		retry_after = retry_after,
		malformed = malformed == true,
	})
end

-- transport_error is TelegramTransportError.
function api.transport_error(method, error_type, detail)
	local reason = detail ~= "" and error_type .. ": " .. detail or error_type
	return errors.new("TelegramTransportError", string.format("Telegram %s transport failed: %s", method, reason), {
		method = method,
		error_type = error_type,
	})
end

local function invalid(method, description)
	error(api.api_error(method, 200, nil, description, nil, true), 0)
end

-- transport_type maps structured .io error codes to Telegram transport error classes.
local function transport_type(err)
	if errors.io_code(err) == "timeout" then
		return "TimeoutError"
	end
	return "ClientError"
end

local function trim_leading_slashes(path)
	local i, n = 1, #path
	while i <= n and path:byte(i) == 47 do
		i = i + 1
	end
	return i == 1 and path or path:sub(i)
end

local function json_value(value)
	return type(value) == "table" or (value ~= nil and value ~= bcn.json.null)
end

local Api = {}
Api.__index = Api

function api.new(token)
	return setmetatable({
		token = token,
		bot_url = API_BASE_URL .. "/bot" .. token .. "/",
		file_url = API_BASE_URL .. "/file/bot" .. token .. "/",
	}, Api)
end

function Api:redact(text)
	return values.prefix(bcn.text.replace(text, self.token, "<redacted>"), MAX_ERROR_DESCRIPTION)
end

function Api:get_me(timeout)
	local result = self:request("getMe", {}, timeout)
	if not values.map(result) then
		invalid("getMe", "provider result is not an object")
	end
	return result
end

function Api:get_updates(offset)
	local payload = {
		limit = 100,
		timeout = POLL_TIMEOUT_SECONDS,
		allowed_updates = ALLOWED_UPDATES,
	}
	if offset ~= nil then
		payload.offset = offset
	end
	local result = self:request("getUpdates", payload, POLL_HTTP_TIMEOUT_SECONDS)
	local valid = values.list(result)
	if valid then
		for _, update in ipairs(result) do
			if not values.map(update) then
				valid = false
			end
		end
	end
	if not valid then
		invalid("getUpdates", "provider result is not an array of updates")
	end
	return result
end

function Api:send_chat_action(chat_id, action, message_thread_id, timeout)
	if type(chat_id) == "string" then
		if chat_id == "" then
			errors.raise("ValueError", "Telegram chat_id text must be non-empty")
		end
	elseif not values.int(chat_id) or chat_id == 0 then
		errors.raise("ValueError", "Telegram chat_id must be a non-zero integer")
	end
	if not values.str(action) or action == "" then
		errors.raise("ValueError", "Telegram chat action must be non-empty")
	end
	local payload = { chat_id = chat_id, action = action }
	if message_thread_id ~= nil then
		if not values.int(message_thread_id) or message_thread_id <= 0 then
			errors.raise("ValueError", "Telegram message_thread_id must be positive")
		end
		payload.message_thread_id = message_thread_id
	end
	if self:request("sendChatAction", payload, timeout) ~= true then
		invalid("sendChatAction", "provider result is not true")
	end
end

function Api:get_file(file_id)
	if not values.str(file_id) or file_id == "" then
		errors.raise("ValueError", "Telegram file_id must be non-empty")
	end
	local result = self:request("getFile", { file_id = file_id }, FILE_HTTP_TIMEOUT_SECONDS)
	if not values.map(result) then
		invalid("getFile", "provider result is not an object")
	end
	return result
end

function Api:send_rich_message(payload, timeout)
	local result = self:request("sendRichMessage", payload, timeout)
	if not values.map(result) then
		invalid("sendRichMessage", "provider result is not a message object")
	end
	return result
end

function Api:edit_message_text(payload, timeout)
	local result = self:request("editMessageText", payload, timeout)
	if not values.map(result) then
		invalid("editMessageText", "provider result is not a message object")
	end
	return result
end

-- send_document uploads the workspace file at path as the document form part, refused
-- when it is no longer the file inspect stamped.
function Api:send_document(payload, path, stamp, filename, media_type, timeout)
	if not values.str(filename) or filename == "" then
		errors.raise("ValueError", "Telegram document filename must be non-empty")
	end
	if filename:find("[\r\n]") then
		errors.raise("ValueError", "Telegram document filename must not contain line breaks")
	end
	if not values.str(media_type) or media_type == "" then
		errors.raise("ValueError", "Telegram document media type must be non-empty")
	end
	if media_type:find("[\r\n]") then
		errors.raise("ValueError", "Telegram document media type must not contain line breaks")
	end
	local fields = {}
	for name, value in pairs(payload) do
		if not values.str(name) or name == "" then
			errors.raise("ValueError", "Telegram multipart field name must be non-empty")
		end
		if type(value) == "table" then
			fields[name] = bcn.json.encode(value)
		elseif type(value) == "boolean" then
			fields[name] = value and "true" or "false"
		elseif type(value) == "string" or type(value) == "number" then
			fields[name] = tostring(value)
		else
			errors.raise("TypeError", "Telegram multipart field has unsupported value: " .. name)
		end
	end
	if timeout <= 0 then
		errors.raise("TimeoutError", "Telegram sendDocument deadline expired")
	end
	local timeout_ms = math.ceil(timeout * 1000)
	local ok, response = pcall(attachments.upload, {
		path = path,
		url = self.bot_url .. "sendDocument",
		method = "POST",
		field = "document",
		fields = fields,
		name = filename,
		content_type = media_type,
		stamp = stamp,
		timeout_ms = timeout_ms,
		connect_timeout_ms = math.min(timeout_ms, CONNECT_TIMEOUT_MS),
	})
	if not ok then
		local code = errors.io_code(response)
		local detail = errors.message(response)
		if code == "changed" then
			errors.raise("ValueError", "Telegram attachment changed after preflight: " .. filename)
		end
		if code == "timeout" or code == "transport" or code == "grant_denied" then
			error(api.transport_error("sendDocument", transport_type(response), self:redact(detail)), 0)
		end
		errors.raise("OSError", self:redact(detail))
	end
	local result = self:response("sendDocument", response.status, response.body)
	if not values.map(result) then
		invalid("sendDocument", "provider result is not a message object")
	end
	return result
end

function Api:answer_callback_query(callback_query_id, text, show_alert, timeout)
	if not values.str(callback_query_id) or callback_query_id == "" then
		errors.raise("ValueError", "Telegram callback_query_id must be non-empty")
	end
	local payload = { callback_query_id = callback_query_id, show_alert = show_alert == true }
	if text ~= nil then
		if not values.str(text) or text == "" then
			errors.raise("ValueError", "Telegram callback answer text must be non-empty")
		end
		payload.text = text
	end
	if self:request("answerCallbackQuery", payload, timeout) ~= true then
		invalid("answerCallbackQuery", "provider result is not true")
	end
end

-- download_file saves the file at file_path where opts {attachment_id, name, media_type}
-- puts it, as bcn.attachments.download does.
function Api:download_file(file_path, opts)
	if not values.str(file_path) or file_path == "" then
		errors.raise("ValueError", "Telegram file_path must be non-empty")
	end
	local ok, result = pcall(attachments.download, {
		url = self.file_url .. trim_leading_slashes(file_path),
		attachment_id = opts.attachment_id,
		name = opts.name,
		media_type = opts.media_type,
		connect_timeout_ms = CONNECT_TIMEOUT_MS,
		read_timeout_ms = FILE_READ_TIMEOUT_MS,
	})
	if not ok then
		if errors.io_code(result) == "http_status" and values.int(result.status) then
			error(api.api_error("downloadFile", result.status, nil, "provider rejected file download"), 0)
		end
		local detail = errors.message(result)
		error(api.transport_error("downloadFile", transport_type(result), self:redact(detail)), 0)
	end
	return result
end

function Api:request(method, payload, timeout)
	if timeout <= 0 then
		errors.raise("TimeoutError", "Telegram " .. method .. " deadline expired")
	end
	local timeout_ms = math.ceil(timeout * 1000)
	local ok, response = pcall(http.request, {
		method = "POST",
		url = self.bot_url .. method,
		headers = JSON_HEADERS,
		body = bcn.json.encode(payload),
		timeout_ms = timeout_ms,
		connect_timeout_ms = math.min(timeout_ms, CONNECT_TIMEOUT_MS),
	})
	if not ok then
		local detail = errors.message(response)
		error(api.transport_error(method, transport_type(response), self:redact(detail)), 0)
	end
	return self:response(method, response.status, response.body)
end

-- response reads a Bot API answer: its result, or the error it reports.
function Api:response(method, http_status, raw)
	local decoded, body = pcall(bcn.json.decode, raw)
	if not decoded then
		error(api.api_error(method, http_status, nil, "provider returned invalid JSON", nil, true), 0)
	end
	if not values.map(body) then
		error(api.api_error(method, http_status, nil, "provider response is not an object", nil, true), 0)
	end
	if body.ok == true and http_status >= 200 and http_status < 300 then
		if not json_value(body.result) then
			return nil
		end
		return body.result
	end
	local error_code = body.error_code
	if not values.int(error_code) then
		error_code = nil
	end
	local description = body.description
	if not values.str(description) or description == "" then
		description = "provider rejected request"
	end
	description = self:redact(description)
	local retry_after
	if values.map(body.parameters) then
		local candidate = body.parameters.retry_after
		if values.int(candidate) and candidate >= 0 then
			retry_after = candidate
		end
	end
	error(api.api_error(method, http_status, error_code, description, retry_after), 0)
end

return api
