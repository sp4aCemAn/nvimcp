local M = {}

local patterns = {
	-- Bare keys / tokens (Lua patterns: use + quantifier, not {n})
	"AKIA[0-9A-Z]+",                       -- AWS access key id
	"AIza[0-9A-Za-z%-_]+",                 -- Google API key
	"%f[%w]gh[pousr]_[%w_%-]+",            -- GitHub tokens (ghp_ gho_ ghu_ ghs_ ghr_)
	"%f[%w]github_pat_[%w_%-]+",           -- GitHub fine-grained PAT
	"%f[%w]sk%-[%w_%-]+",                  -- OpenAI/Anthropic style secret keys
	"%f[%w]xox[baprs]%-[%w_%-]+",          -- Slack tokens
	"%f[%w][Bb][Ee][Aa][Rr][Ee][Rr]%s+[A-Za-z0-9%-%._~+/]+=*",
	string.rep("%x", 64) .. "+",           -- long hex (64+)
}

local keyvals = {
	"api[_-]?key",
	"apikey",
	"secret",
	"token",
	"password",
	"passwd",
	"authorization",
}

-- Key/value patterns use captures so quoted values (JSON/YAML/Lua strings) can
-- be redacted without consuming the surrounding key quotes or delimiters.
local key_patterns = {}
for _, k in ipairs(keyvals) do
	local upper = (k:upper():gsub("%-", "%%-"))
	local capital = k:upper():sub(1, 1) .. k:sub(2)
	for _, kv in ipairs({ k, upper, capital }) do
		table.insert(key_patterns, {
			pattern = "([\"']?)(%f[%w]" .. kv .. ")([\"']?)(%s*[=:>]%s*)([\"'])(.-)%5",
			quoted = true,
		})
		table.insert(key_patterns, {
			pattern = "([\"']?)(%f[%w]" .. kv .. ")([\"']?)(%s*[=:>]%s*)[^%s\"']+",
			quoted = false,
		})
		table.insert(key_patterns, {
			pattern = "([\"']?)(%f[%w]" .. kv .. ")([\"']?)(%s+)([^%s\"':=>][^%s\"']*)",
			quoted = false,
		})
	end
end

function M.scrub(s)
	if type(s) ~= "string" then
		return s
	end
	local out = s
	for _, p in ipairs(patterns) do
		out = out:gsub(p, "[REDACTED]")
	end
	for _, kp in ipairs(key_patterns) do
		if kp.quoted then
			out = out:gsub(kp.pattern, function(pre, key, post, sep, q)
				return pre .. key .. post .. sep .. q .. "[REDACTED]" .. q
			end)
		else
			out = out:gsub(kp.pattern, function(pre, key, post, sep)
				return pre .. key .. post .. sep .. "[REDACTED]"
			end)
		end
	end
	out = out:gsub(string.rep("[A-Za-z0-9+/]", 40) .. "=*", "[REDACTED]")
	return out
end

function M.scrub_lines(lines)
	local out = {}
	for i, l in ipairs(lines) do
		out[i] = M.scrub(l)
	end
	return out
end

-- Truncate an array-like table of items; never mixes notice strings into data --
-- instead return truncated as a separate flag so callers can report it.
function M.truncate_table(items, max)
	local total = #items
	local truncated = total > max
	local out = vim.list_slice(items, 1, math.max(0, max))
	return out, total, truncated
end

return M
