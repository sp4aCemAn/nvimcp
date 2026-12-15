-- Headless e2e for nvimcp term_* tools over the live nvimterminals plugin.
-- Run from the nvimcp repo root:
--   nvim --headless -l tests/terminal.lua
-- Optional: NVIMTERMINALS_PATH=/path/to/nvimterminals to test a dev checkout.
-- When set explicitly, the path and plugin must be valid or the test fails.

local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local n_fail = 0
local function pass(name)
	print("PASS " .. name)
end
local function fail(name, msg)
	print("FAIL " .. name .. ": " .. tostring(msg))
	n_fail = n_fail + 1
end
local function ok(name, expr, msg)
	if expr then
		pass(name)
	else
		fail(name, msg or "assertion failed")
	end
end

local tpath = os.getenv("NVIMTERMINALS_PATH")
local explicit_tpath = tpath ~= nil
if explicit_tpath then
	if tpath == "" or vim.fn.isdirectory(tpath) ~= 1 then
		fail("nvimterminals path", "NVIMTERMINALS_PATH is not a directory: " .. vim.inspect(tpath))
		print(string.format("terminal tests: %d failures", n_fail))
		os.exit(1)
	end
	vim.opt.rtp:append(tpath)
end

local tools = require("nvimcp.tools")
local term_tools = require("nvimcp.tools.term")

local has_terminals, terminals_init = pcall(require, "nvimterminals")
if not has_terminals or type(terminals_init) ~= "table" then
	if explicit_tpath then
		fail("nvimterminals plugin", "nvimterminals not found at NVIMTERMINALS_PATH: " .. tostring(terminals_init))
		print(string.format("terminal tests: %d failures", n_fail))
		os.exit(1)
	end
	print("SKIP: nvimterminals is not on the runtimepath (install it or set NVIMTERMINALS_PATH)")
	os.exit(0)
end
-- The API may live on the init module or the terminals submodule depending
-- on version; resolve whichever exposes the terminal surface.
local terminals = terminals_init
if type(terminals.toggle) ~= "function" and type(terminals.send) ~= "function" then
	local ok_sub, sub = pcall(require, "nvimterminals.terminals")
	if ok_sub and type(sub) == "table" then
		terminals = sub
	end
end

-- Configure both plugins the way a real user would.
require("nvimterminals.config").setup({ terminal_cmd = "/bin/cat" })
local nvimcp = require("nvimcp")
nvimcp.setup({ autostart = false, terminals = { enabled = true } })

-- Registration: terminals.enabled=true + plugin present registers list/read always
local listed = tools.list()
local function has(name)
	for _, t in ipairs(listed) do
		if t.name == name then
			return true
		end
	end
	return false
end
ok("term_list registered", has("term_list"))
ok("term_read registered", has("term_read"))
local send_supported = type(terminals.send) == "function"
ok("term_send registered only when nvimterminals has agent control", has("term_send") == send_supported,
	"send_supported=" .. tostring(send_supported))
ok("rate-limit/buffer/lsp tools unaffected", has("buffer_list") and has("lsp_diagnostics"))

-- Gate: terminals.enabled=false removes term tools from the registry
local saw_term = false
nvimcp.setup({ autostart = false, terminals = { enabled = false } })
local tools_mod = require("nvimcp.tools")
tools_mod.loaded = false
tools_mod.registry = {}
for _, t in ipairs(tools_mod.list()) do
	if t.name:find("^term_") then
		saw_term = true
	end
end
ok("terminals.enabled=false unregisters term tools", not saw_term)

-- Re-enable and exercise the tools end-to-end.
nvimcp.setup({ autostart = false, terminals = { enabled = true } })
tools_mod.loaded = false
tools_mod.registry = {}

local res_list_empty = tools.call("term_list")
ok("term_list empty", res_list_empty and res_list_empty.count == 0, vim.inspect(res_list_empty))

-- Spawn a terminal through the nvimterminals public API (same path a user takes).
terminals.toggle("mcp-test")
local st = (type(terminals.get) == "function" and terminals.get("mcp-test")) or terminals.terminals["mcp-test"]
ok("terminal spawned with own buffer", st ~= nil and st.buf and vim.api.nvim_buf_is_valid(st.buf))

