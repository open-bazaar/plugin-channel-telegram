local bcn = require "bcn"
local values = require "values"

local markdown = {}

local MAX_RICH_BLOCKS <const> = 500
local MAX_RICH_DEPTH <const> = 16

local TEXT_WRAPPERS = {
	bold = { "**", "**" },
	italic = { "*", "*" },
	underline = { "<u>", "</u>" },
	strikethrough = { "~~", "~~" },
	spoiler = { "||", "||" },
	subscript = { "<sub>", "</sub>" },
	superscript = { "<sup>", "</sup>" },
	marked = { "==", "==" },
}

local function join2(a, b, sep)
	if a == "" then
		return b
	end
	if b == "" then
		return a
	end
	return a .. sep .. b
end

local function join3(a, b, c, sep)
	if a == "" then
		return join2(b, c, sep)
	end
	if b == "" then
		return join2(a, c, sep)
	end
	if c == "" then
		return a .. sep .. b
	end
	return a .. sep .. b .. sep .. c
end

local function longest_run(text, character)
	local target = character:byte(1)
	local longest, current = 0, 0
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

local function trim_leading_at(username)
	local i, n = 1, #username
	while i <= n and username:byte(i) == 64 do
		i = i + 1
	end
	return i == 1 and username or username:sub(i)
end

local function quote(text)
	if text == "" then
		return ""
	end
	local lines = bcn.text.splitlines(text)
	for i = 1, #lines do
		local line = lines[i]
		lines[i] = line ~= "" and "> " .. line or ">"
	end
	return table.concat(lines, "\n")
end

local function str(v)
	return values.str(v) and v or nil
end

local Renderer = {}
Renderer.__index = Renderer

function markdown.renderer(bot_id, bot_username)
	return setmetatable({
		bot_id = bot_id,
		bot_username = bot_username:lower(),
		remaining_blocks = MAX_RICH_BLOCKS,
		mentions_agent = false,
	}, Renderer)
end

-- render is a rich message as Markdown: {body, mentions_agent}.
function Renderer:render(rich_message)
	self.remaining_blocks = MAX_RICH_BLOCKS
	self.mentions_agent = false
	local blocks = rich_message.blocks
	local body = values.list(blocks) and self:render_blocks(blocks, 0) or ""
	return { body = body, mentions_agent = self.mentions_agent }
end

