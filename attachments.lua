local bcn = require "bcn"
local files = require "bcn.attachments"
local errors = require "errors"
local values = require "values"

local attachments = {}

local MAX_UPLOAD_BYTES <const> = 50 * 1024 * 1024
local MAX_RICH_BLOCKS <const> = 500
local MAX_RICH_DEPTH <const> = 16
local RICH_MEDIA = {
	video = { "mp4", "video/mp4" },
	animation = { "mp4", "video/mp4" },
	audio = { "mp3", "audio/mpeg" },
	voice_note = { "ogg", "audio/ogg" },
}

local function source(file_id, kind, name, media_type, file_unique_id)
	if not file_id or file_id == "" or not kind or kind == "" or not name or name == "" then
		errors.raise("ValueError", "Telegram attachment source requires file_id, kind, and name")
	end
	return { file_id = file_id, kind = kind, name = name, media_type = media_type, file_unique_id = file_unique_id }
end

local function largest_photo(value)
	if not values.list(value) then
		return nil
	end
	local best, best_size, best_area
	for _, item in ipairs(value) do
		if values.map(item) then
			local file_size = item.file_size
			local size = values.int(file_size) and file_size >= 0 and file_size or -1
			local width, height = item.width, item.height
			local area = values.int(width) and values.int(height) and width >= 0 and height >= 0 and width * height or -1
			-- max keeps the first of equal scores
			if best == nil or size > best_size or (size == best_size and area > best_area) then
				best, best_size, best_area = item, size, area
			end
		end
	end
	return best
end

local function source_from_file(value, kind, fallback_name, default_media_type)
	local file_id = value.file_id
	if not values.str(file_id) or file_id == "" then
		return nil
	end
	local file_unique_id = value.file_unique_id
	if not values.str(file_unique_id) or file_unique_id == "" then
		file_unique_id = nil
	end
	local file_name = value.file_name
	local name = values.str(file_name) and file_name ~= "" and file_name or fallback_name
	local media_type = value.mime_type
	if not values.str(media_type) or media_type == "" then
		media_type = default_media_type
	end
	return source(file_id, kind, name, media_type, file_unique_id)
end

-- media_source reads whatever file a rich block carries, if it carries one.
local function media_source(block, message_label)
	local block_type = block.type
	if block_type == "photo" then
		local selected = largest_photo(block.photo)
		if selected == nil then
			return nil
		end
		return source_from_file(selected, "photo", "photo-" .. message_label .. ".jpg", "image/jpeg")
	end
	local media = values.str(block_type) and RICH_MEDIA[block_type] or nil
	if media == nil then
		return nil
	end
	local value = block[block_type]
	if not values.map(value) then
		return nil
	end
	return source_from_file(value, block_type, block_type .. "-" .. message_label .. "." .. media[1], media[2])
end

