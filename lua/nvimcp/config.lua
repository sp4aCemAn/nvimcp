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
	-- order. Compute explicitly rather than relying on deep-merge list semantics
	-- so repeated setup() calls do not accumulate entries.
	local exclude = { ".env" }
	local seen = { [".env"] = true }
	if opts.exclude ~= nil then
		if type(opts.exclude) ~= "table" or not is_array(opts.exclude) then
			warn("exclude must be an array of strings; keeping default { '.env' }")
		else
			for _, entry in ipairs(opts.exclude) do
				if type(entry) ~= "string" then
					warn("ignoring non-string exclude entry")
				elseif entry:match("^%s*$") then
					warn("ignoring empty/whitespace exclude entry")
				elseif not seen[entry] then
					seen[entry] = true
					exclude[#exclude + 1] = entry
				end
			end
		end
	end
	M.options.exclude = exclude
	return M.options
end

function M.get(key)
	return M.options[key]
end

return M
