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

local IS_CASE_INSENSITIVE = vim.fn.has("mac") == 1 or vim.fn.has("win32") == 1
local MAX_GLOB_LEN = 512
local MAX_BRACE_GROUPS = 1
local MAX_BRACE_COMMAS = 7
local GLOB_CACHE_LIMIT = 256
local glob_cache = {}
local glob_cache_n = 0

local function normalize_path(p)
	local s = p:gsub("\\", "/")
	local ok, normalized = pcall(vim.fs.normalize, s)
	if ok and type(normalized) == "string" and normalized ~= "" then
		s = normalized
	end
	if IS_CASE_INSENSITIVE then
		local ok, lowered = pcall(vim.fn.tolower, s)
		s = ok and type(lowered) == "string" and lowered or s:lower()
	end
	if s == "/" or s:match("^%a:/$") then
		return s
	end
	local stripped = s:gsub("/+$", "")
	if stripped == "" then
		return "/"
	end
	return stripped
end

local function basename_of(p)
	if p == "/" or p:match("^%a:/$") then
		return nil
	end
	return p:match("([^/]+)$")
end

local function has_glob_meta(pat)
	return pat:find("[%*%?%[{]") ~= nil
end

local function compile_glob(pat)
	if pat == "" or #pat > MAX_GLOB_LEN or pat:find("%z") then
		return nil
	end
	local cached = glob_cache[pat]
	if cached ~= nil then
		return cached ~= false and cached or nil
	end
	local compiled = false
	local _, braces = pat:gsub("{", "")
	local _, commas = pat:gsub(",", "")
	if braces <= MAX_BRACE_GROUPS and commas <= MAX_BRACE_COMMAS and vim.glob and vim.glob.to_lpeg then
		local ok, p = pcall(vim.glob.to_lpeg, pat)
		if ok and p then
			compiled = p
		end
	end
	if glob_cache_n >= GLOB_CACHE_LIMIT then
		glob_cache = {}
		glob_cache_n = 0
	end
	glob_cache_n = glob_cache_n + 1
	glob_cache[pat] = compiled
	return compiled or nil
end

local function pattern_match(pat, s)
	if not has_glob_meta(pat) then
		return s == pat
	end
	local compiled = compile_glob(pat)
	return compiled ~= nil and compiled:match(s) ~= nil
end

local function match_at_boundaries(path, pat)
	if pattern_match(pat, path) then
		return true
	end
	local idx = path:find("/", 1, true)
	while idx do
		if pattern_match(pat, path:sub(idx + 1)) then
			return true
		end
		idx = path:find("/", idx + 1, true)
	end
	return false
end

local function add_pattern(out, seen, pat)
	local npat = normalize_path(pat)
	if npat == "" or seen[npat] then
		return
	end
	seen[npat] = true
	out[#out + 1] = npat
end

local function resolve_absolute_variant(out, seen, abs)
	local uv = vim.uv or vim.loop
	if not (uv and uv.fs_realpath) then
		return
	end
	if not has_glob_meta(abs) then
		local ok, resolved = pcall(uv.fs_realpath, abs)
		if ok and type(resolved) == "string" and resolved ~= "" then
			add_pattern(out, seen, resolved)
		end
		return
	end
	local first = abs:find("[%*%?%[{]")
	local prefix = first and abs:sub(1, first - 1) or abs
	local slash = prefix:match("^.*()/")
	if slash and slash > 1 then
		local dir = prefix:sub(1, slash - 1)
		local suffix = abs:sub(slash)
		local ok, resolved = pcall(uv.fs_realpath, dir)
		if ok and type(resolved) == "string" and resolved ~= "" then
			add_pattern(out, seen, resolved .. suffix)
		end
	end
end

local function resolve_pattern_variants(out, seen, npat)
	if npat:sub(1, 1) == "/" or npat:match("^%a:/") then
		resolve_absolute_variant(out, seen, npat)
		return
	end
	if not npat:find("/", 1, true) then
		return
	end
	local cwd = vim.fn.getcwd()
	if type(cwd) ~= "string" or cwd == "" then
		return
	end
	resolve_absolute_variant(out, seen, normalize_path(cwd .. "/" .. npat))
end

-- Pure path matcher. Returns true if `path` (or its symlink-resolved target)
-- matches any non-empty string pattern in `patterns`.
-- Patterns are normalized (separators, ~, trailing slash); matching is
-- case-insensitive on macOS/Windows. Literal patterns (no *, ?, [) match
-- basename or full/boundary path; globs use Neovim's vim.glob.to_lpeg (with
-- length/brace guards) against basenames, full absolute paths, or relative
-- path suffixes. Symlinked paths are also checked via fs_realpath.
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

	local pats, seen = {}, {}
	for _, pat in ipairs(patterns) do
		if type(pat) == "string" and not pat:match("^%s*$") then
			local before = #pats
			add_pattern(pats, seen, pat)
			if #pats > before then
				resolve_pattern_variants(pats, seen, pats[#pats])
			end
		end
	end

	for _, pat in ipairs(pats) do
		local absolute = pat:sub(1, 1) == "/" or pat:match("^%a:/") ~= nil
		local has_slash = pat:find("/", 1, true) ~= nil
		for _, candidate in ipairs(candidates) do
			if not has_slash then
				local base = basename_of(candidate)
				if base and pattern_match(pat, base) then
					return true
				end
			elseif absolute then
				if pattern_match(pat, candidate) then
					return true
				end
			elseif match_at_boundaries(candidate, pat) then
				return true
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
