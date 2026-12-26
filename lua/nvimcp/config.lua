local M = {}

local defaults = {
	autostart = true,
	start_if = nil,
	socket_dir = nil,
	write_sessions = true,
	fallback_recent = false, -- allow agents opened anywhere to reach THIS session when no cwd/ancestor matches (see README)
	rate_limit = { calls = 60, window = 5 },
	max_output_lines = 500,
	allow_edit = true,
	disable = {},
	exclude = { ".env" },
	terminals = {
		enabled = false,
		approve = true,
	},
}

-- Initialize with defaults so commands/tools work even before setup() runs
-- (e.g. :NvimcpStatus launched before lazy runs config).
M.options = vim.deepcopy(defaults)

local function warn(msg)
	vim.notify("nvimcp: " .. msg, vim.log.levels.WARN)
end

local function is_array(t)
	local count = 0
	for k in pairs(t) do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			return false
		end
		count = count + 1
	end
	for i = 1, count do
		if t[i] == nil then
			return false
		end
	end
	return true
end

function M.setup(opts)
	opts = opts or {}
	M.options = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts)

	-- Built-in ".env" is always excluded; valid user entries are appended in
	-- order and deduped. Compute explicitly so the list is additive regardless
	-- of vim.tbl_deep_extend list-merge behavior.
	local exclude = { ".env" }
	local seen = { [".env"] = true }
	local raw = opts.exclude
	if type(raw) == "string" then
		raw = { raw }
	end
	if raw ~= nil then
		if type(raw) ~= "table" or not is_array(raw) then
			warn("exclude must be an array of strings; keeping default { '.env' }")
		else
			for _, entry in ipairs(raw) do
				if type(entry) ~= "string" then
					warn("ignoring non-string exclude entry")
				else
					local trimmed = vim.trim(entry)
					if trimmed == "" then
						warn("ignoring empty/whitespace exclude entry")
					elseif not seen[trimmed] then
						seen[trimmed] = true
						exclude[#exclude + 1] = trimmed
					end
				end
			end
		end
	end
	M.options.exclude = exclude
	return M.options
end

-- Effective exclusion patterns for tool handlers. Re-merges the immutable
-- built-in baseline so direct option edits can add patterns but never remove
-- the default .env boundary.
function M.exclude_patterns()
	local out, seen = {}, {}
	local function add(value)
		if type(value) ~= "string" then
			return
		end
		local trimmed = vim.trim(value)
		if trimmed == "" or seen[trimmed] then
			return
		end
		seen[trimmed] = true
		out[#out + 1] = trimmed
	end
	add(".env")
	local list = M.options and M.options.exclude
	if type(list) == "string" then
		list = { list }
	end
	if type(list) == "table" then
		for _, entry in ipairs(list) do
			add(entry)
		end
	end
	return out
end

function M.get(key)
	return M.options[key]
end

return M
