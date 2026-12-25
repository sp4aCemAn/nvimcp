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

local function normalize_path(p)
	local normalized = p:gsub("\\", "/")
	if normalized == "/" then
		return normalized
	end
	local stripped = normalized:gsub("/+$", "")
	if stripped == "" then
		return "/"
	end
	if stripped:match("^%a:$") then
		return stripped .. "/"
	end
	return stripped
end

local function basename_of(p)
	if p == "/" or p:match("^%a:/$") then
		return nil
	end
	return p:match("([^/]+)$")
end

local function escape_lua_char(c)
	if c:match("[%^%$%(%)%%%.%[%]%*%+%-%?]") then
		return "%" .. c
	end
	return c
end

-- Compile a glob into a Lua pattern body (unanchored; caller anchors).
-- Semantics: "*" matches any run without "/", "**" matches any run including
-- "/", "?" matches one character other than "/", and "[...]" is a character
-- class ("[!...]" / "[^...]" negates). All other characters are literal.
local function compile_glob(pat)
	local out = {}
	local i = 1
	local n = #pat
	while i <= n do
		local c = pat:sub(i, i)
		if c == "*" then
			if pat:sub(i + 1, i + 1) == "*" then
				while pat:sub(i, i) == "*" do
					i = i + 1
				end
				out[#out + 1] = ".*"
			else
				out[#out + 1] = "[^/]*"
				i = i + 1
			end
		elseif c == "?" then
			out[#out + 1] = "[^/]"
			i = i + 1
		elseif c == "[" then
			local j = i + 1
			local neg = false
			if pat:sub(j, j) == "!" or pat:sub(j, j) == "^" then
				neg = true
				j = j + 1
			end
			local start_content = j
			if pat:sub(j, j) == "]" then
				j = j + 1
			end
			local close = pat:find("]", j, true)
			if not close then
				out[#out + 1] = "%["
				i = i + 1
			else
				local body = pat:sub(start_content, close - 1)
				if body == "" then
					out[#out + 1] = "%["
					i = i + 1
				else
					local cls = {}
					if neg then
						cls[#cls + 1] = "^"
					end
					for k = 1, #body do
						local ch = body:sub(k, k)
						if ch == "%" then
							cls[#cls + 1] = "%%"
						elseif ch == "]" or ch == "[" or (ch == "^" and k > 1) then
							cls[#cls + 1] = "%" .. ch
						else
							cls[#cls + 1] = ch
						end
					end
					out[#out + 1] = "[" .. table.concat(cls) .. "]"
					i = close + 1
				end
			end
		else
			out[#out + 1] = escape_lua_char(c)
			i = i + 1
		end
	end
	return table.concat(out)
end

local function lua_match(s, lua_pattern)
	local ok, found = pcall(string.find, s, lua_pattern)
	return ok and found ~= nil
end

local function match_at_boundaries(path, lua_pattern)
	if lua_match(path, lua_pattern) then
		return true
	end
	local idx = path:find("/", 1, true)
	while idx do
		if lua_match(path:sub(idx + 1), lua_pattern) then
			return true
		end
		idx = path:find("/", idx + 1, true)
	end
	return false
end

-- Pure path matcher. Returns true if `path` (or its symlink-resolved target)
-- matches any non-empty string pattern in `patterns`.
-- Literal patterns (no *, ?, [) match basename or full normalized path.
-- Glob patterns without "/" match the basename; absolute globs (leading "/")
-- match the full path; relative globs containing "/" match the full path at a
-- path-boundary suffix.
function M.is_excluded(path, patterns)
	if type(path) ~= "string" or path == "" then
		return false
	end
	if type(patterns) ~= "table" then
		return false
	end

	local candidates = {}
	local raw = normalize_path(path)
	candidates[1] = raw
	local uv = vim.uv or vim.loop
	if uv and uv.fs_realpath then
		local ok, resolved = pcall(uv.fs_realpath, path)
		if ok and type(resolved) == "string" and resolved ~= "" then
			local normalized = normalize_path(resolved)
			if normalized ~= raw then
				candidates[2] = normalized
			end
		end
	end

	for _, pat in ipairs(patterns) do
		if type(pat) == "string" and pat ~= "" then
			local npat = pat:gsub("\\", "/")
			if npat:find("[%*%?%[]") then
				local lua_pattern = "^" .. compile_glob(npat) .. "$"
				local has_slash = npat:find("/", 1, true) ~= nil
				local absolute = npat:sub(1, 1) == "/"
				for _, candidate in ipairs(candidates) do
					if not has_slash then
						local base = basename_of(candidate)
						if base and lua_match(base, lua_pattern) then
							return true
						end
					elseif absolute then
						if lua_match(candidate, lua_pattern) then
							return true
						end
					elseif match_at_boundaries(candidate, lua_pattern) then
						return true
					end
				end
			else
				for _, candidate in ipairs(candidates) do
					if npat == candidate then
						return true
					end
					local base = basename_of(candidate)
					if base and npat == base then
						return true
					end
				end
			end
		end
	end
	return false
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
