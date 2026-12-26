local config = require("nvimcp.config")
local M = {}

M.registry = {}
M.loaded = false

function M.register(tool)
	assert(tool and tool.name and tool.handler and tool.inputSchema, "invalid tool spec")
	M.registry[tool.name] = tool
end

function M.load_builtins()
	if M.loaded then
		return
	end
	M.loaded = true
	local buffer = require("nvimcp.tools.buffer")
	buffer.register_readonly()
	if config.options.allow_edit then
		buffer.register_edit()
	end
	require("nvimcp.tools.lsp").register()
	if config.options.terminals.enabled then
		require("nvimcp.tools.term").register()
	end
end

function M.disabled(name)
	return vim.list_contains(config.options.disable or {}, name)
end

function M.list()
	M.load_builtins()
	local out = {}
	for _, tool in pairs(M.registry) do
		if not M.disabled(tool.name) then
			table.insert(out, {
				name = tool.name,
				description = tool.description,
				inputSchema = tool.inputSchema,
			})
		end
	end
	table.sort(out, function(a, b)
		return a.name < b.name
	end)
	return out
end

local function tokens_of(value)
	local out = {}
	for tok in tostring(value):lower():gmatch("[a-z0-9]+") do
		out[#out + 1] = tok
	end
	return out
end

local function same_token(a, b)
	if a == b then
		return true
	end
	local sa = a:gsub("s$", "")
	local sb = b:gsub("s$", "")
	return sa == sb and #sa >= 2
end

local function suggest_tool(name, names)
	local label = tostring(name):lower()
	local want = tokens_of(label)
	if #want == 0 then
		return nil
	end
	local best, best_score = nil, 0
	for _, candidate in ipairs(names) do
		local have = tokens_of(candidate)
		local score = 0
		for _, w in ipairs(want) do
			for _, h in ipairs(have) do
				if same_token(w, h) then
					score = score + 1
					break
				end
			end
		end
		if #label >= 4 and candidate:lower():find(label, 1, true) then
			score = score + 1
		end
		if score > best_score
			or (score > 0 and score == best_score and best ~= nil and candidate < best) then
			best, best_score = candidate, score
		end
	end
	if best_score > 0 then
		return best
	end
	return nil
end

function M.call(name, args)
	M.load_builtins()
	local tool = M.registry[name]
	if tool and M.disabled(name) then
		local raw = tostring(name):sub(1, 800)
		return nil, "tool disabled by nvimcp config: " .. vim.fn.strcharpart(raw, 0, 200)
	end
	if not tool then
		local names = {}
		for _, entry in ipairs(M.list()) do
			names[#names + 1] = entry.name
		end
		local raw = tostring(name):sub(1, 800)
		local label = vim.fn.strcharpart(raw, 0, 200)
		local msg = "unknown tool: " .. label
		local suggestion = suggest_tool(label, names)
		if suggestion then
			msg = msg .. "; did you mean " .. suggestion .. "?"
		end
		msg = msg .. "; available: " .. (#names > 0 and table.concat(names, ", ") or "(none)")
		return nil, msg
	end
	if args == nil then
		args = {}
	end
	if type(args) ~= "table" then
		return nil, "arguments must be an object"
	end
	local ok, res = pcall(tool.handler, args)
	if not ok then
		return nil, "tool error: " .. tostring(res)
	end
	return res, nil
end

return M