-- nested_blocks gathers the blocks nested under this one, spending the budget on its
-- items.
local function nested_blocks(block, remaining)
	local has_blocks = values.list(block.blocks)
	local items = block.items
	local has_items = values.list(items)
	if not has_blocks and not has_items then
		return nil
	end
	if not has_items then
		return block.blocks
	end
	local nested = {}
	if has_blocks then
		for _, b in ipairs(block.blocks) do
			nested[#nested + 1] = b
		end
	end
	for _, item in ipairs(items) do
		if remaining[1] <= 0 then
			break
		end
		if values.map(item) then
			remaining[1] = remaining[1] - 1
			if values.list(item.blocks) then
				for _, b in ipairs(item.blocks) do
					nested[#nested + 1] = b
				end
			end
		end
	end
	return nested
end

local function collect_rich_media(blocks, sources, message_label, depth, remaining)
	if depth > MAX_RICH_DEPTH then
		return sources
	end
	for _, block in ipairs(blocks) do
		if remaining[1] <= 0 then
			return sources
		end
		if values.map(block) then
			remaining[1] = remaining[1] - 1
			local found = media_source(block, message_label)
			if found ~= nil then
				if sources == nil then
					sources = { found }
				else
					sources[#sources + 1] = found
				end
			end
			local nested = nested_blocks(block, remaining)
			if nested ~= nil and #nested > 0 then
				sources = collect_rich_media(nested, sources, message_label, depth + 1, remaining)
			end
		end
	end
	return sources
end

local FILES = {
	{ "video", "video", "mp4", "video/mp4" },
	{ "animation", "animation", "mp4", "video/mp4" },
	{ "audio", "audio", "mp3", "audio/mpeg" },
	{ "voice", "voice", "ogg", "audio/ogg" },
	{ "video_note", "video_note", "mp4", "video/mp4" },
	{ "document", "document", "bin", nil },
}

local function message_label_for(message, cached)
	if cached ~= nil then
		return cached
	end
	local message_id = message.message_id
	return values.int(message_id) and tostring(message_id) or "message"
end

function attachments.sources(message)
	local sources
	local message_label

	local selected_photo = largest_photo(message.photo)
	if selected_photo ~= nil then
		message_label = message_label_for(message, message_label)
		local found = source_from_file(selected_photo, "photo", "photo-" .. message_label .. ".jpg", "image/jpeg")
		if found ~= nil then
			sources = { found }
		end
	end

	local animation = message.animation
	for _, file in ipairs(FILES) do
		local field_name = file[1]
		local value = message[field_name]
		if values.map(value) then
			local skip = false
			if field_name == "document" and values.map(animation) then
				local animation_file_id = animation.file_id
				skip = values.str(animation_file_id) and animation_file_id == value.file_id
			end
			if not skip then
				message_label = message_label_for(message, message_label)
				local kind = file[2]
				local found = source_from_file(value, kind, kind .. "-" .. message_label .. "." .. file[3], file[4])
				if found ~= nil then
					if sources == nil then
						sources = { found }
					else
						sources[#sources + 1] = found
					end
				end
			end
		end
	end

	local rich_message = message.rich_message
	if values.map(rich_message) and values.list(rich_message.blocks) then
		message_label = message_label_for(message, message_label)
		sources = collect_rich_media(rich_message.blocks, sources, message_label, 0, { MAX_RICH_BLOCKS })
	end
	return sources or values.EMPTY
end

-- inbound is each source as an inbound attachment; the agent fetches it once the
-- conversation is let in, by its file_id.
function attachments.inbound(sources)
	if #sources == 0 then
		return values.EMPTY
	end
	local out = table.create(#sources, 0)
	for i, s in ipairs(sources) do
		out[i] = { name = s.name, kind = s.kind, state = "ready", media_type = s.media_type, ref = s.file_id }
	end
	return out
end

-- materialize is materialize_attachments for one source the agent asked for: getFile,
-- then the file saved into the workspace; nil and the error otherwise.
function attachments.materialize(api, file_id, opts)
	local ok, result = pcall(function()
		local provider_file = api:get_file(file_id)
		local file_path = provider_file.file_path
		if not values.str(file_path) or file_path == "" then
			errors.raise("ValueError", "Telegram getFile omitted file_path")
		end
		return api:download_file(file_path, opts)
	end)
	if not ok then
		return nil, "telegram_attachment_failed:" .. errors.class(result)
	end
	return result
end

-- open_outbound_file is _open_outbound_file's checks, as the host's inspect reports
-- them: {size_bytes, sha256, stamp}.
local function open_outbound_file(attachment)
	local ok, file = pcall(files.inspect, { path = attachment.path, max_bytes = MAX_UPLOAD_BYTES })
	if not ok then
		errors.raise("OSError", errors.message(file))
	end
	if not file.inside then
		errors.raise("ValueError", "Telegram attachment path leaves the workspace: " .. attachment.name)
	end
	if file.symlink then
		errors.raise("ValueError", "Telegram attachment path contains a symlink: " .. attachment.name)
	end
	if not file.regular then
		errors.raise("ValueError", "Telegram attachment is not a regular file: " .. attachment.name)
	end
	if file.too_large then
		errors.raise("ValueError", "Telegram attachment exceeds 50 MB: " .. attachment.name)
	end
	return file
end

function attachments.release_stamps(prepared)
	if prepared == nil then
		return
	end
	for i = 1, #prepared do
		local item = prepared[i]
		if item.stamp ~= nil then
			local stamp = item.stamp
			item.stamp = nil
			pcall(files.release, stamp)
		end
	end
end

local function prepare_outbound_inner(list, prepared)
	for _, attachment in ipairs(list) do
		if attachment.name:find("[\r\n]") then
			errors.raise("ValueError",
				"Telegram attachment filename contains a line break: " .. bcn.json.encode(attachment.name))
		end
		local media_type = attachment.media_type
		if not values.str(media_type) or media_type == "" then
			local guessed = bcn.mime.type(attachment.name)
			media_type = guessed ~= "" and guessed or "application/octet-stream"
		end
		if media_type:find("[\r\n]") then
			errors.raise("ValueError", "Telegram attachment media type contains a line break: " .. attachment.name)
		end
		local file = open_outbound_file(attachment)
		prepared[#prepared + 1] = {
			descriptor = attachment,
			media_type = media_type,
			size_bytes = file.size_bytes,
			stamp = file.stamp,
		}
		if attachment.size_bytes ~= nil and file.size_bytes ~= attachment.size_bytes then
			errors.raise("ValueError", "Telegram attachment size does not match its descriptor: " .. attachment.name)
		end
		if attachment.sha256 ~= nil and file.sha256 ~= attachment.sha256 then
			errors.raise("ValueError", "Telegram attachment digest does not match its descriptor: " .. attachment.name)
		end
	end
end

-- prepare_outbound checks each attachment before anything is sent.
function attachments.prepare_outbound(list)
	local prepared = table.create(#list, 0)
	local ok, err = pcall(prepare_outbound_inner, list, prepared)
	if not ok then
		attachments.release_stamps(prepared)
		error(err, 0)
	end
	return prepared
end

return attachments