function Renderer:render_blocks(blocks, depth)
	if depth > MAX_RICH_DEPTH or not values.list(blocks) then
		return ""
	end
	local rendered = {}
	for _, block in ipairs(blocks) do
		if self.remaining_blocks <= 0 then
			break
		end
		if values.map(block) then
			self.remaining_blocks = self.remaining_blocks - 1
			local part = bcn.text.trim(self:render_block(block, depth + 1))
			if part ~= "" then
				rendered[#rendered + 1] = part
			end
		end
	end
	return table.concat(rendered, "\n\n")
end

local MEDIA = { animation = true, audio = true, photo = true, video = true, voice_note = true }

function Renderer:render_block(block, depth)
	if depth > MAX_RICH_DEPTH then
		return ""
	end
	local block_type = block.type
	if block_type == "paragraph" then
		return self:render_text(block.text, depth)
	end
	if block_type == "heading" then
		local level = values.int(block.size) and block.size or 1
		level = math.min(6, math.max(1, level))
		local text = self:render_text(block.text, depth)
		return text ~= "" and string.rep("#", level) .. " " .. text or ""
	end
	if block_type == "pre" then
		local text = self:plain_text(block.text, depth)
		if text == "" then
			return ""
		end
		local language = str(block.language) or ""
		local fence = string.rep("`", math.max(3, longest_run(text, "`") + 1))
		return fence .. language .. "\n" .. text .. "\n" .. fence
	end
	if block_type == "footer" then
		local text = self:render_text(block.text, depth)
		return text ~= "" and "_" .. text .. "_" or ""
	end
	if block_type == "divider" then
		return "---"
	end
	if block_type == "mathematical_expression" then
		local expression = str(block.expression)
		return expression and expression ~= "" and "$$\n" .. expression .. "\n$$" or ""
	end
	if block_type == "anchor" then
		local name = str(block.name)
		return name and name ~= "" and '<a name="' .. name .. '"></a>' or ""
	end
	if block_type == "list" then
		return self:render_list(block, depth)
	end
	if block_type == "blockquote" then
		local content = self:render_blocks(block.blocks, depth)
		local credit = self:render_text(block.credit, depth)
		if credit ~= "" then
			content = content ~= "" and content .. "\n— " .. credit or "— " .. credit
		end
		return quote(content)
	end
	if block_type == "pullquote" then
		local text = self:render_text(block.text, depth)
		local credit = self:render_text(block.credit, depth)
		if credit ~= "" then
			text = text ~= "" and text .. "\n— " .. credit or "— " .. credit
		end
		return quote(text)
	end
	if block_type == "collage" or block_type == "slideshow" then
		local content = self:render_blocks(block.blocks, depth)
		local caption = self:render_caption(block.caption, depth)
		return join2(content, caption, "\n\n")
	end
	if block_type == "table" then
		return self:render_table(block, depth)
	end
	if block_type == "details" then
		local summary = self:render_text(block.summary, depth)
		local content = self:render_blocks(block.blocks, depth)
		if summary == "" and content == "" then
			return ""
		end
		return "<details>\n<summary>" .. summary .. "</summary>\n\n" .. content .. "\n\n</details>"
	end
	if block_type == "map" then
		return self:render_map(block, depth)
	end
	if MEDIA[block_type] then
		return self:render_caption(block.caption, depth)
	end

	local text = self:render_text(block.text, depth)
	local nested = self:render_blocks(block.blocks, depth)
	local caption = self:render_caption(block.caption, depth)
	return join3(text, nested, caption, "\n\n")
end

-- render_list renders a list, indenting whatever each item holds under its label.
function Renderer:render_list(block, depth)
	local items = block.items
	if not values.list(items) then
		return ""
	end
	local lines = {}
	for _, item in ipairs(items) do
		if self.remaining_blocks <= 0 then
			break
		end
		if values.map(item) then
			self.remaining_blocks = self.remaining_blocks - 1
			local label = str(item.label)
			if not label or label == "" then
				label = "-"
			end
			if item.has_checkbox == true then
				label = label .. " [" .. (item.is_checked == true and "x" or " ") .. "]"
			end
			local content = self:render_blocks(item.blocks, depth)
			if content == "" then
				lines[#lines + 1] = label
			else
				local content_lines = bcn.text.splitlines(content)
				lines[#lines + 1] = label .. " " .. content_lines[1]
				for i = 2, #content_lines do
					lines[#lines + 1] = "  " .. content_lines[i]
				end
			end
		end
	end
	return table.concat(lines, "\n")
end

-- render_map renders a map as the coordinates it points at, with its caption.
function Renderer:render_map(block, depth)
	local location = block.location
	local map_text = ""
	if values.map(location) then
		local latitude, longitude = location.latitude, location.longitude
		if values.number(latitude) and values.number(longitude) then
			map_text = "[Map: " .. tostring(latitude) .. ", " .. tostring(longitude) .. "]"
		end
	end
	local caption = self:render_caption(block.caption, depth)
	return join2(map_text, caption, "\n\n")
end

function Renderer:render_table(block, depth)
	local cells = block.cells
	if not values.list(cells) then
		return ""
	end
	local rows = {}
	for _, row in ipairs(cells) do
		if self.remaining_blocks <= 0 then
			break
		end
		if values.list(row) then
			self.remaining_blocks = self.remaining_blocks - 1
			local rendered_row = {}
			for _, cell in ipairs(row) do
				if not values.map(cell) then
					rendered_row[#rendered_row + 1] = ""
				else
					rendered_row[#rendered_row + 1] = bcn.text.replace(self:render_text(cell.text, depth), "|", "\\|")
				end
			end
			if #rendered_row > 0 then
				rows[#rows + 1] = rendered_row
			end
		end
	end
	if #rows == 0 then
		return self:render_text(block.caption, depth)
	end
	local width = 0
	for _, row in ipairs(rows) do
		width = math.max(width, #row)
	end
	for _, row in ipairs(rows) do
		for i = #row + 1, width do
			row[i] = ""
		end
	end
	local separator = table.create(width, 0)
	for i = 1, width do
		separator[i] = "---"
	end
	local lines = table.create(#rows + 1, 0)
	lines[1] = "| " .. table.concat(rows[1], " | ") .. " |"
	lines[2] = "| " .. table.concat(separator, " | ") .. " |"
	for i = 2, #rows do
		lines[i + 1] = "| " .. table.concat(rows[i], " | ") .. " |"
	end
	local caption = self:render_text(block.caption, depth)
	local rendered = table.concat(lines, "\n")
	return caption ~= "" and caption .. "\n\n" .. rendered or rendered
end

function Renderer:render_caption(value, depth)
	if not values.map(value) then
		return ""
	end
	local text = self:render_text(value.text, depth)
	local credit = self:render_text(value.credit, depth)
	if text ~= "" and credit ~= "" then
		return text .. "\n— " .. credit
	end
	return text ~= "" and text or credit
end

-- render_mention renders a mention, noting when it is this bot being addressed.
function Renderer:render_mention(value, text, text_type)
	if text_type == "mention" then
		local username = str(value.username)
		local bare = username and trim_leading_at(username) or nil
		if bare and bare:lower() == self.bot_username then
			self.mentions_agent = true
		end
		if text ~= "" then
			return text
		end
		return username and username ~= "" and "@" .. bare or ""
	end
	if text_type == "text_mention" then
		local user = value.user
		if values.map(user) and user.id == self.bot_id then
			self.mentions_agent = true
		end
		local user_id = values.map(user) and user.id or nil
		if text ~= "" and values.int(user_id) then
			return "[" .. text .. "](tg://user?id=" .. user_id .. ")"
		end
		return text
	end
	local command = str(value.bot_command)
	if command then
		local _, separator, target = values.rpartition(command, "@")
		if separator ~= "" and target:lower() == self.bot_username then
			self.mentions_agent = true
		end
	end
	if text ~= "" then
		return text
	end
	return command or ""
end

function Renderer:render_text(value, depth)
	if depth > MAX_RICH_DEPTH then
		return ""
	end
	if values.str(value) then
		return value
	end
	if values.list(value) then
		local count = math.min(#value, 500)
		local parts = table.create(count, 0)
		for i = 1, count do
			parts[i] = self:render_text(value[i], depth + 1)
		end
		return table.concat(parts)
	end
	if not values.map(value) then
		return ""
	end
	local text_type = value.type
	if text_type == "custom_emoji" then
		return str(value.alternative_text) or ""
	end
	if text_type == "mathematical_expression" then
		local expression = str(value.expression)
		return expression and expression ~= "" and "$" .. expression .. "$" or ""
	end
	if text_type == "anchor" then
		local name = str(value.name)
		return name and name ~= "" and '<a name="' .. name .. '"></a>' or ""
	end

	local text = self:render_text(value.text, depth + 1)
	if text_type == "mention" or text_type == "text_mention" or text_type == "bot_command" then
		return self:render_mention(value, text, text_type)
	end
	local wrapper = values.str(text_type) and TEXT_WRAPPERS[text_type] or nil
	if wrapper then
		return text ~= "" and wrapper[1] .. text .. wrapper[2] or ""
	end
	if text_type == "code" then
		if text == "" then
			return ""
		end
		local fence = string.rep("`", math.max(1, longest_run(text, "`") + 1))
		return fence .. text .. fence
	end
	if text_type == "url" then
		local url = str(value.url)
		return text ~= "" and url and url ~= "" and "[" .. text .. "](" .. url .. ")" or text
	end
	if text_type == "email_address" then
		local email = str(value.email_address)
		return text ~= "" and email and email ~= "" and "[" .. text .. "](mailto:" .. email .. ")" or text
	end
	if text_type == "phone_number" then
		local phone = str(value.phone_number)
		return text ~= "" and phone and phone ~= "" and "[" .. text .. "](tel:" .. phone .. ")" or text
	end
	if text_type == "anchor_link" then
		local anchor = str(value.anchor_name)
		return text ~= "" and anchor and "[" .. text .. "](#" .. anchor .. ")" or text
	end
	if text_type == "reference" then
		return text
	end
	if text_type == "reference_link" then
		local reference = str(value.reference_name)
		return text ~= "" and reference and "[" .. text .. "](#" .. reference .. ")" or text
	end
	return text
end

function Renderer:plain_text(value, depth)
	if depth > MAX_RICH_DEPTH then
		return ""
	end
	if values.str(value) then
		return value
	end
	if values.list(value) then
		local count = math.min(#value, 500)
		local parts = table.create(count, 0)
		for i = 1, count do
			parts[i] = self:plain_text(value[i], depth + 1)
		end
		return table.concat(parts)
	end
	if not values.map(value) then
		return ""
	end
	local text_type = value.type
	if text_type == "custom_emoji" then
		return str(value.alternative_text) or ""
	end
	if text_type == "mathematical_expression" then
		return str(value.expression) or ""
	end
	return self:plain_text(value.text, depth + 1)
end

return markdown
