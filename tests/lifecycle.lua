local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local n_fail = 0
local function fail(name, msg)
	vim.notify(("FAIL %s: %s"):format(name, msg), vim.log.levels.ERROR)
	n_fail = n_fail + 1
end
local function pass(name)
	vim.notify("PASS " .. name, vim.log.levels.INFO)
end
local function ok(name, expr, msg)
	if expr then
		pass(name)
	else
		fail(name, msg or "assertion failed")
	end
end

local nvimcp = require("nvimcp")
local tools = require("nvimcp.tools")
local sanitize = require("nvimcp.sanitize")
local orig_req = vim.lsp.buf_request_sync

-- works before setup() is ever called
local ok_list, pretools = pcall(function()
	return tools.list()
end)
ok("tools list before setup", ok_list and type(pretools) == "table" and #pretools >= 10, vim.inspect(ok_list))

-- status() shows tool names, not indices
local toolsline = table.concat(nvimcp.status(), "\n"):match("tools: [^\n]*")
ok("status lists tool names", toolsline ~= nil and toolsline:find("buffer_list") ~= nil and toolsline:find("lsp_diagnostics") ~= nil and toolsline:match("^tools: %a") ~= nil, vim.inspect(toolsline))

-- status()/proxy_path() resolve the installed proxy path from the runtime path
local proxyline = table.concat(nvimcp.status(), "\n"):match("proxy: [^\n]*")
ok("status shows proxy path", proxyline ~= nil and proxyline:match("nvimcp%-proxy%.py") ~= nil, vim.inspect(proxyline))
local ppath = nvimcp.proxy_path()
ok("proxy_path resolves to a real file", ppath ~= nil and ppath:match("nvimcp%-proxy%.py$") ~= nil and vim.uv.fs_stat(ppath) ~= nil, tostring(ppath))

nvimcp.setup({ autostart = false })
local cfg = require("nvimcp.config").options
ok("config defaults correct", cfg.autostart == false and cfg.allow_edit == true and cfg.rate_limit.calls == 60 and cfg.terminals.enabled == false)

-- Isolate all test state (socket, sessions registry, scratch cwd dirs) in a
-- unique temp directory and restore process/config state even on failure.
local orig_options = vim.deepcopy(cfg)
local orig_cwd = vim.uv.cwd()
local temp_root = vim.fn.tempname()
local temp_root_created, temp_root_err = vim.uv.fs_mkdir(temp_root, 448)
if temp_root_created == true then
	temp_root = vim.uv.fs_realpath(temp_root) or temp_root
end
ok("isolated temp root created", temp_root_created == true and vim.fn.isdirectory(temp_root) == 1, tostring(temp_root_err))
local stale_shard_path = nil
local stale_shard_created = false
local cleanup_done = false
local function cleanup()
	if cleanup_done then
		return true, {}
	end
	cleanup_done = true
	local errs = {}
	local function step(name, fn)
		local okp, err = pcall(fn)
		if not okp then
			errs[#errs + 1] = name .. ": " .. tostring(err)
		end
	end
	step("stop", function()
		nvimcp.stop()
	end)
	step("cwd", function()
		if vim.uv.cwd() ~= orig_cwd then
			vim.cmd("cd " .. vim.fn.fnameescape(orig_cwd))
		end
	end)
	step("lsp stub", function()
		vim.lsp.buf_request_sync = orig_req
	end)
	step("config", function()
		local opts = require("nvimcp.config").options
		for k in pairs(opts) do
			opts[k] = nil
		end
		for k, v in pairs(vim.deepcopy(orig_options)) do
			opts[k] = v
		end
	end)
	step("stale shard", function()
		if stale_shard_created and stale_shard_path and vim.uv.fs_stat(stale_shard_path) ~= nil then
			assert(vim.uv.fs_unlink(stale_shard_path))
		end
	end)
	step("temp dir", function()
		if temp_root_created == true then
			if vim.uv.fs_stat(temp_root) ~= nil then
				local rc = vim.fn.delete(temp_root, "rf")
				if rc ~= 0 then
					error("could not remove temp root: " .. temp_root)
				end
			end
			if vim.uv.fs_stat(temp_root) ~= nil then
				error("temp root still exists: " .. temp_root)
			end
		end
	end)
	return #errs == 0, errs
end
local cleanup_group = vim.api.nvim_create_augroup("NvimcpLifecycleTestCleanup", { clear = true })
vim.api.nvim_create_autocmd("VimLeavePre", {
	group = cleanup_group,
	callback = function()
		cleanup()
	end,
})
cfg.socket_dir = temp_root .. "/run"

-- sanitization: bare keys, not just key=value context
ok("scrub bare aws key", sanitize.scrub("value AKIAABCDEFGHIJKLMNOP here"):match("AKIA") == nil, sanitize.scrub("value AKIAABCDEFGHIJKLMNOP here"))
ok("scrub bare gcp key", sanitize.scrub("AIzaSyD1234567890abcdefghijklmnopqrstuv"):match("AIza") == nil, sanitize.scrub("AIzaSyD1234567890abcdefghijklmnopqrstuv"))
ok("scrub hex run", sanitize.scrub(string.rep("deadbeef", 16)):match("REDACTED") ~= nil)
ok("scrub gh token", sanitize.scrub("gho_abcdefghij1234567890abcdefghij1234"):match("gho_") == nil, sanitize.scrub("gho_abcdefghij1234567890abcdefghij1234"))

ok("start", nvimcp.start() and nvimcp.is_running())
local server = require("nvimcp.server")
local sock = server.socket_path()
ok("socket exists", sock and vim.uv.fs_stat(sock) ~= nil, "no socket at " .. tostring(sock))
ok("runtime dirs isolated", vim.startswith(server.socket_dir(), temp_root), tostring(server.socket_dir()))
local perms = vim.fn.getfperm(sock)
ok("socket perms", perms == "rw-------", "perms " .. perms)
local socket_dir_perms = vim.fn.getfperm(server.socket_dir())
ok("socket dir perms", socket_dir_perms == "rwx------", "perms " .. tostring(socket_dir_perms))
local sessions_dir_perms = vim.fn.getfperm(server.sessions_dir())
ok("sessions dir perms", sessions_dir_perms == "rwx------", "perms " .. tostring(sessions_dir_perms))
local sessions_perms = vim.fn.getfperm(server.sessions_path())
ok("sessions shard perms", sessions_perms == "rw-------", "perms " .. tostring(sessions_perms))
ok("sessions file exists", vim.uv.fs_stat(server.sessions_path()) ~= nil)

-- session entry records pid/socket/cwd and a recency timestamp; cwd tracks
-- :cd via DirChanged so cwd-based session matching stays honest
local function own_entry()
	local okd, d = pcall(vim.json.decode, table.concat(vim.fn.readfile(require("nvimcp.server").sessions_path()), "\n"))
	return okd and d and d[tostring(vim.fn.getpid())]
end
local entry0 = own_entry()
ok("sessions entry fields", entry0 ~= nil and entry0.pid == vim.fn.getpid() and type(entry0.registered_at) == "number", vim.inspect(entry0))
ok("fallback_recent published in entry", entry0.fallback_recent == false, vim.inspect(entry0))
local prev_dir = vim.uv.cwd()
local shim1 = temp_root .. "/e2e-shim"
local shim2 = temp_root .. "/e2e-shim2"
local shim1_created, shim1_err = vim.uv.fs_mkdir(shim1, 448)
local shim2_created = false
local shim_section_ok, shim_section_err = pcall(function()
	if shim1_created ~= true then
		error("could not create unique e2e-shim dir: " .. tostring(shim1_err))
	end
	vim.cmd("cd " .. vim.fn.fnameescape(shim1))
	vim.wait(200)
	local entry1 = own_entry()
	ok("DirChanged refreshes session cwd", entry1 ~= nil and vim.fs.normalize(entry1.cwd) == vim.fs.normalize(shim1), vim.inspect(entry1 and entry1.cwd))
	vim.cmd("cd " .. vim.fn.fnameescape(prev_dir))
	vim.wait(200)
	ok("DirChanged refresh returns entry", own_entry() ~= nil)

	-- opt-in flag is re-published on refresh
	require("nvimcp.config").options.fallback_recent = true
	local made2, err2 = vim.uv.fs_mkdir(shim2, 448)
	if made2 ~= true then
		error("could not create unique e2e-shim2 dir: " .. tostring(err2))
	end
	shim2_created = true
	vim.cmd("cd " .. vim.fn.fnameescape(shim2))
	vim.wait(200)
	ok("fallback_recent=true flips via refresh", (own_entry() or {}).fallback_recent == true, vim.inspect(own_entry()))
	vim.cmd("cd " .. vim.fn.fnameescape(prev_dir))
end)
-- finally-style restore: always return to the original cwd, reset the option,
-- and remove only the unique directories this test created
local cwd_restore_ok, cwd_restore_err = pcall(vim.cmd, "cd " .. vim.fn.fnameescape(prev_dir))
require("nvimcp.config").options.fallback_recent = false
local function remove_created_dir(path, created)
	if created ~= true then
		return true
	end
	local okdel, rc = pcall(vim.fn.delete, path, "d")
	return okdel and rc == 0 and vim.uv.fs_stat(path) == nil
end
local shim2_removed = remove_created_dir(shim2, shim2_created)
local shim1_removed = remove_created_dir(shim1, shim1_created)
if not shim_section_ok then
	fail("cwd refresh section", shim_section_err)
end
ok("e2e temp shim dirs removed", shim1_removed and shim2_removed, vim.inspect({ shim1 = shim1_removed, shim2 = shim2_removed }))
ok("cwd restored after DirChanged section", cwd_restore_ok and vim.fs.normalize(vim.uv.cwd()) == vim.fs.normalize(prev_dir), tostring(cwd_restore_err) .. " " .. tostring(vim.uv.cwd()))

local listed = tools.list()
ok("tools listed", #listed >= 10, "only " .. #listed)
for _, expected in ipairs({ "buffer_list", "buffer_info", "buffer_read", "buffer_edit", "buffer_search", "lsp_clients", "lsp_diagnostics", "lsp_definition", "lsp_references", "lsp_hover" }) do
	local found = false
	for _, t in ipairs(listed) do
		if t.name == expected then found = true end
	end
	ok("tool present: " .. expected, found)
end

-- MCP description/schema metadata: every tool and property is searchable for models
local schema_ok, schema_err = pcall(function()
	for _, t in ipairs(listed) do
		ok("tool description non-empty: " .. t.name, type(t.description) == "string" and #t.description > 0, vim.inspect(t.description))
		local props = t.inputSchema and t.inputSchema.properties
		if type(props) == "table" then
			for pname, prop in pairs(props) do
				ok(("property description: %s.%s"):format(t.name, pname),
					type(prop) == "table" and type(prop.description) == "string" and #prop.description > 0,
					vim.inspect(prop))
			end
		end
	end
	local function tool_by_name(name)
		for _, t in ipairs(listed) do
			if t.name == name then return t end
		end
	end
	local bl = tool_by_name("buffer_list")
	ok("buffer_list include_unlisted default false",
		bl ~= nil and bl.inputSchema.properties.include_unlisted.default == false,
		vim.inspect(bl and bl.inputSchema))
	local diag = tool_by_name("lsp_diagnostics")
	local sev = diag and diag.inputSchema.properties.severity_max
	local enum_ok = type(sev) == "table" and type(sev.enum) == "table" and #sev.enum == 4
	if enum_ok then
		for i, v in ipairs({ 1, 2, 3, 4 }) do
			if sev.enum[i] ~= v then enum_ok = false end
		end
	end
	ok("lsp_diagnostics severity_max enum/default",
		enum_ok and sev.default == 4 and sev.type == "integer",
		vim.inspect(sev))
end)
if not schema_ok then
	fail("schema metadata section", schema_err)
end

local scratch = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_lines(scratch, 0, -1, false, {
	"local api_key = 'AKIAABCDEFGHIJKLMNOP'",
	"local password = 'hunter2'",
	"... (+abc",
	"",
	"function M.foo()",
	"  return 'password = real-secret-value'",
	"end",
	"",
	"line with needle here",
	"another needle line",
})
vim.api.nvim_buf_set_name(scratch, "/tmp/nvimcp-test.lua")
vim.api.nvim_set_current_buf(scratch)
vim.bo[scratch].filetype = "lua"

local res
res = select(1, tools.call("buffer_list", {}))
ok("buffer_list finds scratch", vim.iter(res.buffers):any(function(b) return b.id == scratch end))

-- nvim resolves the buffer-name path (macOS maps /tmp -> /private/tmp), so
-- assert on the tail of the name rather than an exact string
res = select(1, tools.call("buffer_info", { buffer_id = scratch }))
ok("buffer_info", res.cursor ~= nil and res.line_count == 10 and res.name:match("nvimcp%-test%.lua$") ~= nil, vim.inspect({ c = res.cursor, l = res.line_count, n = res.name }))

res = select(1, tools.call("buffer_read", { buffer_id = scratch, start_line = 1, max_lines = 4 }))
ok("buffer_read scrub", not res.lines[1]:match("AKIA") and res.lines[1]:match("REDACTED"), res.lines[1])
ok("buffer_read scrub keyval", res.lines[2]:match("REDACTED") ~= nil, res.lines[2])
ok("buffer_read truncated flag", res.truncated == true, tostring(res.truncated))

res = select(1, tools.call("buffer_read", { buffer_id = scratch, start_line = 5, end_line = 5 }))
ok("buffer_read range", res.lines[1] == "function M.foo()", res.lines[1])

res = select(1, tools.call("buffer_search", { buffer_id = scratch, query = "needle" }))
ok("buffer_search literal", res.count == 2 and res.matches[1].line_number == 9, "count " .. res.count)

res = select(1, tools.call("buffer_search", { buffer_id = scratch, query = "M%.", regex = true }))
ok("buffer_search regex", res.count == 1 and res.matches[1].line_number == 5, "count " .. res.count)

local many = vim.api.nvim_create_buf(true, false)
local many_lines = {}
for i = 1, 250 do
	many_lines[i] = "needle " .. i
end
vim.api.nvim_buf_set_lines(many, 0, -1, false, many_lines)
res = select(1, tools.call("buffer_search", { buffer_id = many, query = "needle" }))
ok("buffer_search caps at 200", res.count == 200 and res.truncated == true, "count " .. tostring(res.count) .. " truncated " .. tostring(res.truncated))
res = select(1, tools.call("buffer_search", { buffer_id = many, query = "nonexistent-zzz" }))
ok("buffer_search no match not truncated", res.count == 0 and res.truncated == false, vim.inspect(res))

-- edits
vim.bo[scratch].modified = false
res = select(1, tools.call("buffer_edit", { buffer_id = scratch, start_line = 9, end_line = 9, text = "edited needle" }))
ok("buffer_edit", res ~= nil and vim.api.nvim_buf_get_lines(scratch, 8, 9, false)[1] == "edited needle", vim.inspect(vim.api.nvim_buf_get_lines(scratch, 7, 10, false)))
ok("buffer_edit replaced echo", res.replaced.start == 9 and res.replaced.stop == 9 and res.line_count == 10, vim.inspect(res.replaced))

-- append via end_line > line count
vim.bo[scratch].modified = false
res = select(1, tools.call("buffer_edit", { buffer_id = scratch, start_line = 11, end_line = 20, text = "appended via api" }))
ok("buffer_edit append", vim.api.nvim_buf_get_lines(scratch, 10, 11, false)[1] == "appended via api" and res.line_count == 11, vim.inspect(res))

-- readonly / modifiable guards
local b2 = vim.api.nvim_create_buf(false, false)
vim.api.nvim_buf_set_lines(b2, 0, -1, false, { "a" })
vim.bo[b2].modified = false
vim.bo[b2].modifiable = false
local _, err = tools.call("buffer_edit", { buffer_id = b2, start_line = 1, end_line = 1, text = "x", force = true })
ok("buffer_edit modifiable guard", err ~= nil and err:match("modifiable"), tostring(err))

vim.bo[scratch].readonly = true
vim.bo[scratch].modified = false
_, err = tools.call("buffer_edit", { buffer_id = scratch, start_line = 1, end_line = 1, text = "y" })
ok("buffer_edit readonly guard", err ~= nil and err:match("readonly"), tostring(err))
res = select(1, tools.call("buffer_edit", { buffer_id = scratch, start_line = 1, end_line = 1, text = "x", force = true }))
ok("buffer_edit readonly force works", res ~= nil, tostring(res))
vim.bo[scratch].readonly = false

vim.bo[scratch].modified = true
_, err = tools.call("buffer_edit", { buffer_id = scratch, start_line = 1, end_line = 1, text = "z" })
ok("buffer_edit force guard", err ~= nil and err:match("unsaved"), tostring(err))
res = select(1, tools.call("buffer_edit", { buffer_id = scratch, start_line = 1, end_line = 1, text = "x", force = true }))
ok("buffer_edit force works", res ~= nil)

vim.bo[scratch].modified = false
_, err = tools.call("buffer_edit", { buffer_id = scratch, start_line = 0, end_line = 1, text = "x" })
ok("buffer_edit start_line guard", err ~= nil and err:match("1%-based"), tostring(err))
_, err = tools.call("buffer_edit", { buffer_id = scratch, start_line = 2, end_line = 1, text = "x" })
ok("buffer_edit end_line guard", err ~= nil and err:match("end_line"), tostring(err))
_, err = tools.call("buffer_edit", { buffer_id = scratch, start_line = 1, end_line = 1 })
ok("buffer_edit text guard", err ~= nil and err:match("text"), tostring(err))

-- diagnostics severity filtering with real vim.diagnostic data
local ns = vim.api.nvim_create_namespace("nvimcp_test_ns")
vim.diagnostic.set(ns, scratch, {
	{ lnum = 0, col = 0, message = "one bad thing", severity = vim.diagnostic.severity.ERROR },
	{ lnum = 1, col = 0, message = "two bad thing", severity = vim.diagnostic.severity.WARN },
	{ lnum = 2, col = 0, message = "three bad thing", severity = vim.diagnostic.severity.HINT },
}, {})
local d1 = select(1, tools.call("lsp_diagnostics", { buffer_id = scratch, severity_max = 1 }))
ok("severity_max 1 errors only", d1.count == 1 and d1.truncated == false and d1.diagnostics[1].severity == "ERROR" and #d1.diagnostics == 1, vim.inspect(d1))
local d2 = select(1, tools.call("lsp_diagnostics", { buffer_id = scratch, severity_max = 2 }))
ok("severity_max 2 err+warn", d2.count == 2 and #d2.diagnostics == 2, vim.inspect(d2))
local d4 = select(1, tools.call("lsp_diagnostics", { buffer_id = scratch, severity_max = 4 }))
ok("severity_max 4 all", d4.count == 3 and #d4.diagnostics == 3, vim.inspect(d4))
ok("diagnostics message scrubbed", d1.diagnostics[1].message == "one bad thing", d1.diagnostics[1].message)

res, err = tools.call("lsp_clients", {})
ok("lsp_clients no error", err == nil, tostring(err))
ok("lsp_clients empty is fine", type(res) == "table")

res, err = tools.call("lsp_diagnostics", {})
ok("lsp_diagnostics no error", err == nil, tostring(err))

-- stub an attached LSP to regression-test hover/definition handlers
local restore_req = function()
	vim.lsp.buf_request_sync = orig_req
end

vim.lsp.buf_request_sync = function()
	return { { result = { contents = { value = "docs for ApiKey with api_key = topsecretval" } } } }
end
local h, herr = tools.call("lsp_hover", {})
restore_req()
ok("hover via stubbed LSP", herr == nil and h.hover ~= nil and h.hover:match("docs for ApiKey") ~= nil and h.hover:match("REDACTED") ~= nil, vim.inspect(h, herr))

vim.lsp.buf_request_sync = function()
	local rng = { start = { line = 2, character = 4 }, endEnd = nil }
	return { { result = { { uri = "file:///tmp/nvimcp-nope.lua", range = rng } } } }
end
local dfn, dferr = tools.call("lsp_definition", {})
restore_req()
ok("definition via stubbed LSP", dferr == nil and dfn.definitions[1] ~= nil and dfn.definitions[1].path == "/tmp/nvimcp-nope.lua" and dfn.definitions[1].line == 3, vim.inspect(dfn, dferr))

local refs, rerr = nil, nil
vim.lsp.buf_request_sync = function()
	return { { result = {
		{ uri = "file:///tmp/nvimcp-test.lua", range = { start = { line = 0, character = 0 } } },
		{ uri = "file:///tmp/nvimcp-test.lua", range = { start = { line = 4, character = 0 } } },
	} } }
end
refs, rerr = tools.call("lsp_references", {})
restore_req()
ok("references via stubbed LSP", rerr == nil and refs.count == 2 and refs.references[2].line == 5, vim.inspect(refs, rerr))

-- partial position args: a given line is honored even without a character
vim.lsp.buf_request_sync = function(_, _, params)
	return { { result = { contents = { value = ("pos %d:%d"):format(params.position.line, params.position.character) } } } }
end
local pres, perr = tools.call("lsp_hover", { buffer_id = scratch, line = 5 })
restore_req()
ok("partial position uses given line", perr == nil and pres.hover:match("pos 4:0") ~= nil, vim.inspect(pres, perr))

vim.lsp.buf_request_sync = function(_, _, params)
	return { { result = { contents = { value = ("pos %d:%d"):format(params.position.line, params.position.character) } } } }
end
local pres2, perr2 = tools.call("lsp_hover", { buffer_id = scratch, character = 2 })
restore_req()
ok("character-only uses cursor line", perr2 == nil and pres2.hover:match("pos %d+:2") ~= nil, vim.inspect(pres2, perr2))

-- rate limiting / dispatch
require("nvimcp.config").options.rate_limit = { calls = 2, window = 60 }
server.rpc("call_tool", { name = "buffer_list" })
server.rpc("call_tool", { name = "buffer_list" })
res = server.rpc("call_tool", { name = "buffer_list" })
ok("rate limit", res.error ~= nil, vim.inspect(res))
require("nvimcp.config").options.rate_limit = { calls = 10, window = 5 }

-- rejected calls must not extend the rate window (retry-livelock regression):
-- a denied call leaves no timestamp, so once the window passes the client
-- recovers even though it kept retrying while limited.
require("nvimcp.config").options.rate_limit = { calls = 1, window = 3 }
nvimcp.stop()
nvimcp.start() -- clears call_times
local rec1 = server.rpc("call_tool", { name = "buffer_list" })
vim.wait(1500)
local rec2 = server.rpc("call_tool", { name = "buffer_list" })
vim.wait(1800)
local rec3 = server.rpc("call_tool", { name = "buffer_list" })
ok("rejected calls do not extend rate window", rec1.error == nil and rec2.error ~= nil and rec3.error == nil,
	vim.inspect({ rec1.error, rec2.error, rec3.error }))
require("nvimcp.config").options.rate_limit = { calls = 10, window = 5 }

res = server.rpc(" bogus ", {})
ok("unknown method", res.error ~= nil)

res = server.rpc("call_tool", { name = "nonexistent_tool" })
ok("unknown tool", res.error ~= nil)

-- disable via config
require("nvimcp.config").options.disable = { "buffer_edit" }
res, err = tools.call("buffer_edit", {})
ok("disabled tool blocks call", err ~= nil and err:find("tool disabled by nvimcp config", 1, true) ~= nil, tostring(err))
require("nvimcp.config").options.disable = {}

-- allow_edit=false unregisters the tool entirely (requires registry reload)
local clear_tools_loaded = function()
	package.loaded["nvimcp.tools"] = nil
	package.loaded["nvimcp.tools.buffer"] = nil
	package.loaded["nvimcp.tools.lsp"] = nil
end
cfg.allow_edit = false
clear_tools_loaded()
local listed_edit = require("nvimcp.tools").list()
local has_edit = false
for _, t in ipairs(listed_edit) do
	if t.name == "buffer_edit" then has_edit = true end
end
ok("allow_edit=false unregisters", not has_edit)
cfg.allow_edit = true
clear_tools_loaded()
listed_edit = require("nvimcp.tools").list()
has_edit = false
for _, t in ipairs(listed_edit) do
	if t.name == "buffer_edit" then has_edit = true end
end
ok("allow_edit=true registers", has_edit)

-- terminals.enabled without the phase-3 module must not break the registry
require("nvimcp.config").options.terminals.enabled = true
clear_tools_loaded()
local term_ok, term_list = pcall(function()
	return require("nvimcp.tools").list()
end)
ok("terminals.enabled tolerates missing term module", term_ok and #term_list >= 10, tostring(term_ok) .. " " .. vim.inspect(term_list and #term_list))
require("nvimcp.config").options.terminals.enabled = false
clear_tools_loaded()
require("nvimcp.tools").list()

-- config normalization: exclude is always a list containing the default .env,
-- user entries are merged, invalid entries ignored, and repeated setup is clean
local config_mod = require("nvimcp.config")
local saved_cfg_for_exclude_tests = vim.deepcopy(config_mod.options)
local function restore_saved_cfg()
	config_mod.setup(saved_cfg_for_exclude_tests)
end
local function has_exclude(list, entry)
	if type(list) ~= "table" then
		return false
	end
	for _, v in ipairs(list) do
		if v == entry then
			return true
		end
	end
	return false
end
local cfg_ok, cfg_err = pcall(function()
	config_mod.setup({})
	local base = config_mod.options.exclude
	ok("config default exclude has .env", has_exclude(base, ".env"), vim.inspect(base))

	config_mod.setup({ exclude = { "*.pem", "secret.txt" } })
	local merged = config_mod.options.exclude
	ok("config exclude merges defaults",
		has_exclude(merged, ".env") and has_exclude(merged, "*.pem") and has_exclude(merged, "secret.txt"),
		vim.inspect(merged))

	config_mod.setup({ exclude = {} })
	local empty = config_mod.options.exclude
	ok("config exclude={} keeps default .env", has_exclude(empty, ".env"), vim.inspect(empty))

	config_mod.setup({ exclude = 123 })
	ok("config invalid numeric exclude keeps baseline only",
		has_exclude(config_mod.options.exclude, ".env") and #config_mod.options.exclude == 1,
		vim.inspect(config_mod.options.exclude))
	config_mod.setup({ exclude = { foo = "bar" } })
	ok("config map-form exclude keeps baseline only",
		has_exclude(config_mod.options.exclude, ".env") and #config_mod.options.exclude == 1,
		vim.inspect(config_mod.options.exclude))

	config_mod.setup({ exclude = { 123, "", "*.pem", "  ", "secret.txt" } })
	local filtered = config_mod.options.exclude
	ok("config exclude ignores invalid entries",
		has_exclude(filtered, ".env") and has_exclude(filtered, "*.pem") and has_exclude(filtered, "secret.txt")
			and not has_exclude(filtered, 123) and not has_exclude(filtered, "") and not has_exclude(filtered, "  "),
		vim.inspect(filtered))
	for _, v in ipairs(filtered) do
		ok("config exclude entries are non-empty strings", type(v) == "string" and v ~= "" and vim.trim(v) ~= "", vim.inspect(v))
	end

	config_mod.setup({ exclude = { "*.pem" } })
	config_mod.setup({ exclude = { "secret.txt" } })
	local repeated = config_mod.options.exclude
	ok("config repeated setup does not accumulate stale entries",
		has_exclude(repeated, ".env") and has_exclude(repeated, "secret.txt") and not has_exclude(repeated, "*.pem"),
		vim.inspect(repeated))

	config_mod.setup({ exclude = " single.txt " })
	ok("config single-string exclude is accepted and trimmed",
		has_exclude(config_mod.options.exclude, ".env") and has_exclude(config_mod.options.exclude, "single.txt"),
		vim.inspect(config_mod.options.exclude))
	config_mod.options.exclude = "live.txt"
	local live_pats = config_mod.exclude_patterns()
	ok("effective exclude accepts direct string option",
		has_exclude(live_pats, ".env") and has_exclude(live_pats, "live.txt"), vim.inspect(live_pats))
end)
if not cfg_ok then
	fail("config exclude normalization", cfg_err)
end
-- finally-style restore (also ensures saved options are intact even if above failed)
restore_saved_cfg()

-- path exclusion enforcement across buffer_* and lsp_* tools
local EXCLUDED_MSG = "access denied: path is excluded by nvimcp (exclude)"
local excl_dir = temp_root .. "/exclude-tests"
local excl_section_ok, excl_section_err = pcall(function()
	local mkd = vim.uv.fs_mkdir(excl_dir, 448)
	if mkd ~= true and vim.fn.isdirectory(excl_dir) ~= 1 then
		error("could not create exclude test dir: " .. tostring(mkd))
	end
	local env_path = excl_dir .. "/.env"
	local normal_path = excl_dir .. "/normal.txt"
	local pem_path = excl_dir .. "/secret.pem"
	assert(vim.fn.writefile({ "API_KEY=env-secret-value", "ENV_NEEDLE line" }, env_path) == 0)
	assert(vim.fn.writefile({ "normal line one", "normal needle line" }, normal_path) == 0)
	assert(vim.fn.writefile({ "pem-secret-material", "pem needle" }, pem_path) == 0)

	config_mod.setup({ exclude = { "*.pem", "secret.txt" } })

	local env_buf = vim.fn.bufadd(env_path)
	vim.fn.bufload(env_buf)
	vim.bo[env_buf].buflisted = true
	local normal_buf = vim.fn.bufadd(normal_path)
	vim.fn.bufload(normal_buf)
	vim.bo[normal_buf].buflisted = true
	local pem_buf = vim.fn.bufadd(pem_path)
	vim.fn.bufload(pem_buf)
	vim.bo[pem_buf].buflisted = true
	local diag_ns = vim.api.nvim_create_namespace("nvimcp_exclude_test_ns")

	local cleanup_excl = {}
	local function cleanup_bufs()
		pcall(vim.diagnostic.reset, diag_ns, env_buf)
		pcall(vim.diagnostic.reset, diag_ns, normal_buf)
		for _, bid in ipairs(cleanup_excl) do
			pcall(vim.api.nvim_buf_delete, bid, { force = true })
		end
	end
	cleanup_excl = { env_buf, normal_buf, pem_buf }

	local section_ok, section_err = pcall(function()
		-- list omits excluded .env and *.pem, both listed and include_unlisted
		vim.api.nvim_set_current_buf(normal_buf)
		local l1 = select(1, tools.call("buffer_list", {}))
		local function ids_of(res)
			local set = {}
			for _, b in ipairs(res.buffers) do
				set[b.id] = b
			end
			return set
		end
		local set1 = ids_of(l1)
		ok("buffer_list omits .env", set1[env_buf] == nil, vim.inspect(l1))
		ok("buffer_list omits custom excluded *.pem", set1[pem_buf] == nil, vim.inspect(l1))
		ok("buffer_list includes normal buffer", set1[normal_buf] ~= nil, vim.inspect(l1))
		ok("buffer_list count matches filtered list", l1.count == #l1.buffers, vim.inspect({ count = l1.count, n = #l1.buffers }))
		for _, b in ipairs(l1.buffers) do
			ok("buffer_list leaks no excluded path", type(b.name) == "string" and not b.name:match("%.env$") and not b.name:match("%.pem$"), vim.inspect(b))
		end
		local l2 = select(1, tools.call("buffer_list", { include_unlisted = true }))
		local set2 = ids_of(l2)
		ok("buffer_list include_unlisted omits .env", set2[env_buf] == nil)
		ok("buffer_list include_unlisted omits *.pem", set2[pem_buf] == nil)
		ok("buffer_list include_unlisted includes normal", set2[normal_buf] ~= nil)
		ok("buffer_list include_unlisted count filtered", l2.count == #l2.buffers)

		-- explicit buffer_id denials
		local _, err
		_, err = tools.call("buffer_info", { buffer_id = env_buf })
		ok("buffer_info denies excluded explicit id", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("buffer_read", { buffer_id = env_buf })
		ok("buffer_read denies excluded explicit id", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("buffer_search", { buffer_id = env_buf, query = "ENV_NEEDLE" })
		ok("buffer_search denies excluded explicit id", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))

		-- exclusion check precedes modifiable/modified/readonly in buffer_edit
		vim.bo[env_buf].modifiable = false
		vim.bo[env_buf].modified = true
		vim.bo[env_buf].readonly = true
		_, err = tools.call("buffer_edit", { buffer_id = env_buf, start_line = 1, end_line = 1, text = "HACKED", force = true })
		ok("buffer_edit denies excluded before other guards", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("buffer_edit", { buffer_id = env_buf, start_line = 1, end_line = 1, text = "HACKED" })
		ok("buffer_edit denies excluded without force", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		local env_lines = vim.api.nvim_buf_get_lines(env_buf, 0, -1, false)
		ok("buffer_edit leaves excluded buffer untouched", env_lines[1] == "API_KEY=env-secret-value", vim.inspect(env_lines))
		vim.bo[env_buf].modifiable = true
		vim.bo[env_buf].modified = false
		vim.bo[env_buf].readonly = false

		-- omitted buffer_id resolves to current buffer and is denied when excluded
		vim.api.nvim_set_current_buf(env_buf)
		_, err = tools.call("buffer_info", {})
		ok("buffer_info denies excluded current buffer", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("buffer_read", {})
		ok("buffer_read denies excluded current buffer", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("buffer_search", { query = "ENV_NEEDLE" })
		ok("buffer_search denies excluded current buffer", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("buffer_edit", { start_line = 1, end_line = 1, text = "HACKED" })
		ok("buffer_edit denies excluded current buffer", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		ok("excluded current buffer untouched", vim.api.nvim_buf_get_lines(env_buf, 0, 1, false)[1] == "API_KEY=env-secret-value")

		-- lsp tools deny excluded target buffer / explicit id
		_, err = tools.call("lsp_clients", { buffer_id = env_buf })
		ok("lsp_clients denies excluded explicit id", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("lsp_diagnostics", { buffer_id = env_buf })
		ok("lsp_diagnostics denies excluded explicit id", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("lsp_definition", { buffer_id = env_buf })
		ok("lsp_definition denies excluded target buffer", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("lsp_references", { buffer_id = env_buf })
		ok("lsp_references denies excluded target buffer", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))
		_, err = tools.call("lsp_hover", { buffer_id = env_buf })
		ok("lsp_hover denies excluded target buffer", err ~= nil and err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(err))

		-- stubbed LSP locations pointing at excluded paths are dropped
		vim.lsp.buf_request_sync = function()
			return { { result = {
				{ uri = "file://" .. env_path, range = { start = { line = 0, character = 0 } } },
				{ uri = "file://" .. normal_path, range = { start = { line = 0, character = 0 } } },
			} } }
		end
		local defs, derr = tools.call("lsp_definition", { buffer_id = normal_buf })
		restore_req()
		ok("lsp_definition drops excluded locations",
			derr == nil and defs.count == 1 and defs.definitions[1].path == normal_path,
			vim.inspect({ defs, derr }))
		ok("lsp_definition includes allowed source line",
			derr == nil and defs ~= nil and defs.definitions[1].text == "normal line one",
			vim.inspect({ defs, derr }))
		for _, loc in ipairs((defs or {}).definitions or {}) do
			ok("lsp_definition leaks no excluded path/text", not loc.path:match("%.env$") and not tostring(loc.text):match("env%-secret%-value"), vim.inspect(loc))
		end

		vim.lsp.buf_request_sync = function()
			return { { result = {
				{ uri = "file://" .. env_path, range = { start = { line = 0, character = 0 } } },
				{ uri = "file://" .. normal_path, range = { start = { line = 0, character = 0 } } },
			} } }
		end
		local refs2, rerr2 = tools.call("lsp_references", { buffer_id = normal_buf })
		restore_req()
		ok("lsp_references drops excluded locations",
			rerr2 == nil and refs2.count == 1 and refs2.references[1].path == normal_path,
			vim.inspect({ refs2, rerr2 }))
		ok("lsp_references includes allowed source line",
			rerr2 == nil and refs2 ~= nil and refs2.references[1].text == "normal line one",
			vim.inspect({ refs2, rerr2 }))

		-- wildcard URI must not resolve .env through vim.fn.bufnr pattern matching
		vim.lsp.buf_request_sync = function()
			return { { result = {
				{ uri = vim.uri_from_fname(excl_dir .. "/*"), range = { start = { line = 0, character = 0 } } },
			} } }
		end
		local wild, werr = tools.call("lsp_definition", { buffer_id = normal_buf })
		restore_req()
		local wild_loc = wild and wild.definitions and wild.definitions[1]
		local wild_text = wild_loc and tostring(wild_loc.text) or ""
		ok("lsp_definition wildcard path keeps exact path and no source text",
			werr == nil and wild ~= nil and wild.count == 1 and wild_loc ~= nil
				and wild_loc.path == excl_dir .. "/*" and wild_text == "",
			vim.inspect({ wild = wild, err = werr }))

		-- lsp_clients strips excluded attached buffers, stale ids, and excluded root_dir
		local orig_get_clients = vim.lsp.get_clients
		local clients_ok, clients_err = pcall(function()
			vim.lsp.get_clients = function()
				return {
					{
						id = 1, name = "fake1",
						config = { root_dir = pem_path, filetypes = { "lua" } },
						attached_buffers = { [env_buf] = true, [normal_buf] = true, [999999] = true },
					},
					{
						id = 2, name = "fake2",
						config = { root_dir = excl_dir, filetypes = { "lua" } },
						attached_buffers = { [pem_buf] = true },
					},
					{
						id = 3, name = "fake3",
						config = { root_dir = normal_path, filetypes = { "lua" } },
						attached_buffers = {},
					},
				}
			end
			local cres = select(1, tools.call("lsp_clients", {}))
			local by_id = {}
			for _, c in ipairs((cres or {}).clients or {}) do
				by_id[c.id] = c
			end
			ok("lsp_clients all mode keeps attached normal client, drops all-excluded client",
				cres ~= nil and cres.count == 2 and by_id[1] ~= nil and by_id[2] == nil and by_id[3] ~= nil,
				vim.inspect(cres))
			ok("lsp_clients filters excluded and stale attached buffers",
				by_id[1] ~= nil and #by_id[1].attached_buffers == 1 and by_id[1].attached_buffers[1] == normal_buf,
				vim.inspect(by_id[1]))
			ok("lsp_clients omits excluded root_dir",
				by_id[1] ~= nil and by_id[1].root_dir == nil and by_id[3] ~= nil and by_id[3].root_dir == normal_path,
				vim.inspect(cres))
			ok("lsp_clients inspect leaks no excluded path",
				not vim.inspect(cres):match("secret%.pem") and not vim.inspect(cres):match("%.env"),
				vim.inspect(cres))
		end)
		vim.lsp.get_clients = orig_get_clients
		if not clients_ok then
			error(clients_err)
		end

		-- diagnostics: excluded buffer's diagnostics omitted from all-buffers output
		vim.api.nvim_set_current_buf(normal_buf)
		vim.diagnostic.set(diag_ns, env_buf, {
			{ lnum = 0, col = 0, message = "ENV_SECRET_DIAG leak", severity = vim.diagnostic.severity.ERROR },
		}, {})
		vim.diagnostic.set(diag_ns, normal_buf, {
			{ lnum = 0, col = 0, message = "NORMAL_DIAG_VISIBLE", severity = vim.diagnostic.severity.WARN },
		}, {})
		local alld = select(1, tools.call("lsp_diagnostics", {}))
		local saw_env, saw_normal = false, false
		for _, d in ipairs(alld.diagnostics) do
			if tostring(d.path):match("%.env$") or tostring(d.message):match("ENV_SECRET_DIAG") then
				saw_env = true
			end
			if tostring(d.message):match("NORMAL_DIAG_VISIBLE") then
				saw_normal = true
			end
		end
		ok("lsp_diagnostics all-buffers omits excluded diagnostics", not saw_env, vim.inspect(alld))
		ok("lsp_diagnostics all-buffers keeps normal diagnostics", saw_normal, vim.inspect(alld))

		-- normal buffer still fully usable for list/read/edit/search
		local nres
		nres, err = tools.call("buffer_info", { buffer_id = normal_buf })
		ok("buffer_info normal buffer works", err == nil and nres ~= nil and nres.id == normal_buf, tostring(err))
		local zero_res, zero_err = tools.call("buffer_info", { buffer_id = 0 })
		ok("buffer_id 0 normalizes to current buffer", zero_err == nil and zero_res ~= nil and zero_res.id == normal_buf,
			tostring(zero_err) .. " " .. vim.inspect(zero_res))
		nres, err = tools.call("buffer_read", { buffer_id = normal_buf })
		ok("buffer_read normal buffer works", err == nil and nres ~= nil and nres.lines[1] == "normal line one", tostring(err))
		nres, err = tools.call("buffer_search", { buffer_id = normal_buf, query = "normal needle" })
		ok("buffer_search normal buffer works", err == nil and nres ~= nil and nres.count == 1, tostring(err))
		vim.bo[normal_buf].modified = false
		nres, err = tools.call("buffer_edit", { buffer_id = normal_buf, start_line = 2, end_line = 2, text = "edited needle line" })
		ok("buffer_edit normal buffer works",
			err == nil and vim.api.nvim_buf_get_lines(normal_buf, 1, 2, false)[1] == "edited needle line",
			tostring(err))

		-- direct option edits can add patterns but never remove the built-in .env baseline
		config_mod.options.exclude = { "*.pem", "secret.txt" }
		local l3 = select(1, tools.call("buffer_list", {}))
		local env_listed = false
		for _, b in ipairs(l3.buffers) do
			if b.id == env_buf then env_listed = true end
		end
		ok("baseline .env stays excluded after direct option edit", not env_listed, vim.inspect(l3))
		vim.api.nvim_set_current_buf(env_buf)
		local _, envread_err = tools.call("buffer_read", {})
		ok("baseline .env stays denied after direct option edit",
			envread_err ~= nil and envread_err:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(envread_err))
		vim.api.nvim_set_current_buf(normal_buf)

		config_mod.options.exclude = { "secret.txt" }
		local l4 = select(1, tools.call("buffer_list", {}))
		local pem_listed = false
		for _, b in ipairs(l4.buffers) do
			if b.id == pem_buf then pem_listed = true end
		end
		ok("removing *.pem pattern allows it immediately", pem_listed, vim.inspect(l4))
		local prem, premerr = tools.call("buffer_read", { buffer_id = pem_buf })
		ok("removing *.pem pattern allows read immediately",
			premerr == nil and prem ~= nil and prem.lines ~= nil and tostring(prem.lines[1]):match("pem%-secret") ~= nil,
			tostring(premerr) .. " " .. vim.inspect(prem))

		config_mod.options.exclude = { ".env", "*.pem", "secret.txt" }
		local l5 = select(1, tools.call("buffer_list", {}))
		local pem_listed2 = false
		for _, b in ipairs(l5.buffers) do
			if b.id == pem_buf then pem_listed2 = true end
		end
		ok("adding *.pem excludes immediately", not pem_listed2 and pem_buf ~= nil, vim.inspect(l5))
		local _, perr = tools.call("buffer_read", { buffer_id = pem_buf })
		ok("adding *.pem denies immediately", perr ~= nil and perr:find(EXCLUDED_MSG, 1, true) ~= nil, tostring(perr))
	end)
	cleanup_bufs()
	if not section_ok then
		error(section_err)
	end
end)
restore_saved_cfg()
if not excl_section_ok then
	fail("path exclusion section", excl_section_err)
end
clear_tools_loaded()
require("nvimcp.tools").list()

-- stale sessions shards (dead socket) are pruned on next start; own shard
-- survives the stop/start cycle (per-pid files: no shared read-modify-write)
local shard = server.sessions_path()
local sdir = server.sessions_dir()
stale_shard_path = sdir .. "/stale-" .. tostring(vim.fn.getpid()) .. ".json"
local okdec, sdata = pcall(vim.json.decode, table.concat(vim.fn.readfile(shard), "\n"))
if okdec and type(sdata) == "table" and vim.fn.isdirectory(sdir) == 1 then
	local prune_ok, prune_err = pcall(function()
		local fh, ferr = vim.uv.fs_open(stale_shard_path, "w", 384)
		if not fh then
			error("could not create stale shard: " .. tostring(ferr))
		end
		stale_shard_created = true
		local _, werr = vim.uv.fs_write(fh, vim.json.encode({ ["999999999999"] = { pid = 999999999999, socket = "/nonexistent-nvimcp-test.sock", cwd = "/tmp", config = "/tmp" } }) .. "\n")
		vim.uv.fs_close(fh)
		if werr then
			error("could not write stale shard: " .. tostring(werr))
		end
		nvimcp.stop()
		nvimcp.start()
		ok("stale sessions shard pruned", vim.uv.fs_stat(stale_shard_path) == nil, stale_shard_path)
		local okdec2, after = pcall(vim.json.decode, table.concat(vim.fn.readfile(server.sessions_path()), "\n"))
		ok("own sessions entry kept", okdec2 and after[tostring(vim.fn.getpid())] ~= nil, vim.inspect(after))
		ok("sessions tmp file cleaned", vim.uv.fs_stat(server.sessions_path() .. "." .. vim.fn.getpid() .. ".tmp") == nil)
	end)
	if not prune_ok then
		fail("prune setup", prune_err)
	end
else
	fail("prune setup", "could not read sessions shard")
end

-- rpc on a stopped server reports "not started" without burning rate slots
require("nvimcp.config").options.rate_limit = { calls = 2, window = 1 }
nvimcp.stop()
res = server.rpc("call_tool", { name = "buffer_list" })
ok("stopped rpc reports not started", res.error ~= nil and res.error:match("not started") ~= nil, vim.inspect(res))
nvimcp.start()
local r1 = server.rpc("call_tool", { name = "buffer_list" })
local r2 = server.rpc("call_tool", { name = "buffer_list" })
local r3 = server.rpc("call_tool", { name = "buffer_list" })
ok("stopped calls do not burn rate slots", r1.error == nil and r2.error == nil and r3.error ~= nil, vim.inspect({ r1.error, r2.error, r3.error }))
require("nvimcp.config").options.rate_limit = { calls = 10, window = 5 }

-- status pane: q must close the floating window
if not vim.api.nvim_get_commands({})["NvimcpStatus"] then
	vim.cmd("source " .. root .. "/plugin/nvimcp.lua")
end
vim.cmd("NvimcpStatus")
local status_win = vim.api.nvim_get_current_win()
vim.api.nvim_feedkeys("q", "mx", false)
vim.cmd("redraw")
ok("status pane q closes window", not vim.api.nvim_win_is_valid(status_win))

ok("stop", nvimcp.stop() and not nvimcp.is_running())
ok("socket removed", vim.uv.fs_stat(sock) == nil)

local clean_ok, clean_errs = cleanup()
ok("isolated temp state cleaned", clean_ok and (temp_root_created ~= true or vim.uv.fs_stat(temp_root) == nil), vim.inspect(clean_errs))
pcall(vim.api.nvim_del_augroup_by_name, cleanup_group)

if n_fail > 0 then
	vim.notify(("nvimcp tests: %d failures"):format(n_fail), vim.log.levels.ERROR)
	os.exit(1)
end
vim.notify("nvimcp tests: all passed", vim.log.levels.INFO)
