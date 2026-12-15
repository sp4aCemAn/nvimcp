local M = {}

local patterns = {
	-- Bare keys / tokens (Lua patterns: use + quantifier, not {n})
	"AKIA[0-9A-Z]+",                       -- AWS access key id
	"AIza[0-9A-Za-z%-_]+",                 -- Google API key
	"%f[%w]gh[pousr]_[%w_%-]+",            -- GitHub tokens (ghp_ gho_ ghu_ ghs_ ghr_)
	"%f[%w]github_pat_[%w_%-]+",           -- GitHub fine-grained PAT
	"%f[%w]sk%-[%w_%-]+",                  -- OpenAI/Anthropic style secret keys
	"%f[%w]xox[abeprs]%-[%w_%-]+",         -- Slack tokens (xoxb xoxa xoxp xoxr xoxs xoxe)
	"%f[%w]xapp%-[%w_%-]+",                -- Slack app-level tokens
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

-- Key separators: =, :, => (operator family) and > (standalone), with
-- optional surrounding whitespace.
local op_seps = { "%s*[=:]%>?%s*", "%s*%>%s*" }

-- Quoted key/value patterns capture only the value opening quote, so the
-- escape-aware scanner can redact the full quoted value while preserving the
-- surrounding key, separator, quotes, and delimiters.
local quoted_patterns = {}

-- Unquoted key/value patterns use captures so values can be redacted without
-- consuming surrounding key quotes or structural delimiters.
local key_patterns = {}

local function skip_pre_redacted(val)
	return val == "[REDACTED"
end

for _, k in ipairs(keyvals) do
	local upper = (k:upper():gsub("%-", "%%-"))
	local capital = k:upper():sub(1, 1) .. k:sub(2)
	for _, kv in ipairs({ k, upper, capital }) do
		for _, op_sep in ipairs(op_seps) do
			table.insert(quoted_patterns, "[\"']?%f[%w]" .. kv .. "[\"']?" .. op_sep .. "([\"'])")
			table.insert(
				key_patterns,
				{
					pattern = "([\"']?)(%f[%w]"
						.. kv
						.. ")([\"']?)("
						.. op_sep
						.. ")([^%s\"',;%]%)}>][^%s\"',;%]%)}]*)",
				}
			)
		end
		table.insert(quoted_patterns, "[\"']?%f[%w]" .. kv .. "[\"']?%s+([\"'])")
		table.insert(key_patterns, {
			pattern = "([\"']?)(%f[%w]" .. kv .. ")([\"']?)(%s+)([^%s\"':=>,;%]%)}][^%s\"',;%]%)}]*)",
		})
	end
end

local basic_auth_pattern = "([\"']?)(%f[%w][Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn])([\"']?)(%s*[:=]%s*)([Bb][Aa][Ss][Ii][Cc]%s+[A-Za-z0-9%-%._~+/]+=*)"

local function scrub_quoted(out)
	for _, pat in ipairs(quoted_patterns) do
		local pos = 1
		while true do
			local m_start, m_end, q = out:find(pat, pos)
			if not m_start then
				break
			end
			local len = #out
			local i = m_end + 1
			local close = nil
			local escaped = false
			local qb = q:byte()
			local sq = 39 -- single quote
			while i <= len do
				local b = out:byte(i)
				if escaped then
					escaped = false
				elseif b == 92 then -- backslash
					escaped = true
				elseif b == qb then
					if qb == sq and out:byte(i + 1) == sq then
						-- YAML-style doubled quote inside a single-quoted value.
						i = i + 1
					else
						close = i
						break
					end
				end
				i = i + 1
			end
			if close then
				local before = out:sub(1, m_end)
				local after = out:sub(close + 1)
				out = before .. "[REDACTED]" .. q .. after
				pos = #before + #"[REDACTED]" + 2
			else
				pos = m_end + 1
			end
		end
	end
	return out
end

function M.scrub(s)
	if type(s) ~= "string" then
		return s
	end
	local out = s
	for _, p in ipairs(patterns) do
		out = out:gsub(p, "[REDACTED]")
	end
	out = out:gsub(basic_auth_pattern, function(pre, key, post, sep)
		return pre .. key .. post .. sep .. "[REDACTED]"
	end)
	out = scrub_quoted(out)
	for _, kp in ipairs(key_patterns) do
		out = out:gsub(kp.pattern, function(pre, key, post, sep, val)
			if skip_pre_redacted(val) then
				return pre .. key .. post .. sep .. val
			end
			return pre .. key .. post .. sep .. "[REDACTED]"
		end)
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