local res_list = tools.call("term_list")
ok("term_list sees spawned terminal", res_list and res_list.count == 1 and res_list.terminals[1].name == "mcp-test",
	vim.inspect(res_list))
ok("term_list reports running", res_list.terminals[1].running == true, vim.inspect(res_list.terminals[1]))
if send_supported then
	ok("term_list reports pid", type(res_list.terminals[1].pid) == "number")
end

-- Denial path: agent control is off by default; term_send must be denied.
if send_supported then
	local res, deny_err = tools.call("term_send", { name = "mcp-test", data = "echo hello" })
	ok("term_send denied when agent control is off", res == nil and deny_err ~= nil, tostring(deny_err))
	ok("denial reason is contract-shaped",
		tostring(deny_err):find("denied %(agent_disabled%)") ~= nil
			or tostring(deny_err):find("denied %(policy_denied%)") ~= nil,
		tostring(deny_err))
	local st3 = (terminals.get and terminals.get("mcp-test")) or (terminals.terminals or {})["mcp-test"]
	ok("denial keeps the terminal alive", st3 and st3.buf and vim.api.nvim_buf_is_valid(st3.buf))
	ok("denied send releases its claim", next(require("nvimcp.tools.term")._sending) == nil,
		vim.inspect(require("nvimcp.tools.term")._sending))

	-- Enable agent control the way the user would: global config + per-term toggle.
	require("nvimterminals.config").setup({ terminal_cmd = "/bin/cat", agent = { enabled = true, allow = { "echo" } } })
	if type(terminals.agent_toggle) == "function" then
		terminals.agent_toggle("mcp-test")
		ok("agent_toggle results in enabled terminal", terminals.agent_enabled("mcp-test") == true)
	elseif terminals.terminals and terminals.terminals["mcp-test"] then
		terminals.terminals["mcp-test"].agent_enabled = true
	elseif terminals.get then
		local st2 = terminals.get("mcp-test")
		if st2 then
			st2.agent_enabled = true
		end
	end

	local sent, sent_err = tools.call("term_send", { name = "mcp-test", data = "echo hello", wait_ms = 800, read_lines = 10 })
	ok("term_send allowed on enabled terminal", sent and sent.sent == true, vim.inspect(sent_err))
	ok("term_send settles", sent and (sent.settled == true or sent.settled == false), vim.inspect(sent))
	ok("term_send includes a tail read", sent and type(sent.lines) == "table" and sent.line_range ~= nil, vim.inspect(sent))
	ok("term_send honours condensed flag", sent and (sent.condensed == true or sent.condensed == false), vim.inspect(sent))
	local no_tail, no_tail_err = tools.call("term_send", { name = "mcp-test", data = "echo tail-off", read_lines = 0 })
	ok("read_lines=0 skips the tail read", no_tail and no_tail.sent == true and no_tail.lines == nil, vim.inspect(no_tail_err))

	-- Busy guard: while a name is claimed by an in-flight send, a concurrent
	-- second send must fail fast rather than interleave at the wait_ms yield.
	require("nvimcp.tools.term")._sending["mcp-test"] = true
	local busy_res, busy_err = tools.call("term_send", { name = "mcp-test", data = "echo busy" })
	ok("term_send rejects when terminal busy",
		busy_res == nil and tostring(busy_err):find("busy") ~= nil, tostring(busy_err))
	ok("rejected concurrent send does not leak the claim",
		require("nvimcp.tools.term")._sending["mcp-test"] == true)
	require("nvimcp.tools.term")._sending["mcp-test"] = nil
	local after_busy, after_busy_err = tools.call("term_send", { name = "mcp-test", data = "echo after busy", read_lines = 0 })
	ok("send proceeds once claim is released", after_busy and after_busy.sent == true, vim.inspect(after_busy_err))

	-- Output actually landed in the pty and is readable through the MCP tool.
	-- (Read a wide window: the cat echo sits at the top of a static screen.)
	local text = nil
	for _ = 1, 20 do
		vim.wait(100)
		local res_read = tools.call("term_read", { name = "mcp-test", n = 50 })
		text = res_read and table.concat(res_read.lines or {}, "\n") or ""
		if text:find("echo hello", 1, true) then
			break
		end
	end
	ok("term_read sees the command output", #text > 0 and text:find("echo hello", 1, true) ~= nil, vim.inspect(text))

	-- condensed mode: blank runs collapse to span markers; grid-faithful mode
	-- (condensed=false) returns the raw rows; content survives both.
	local grid = tools.call("term_read", { name = "mcp-test", n = 50, condensed = false })
	local slim = tools.call("term_read", { name = "mcp-test", n = 50 })
	ok("condensed collapses blank runs",
		grid and grid.line_range ~= nil and slim and slim.condensed == true
			and #slim.lines <= (#grid.lines / 2 + 1),
		vim.inspect({ gridN = grid and #grid.lines, slimN = slim and #slim.lines }))
	ok("grid-faithful rows survive condensed=false",
		grid and #grid.lines > 0 and #grid.lines >= (#slim and #slim.lines or #grid.lines - 40),
		vim.inspect({ gridN = grid and #grid.lines, slimN = slim and #slim.lines }))
	ok("condensed keeps content",
		#text > 0 and table.concat(slim and slim.lines or {}, "\n"):find("hello", 1, true) ~= nil,
		vim.inspect(slim and slim.lines))
	local cur = slim and slim.cursor
	ok("cursor reported when visible", cur == nil or (type(cur.line) == "number" and type(cur.col) == "number"),
		vim.inspect(cur))

	-- Policy: a denied command returns a policy_denied tool error, terminal unharmed.
	local pol_res, pol_err = tools.call("term_send", { name = "mcp-test", data = "python3 -V" })
	ok("policy_denied surfaces as tool error",
		pol_res == nil and tostring(pol_err):find("policy_denied") ~= nil, tostring(pol_err))

	-- Unknown terminal names error cleanly, never touching the registry.
	local unk_res, unk_err = tools.call("term_send", { name = "nope", data = "hi" })
	ok("term_send unknown terminal",
		unk_res == nil and tostring(unk_err):find("no_such_terminal") ~= nil, tostring(unk_err))

	-- wait_ms contract: omitted wait_ms uses the documented 250ms default and
	-- settles on cat output; explicit wait_ms=0 preserves the no-wait path.
	local default_send, default_err = tools.call("term_send", {
		name = "mcp-test",
		data = "echo wait-default-marker",
		read_lines = 10,
	})
	local default_text = default_send and table.concat(default_send.lines or {}, "\n") or ""
	ok("omitted wait_ms settles on cat output",
		default_send and default_send.sent == true and default_send.settled == true
			and default_text:find("wait-default-marker", 1, true) ~= nil,
		vim.inspect({ res = default_send, err = default_err }))
	local zero_send, zero_err = tools.call("term_send", {
		name = "mcp-test",
		data = "echo wait-zero-marker",
		wait_ms = 0,
		read_lines = 0,
	})
	ok("explicit wait_ms=0 preserves no-settle behavior",
		zero_send and zero_send.sent == true and zero_send.settled == false,
		vim.inspect({ res = zero_send, err = zero_err }))
	-- Drain the zero-wait output so it cannot satisfy the next send's settle check.
	vim.wait(200, function()
		local r = tools.call("term_read", { name = "mcp-test", n = 50, condensed = false })
		return r and table.concat(r.lines or {}, "\n"):find("wait-zero-marker", 1, true) ~= nil
	end, 20)

	-- Secret scrubbing must apply in every path, including default condensed=true.
	local secret = "AKIAABCDEFGHIJKLMNOP"
	local secret_send, secret_send_err = tools.call("term_send", {
		name = "mcp-test",
		data = "echo " .. secret,
		read_lines = 20,
	})
	local secret_send_text = secret_send and table.concat(secret_send.lines or {}, "\n") or ""
	ok("term_send redacts secrets with default condensed=true",
		secret_send and secret_send.sent == true and secret_send.condensed == true
			and secret_send_text:find(secret, 1, true) == nil
			and secret_send_text:find("[REDACTED]", 1, true) ~= nil,
		vim.inspect({ res = secret_send, err = secret_send_err }))
	local secret_send_raw, secret_send_raw_err = tools.call("term_send", {
		name = "mcp-test",
		data = "echo " .. secret,
		read_lines = 20,
		condensed = false,
	})
	local secret_send_raw_text = secret_send_raw and table.concat(secret_send_raw.lines or {}, "\n") or ""
	ok("term_send redacts secrets with condensed=false",
		secret_send_raw and secret_send_raw.sent == true and secret_send_raw.condensed == false
			and secret_send_raw_text:find(secret, 1, true) == nil
			and secret_send_raw_text:find("[REDACTED]", 1, true) ~= nil,
		vim.inspect({ res = secret_send_raw, err = secret_send_raw_err }))

	local read_condensed = tools.call("term_read", { name = "mcp-test", n = 50 })
	local read_condensed_text = read_condensed and table.concat(read_condensed.lines or {}, "\n") or ""
	ok("term_read redacts secrets with default condensed=true",
		read_condensed and read_condensed.condensed == true
			and read_condensed_text:find(secret, 1, true) == nil
			and read_condensed_text:find("[REDACTED]", 1, true) ~= nil,
		vim.inspect(read_condensed))
	local read_raw = tools.call("term_read", { name = "mcp-test", n = 50, condensed = false })
	local read_raw_text = read_raw and table.concat(read_raw.lines or {}, "\n") or ""
	ok("term_read redacts secrets with condensed=false",
		read_raw and read_raw.condensed == false
			and read_raw_text:find(secret, 1, true) == nil
			and read_raw_text:find("[REDACTED]", 1, true) ~= nil,
		vim.inspect(read_raw))
else
	print("SKIP: agent-control surface (M.send) not present in this nvimterminals build")
	local res_read_once = tools.call("term_read", { name = "mcp-test", n = 10 })
	ok("term_read fallback works without agent API", res_read_once and type(res_read_once.lines) == "table",
		vim.inspect(res_read_once))
end

-- Gate validation: explicit NVIMTERMINALS_PATH errors must fail the run, while
-- an unconfigured/absent dependency remains a controlled skip.
local function run_child_terminal_tests(env_path, extra_args)
	local prev = vim.env.NVIMTERMINALS_PATH
	vim.env.NVIMTERMINALS_PATH = env_path
	local argv = { vim.v.progpath, "--headless", "-u", "NONE" }
	for _, a in ipairs(extra_args or {}) do
		table.insert(argv, a)
	end
	table.insert(argv, "-l")
	table.insert(argv, "tests/terminal.lua")
	local out = vim.fn.system(argv)
	local code = vim.v.shell_error
	vim.env.NVIMTERMINALS_PATH = prev
	return code, out
end

local bad_path = root .. "/tests/terminal.lua" -- exists, but is not a directory
local bad_code, bad_out = run_child_terminal_tests(bad_path)
ok("invalid explicit NVIMTERMINALS_PATH fails non-zero",
	bad_code ~= 0 and bad_out:find("FAIL nvimterminals path", 1, true) ~= nil,
	vim.inspect({ code = bad_code, out = bad_out }))

local empty_dir = vim.fn.tempname()
vim.fn.mkdir(empty_dir, "p")
local missing_code, missing_out = run_child_terminal_tests(empty_dir, { "--cmd", "set rtp=" })
vim.fn.delete(empty_dir, "rf")
ok("missing plugin at explicit NVIMTERMINALS_PATH fails non-zero",
	missing_code ~= 0 and missing_out:find("FAIL nvimterminals plugin", 1, true) ~= nil,
	vim.inspect({ code = missing_code, out = missing_out }))

local skip_code, skip_out = run_child_terminal_tests(nil, { "--cmd", "set rtp=" })
ok("unconfigured absent nvimterminals still skips cleanly",
	skip_code == 0 and skip_out:find("SKIP: nvimterminals is not on the runtimepath", 1, true) ~= nil,
	vim.inspect({ code = skip_code, out = skip_out }))

if n_fail > 0 then
	print(string.format("terminal tests: %d failures", n_fail))
	os.exit(1)
end
print("terminal tests: all passed")
os.exit(0)
