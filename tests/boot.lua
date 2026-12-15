local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

-- optional dev checkout of nvimterminals so the term_* registration path is
-- exercised by every proxy e2e run
local tpath = os.getenv("NVIMTERMINALS_PATH")
if tpath and tpath ~= "" then
	if vim.fn.isdirectory(tpath) == 1 then
		vim.opt.rtp:append(tpath)
	else
		error("NVIMTERMINALS_PATH is set but is not a directory: " .. tpath)
	end
end

-- The e2e shell scripts point this at a unique temp directory so handshake
-- artifacts never collide (or leak into the repo); a manual invocation still
-- defaults to tests/ with the same .stop handshake.
local boot_dir = os.getenv("NVIMCP_BOOT_DIR")
if not boot_dir or boot_dir == "" then
	boot_dir = root .. "/tests"
end
if vim.fn.isdirectory(boot_dir) == 0 then
	local made = vim.fn.mkdir(boot_dir, "p")
	if made == 0 and vim.fn.isdirectory(boot_dir) == 0 then
		error("cannot create boot handshake directory: " .. boot_dir)
	end
end
local sock_file = boot_dir .. "/.boot.sock"
local pid_file = boot_dir .. "/.boot.pid"
local stop_file = boot_dir .. "/.stop"

-- Register the boot session with cwd = tests/ so that default-discovery e2e
-- runs (exact match from tests/, ancestor match from tests/sub) deterministically
-- resolve to this fixture nvim even when the user's own live sessions are running.
vim.cmd("cd " .. vim.fn.fnameescape(root .. "/tests"))

local nvimcp = require("nvimcp")
nvimcp.setup({
	autostart = false,
	rate_limit = { calls = 100, window = 5 },
	terminals = { enabled = true },
})
assert(nvimcp.start(), "start failed")

local sock = require("nvimcp.server").socket_path()

local buf = vim.api.nvim_create_buf(true, false)
local token = os.getenv("NVIMCP_E2E_FIXTURE_TOKEN") or ""
local marker = token ~= "" and ("nvimcp-e2e-fixture: " .. token) or "nvimcp-e2e-fixture"
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "original line one", "original line two", marker })
vim.api.nvim_set_current_buf(buf)
vim.bo[buf].modified = false

local function write_atomic(path, data)
	local tmp = path .. ".tmp"
	local fh, ferr = io.open(tmp, "wb")
	if not fh then
		error("cannot write boot handshake file " .. tmp .. ": " .. tostring(ferr))
	end
	local okw, werr = fh:write(data)
	fh:close()
	if not okw then
		os.remove(tmp)
		error("cannot write boot handshake file " .. tmp .. ": " .. tostring(werr))
	end
	local okr, rerr = vim.uv.fs_rename(tmp, path)
	if not okr then
		os.remove(tmp)
		error("cannot publish boot handshake file " .. path .. ": " .. tostring(rerr))
	end
end

-- Publish pid before socket (each atomically) so a reader that sees the
-- socket is guaranteed to see a complete pid file too.
write_atomic(pid_file, tostring(vim.fn.getpid()))
write_atomic(sock_file, sock)

-- Bounded lifetime + parent-liveness watchdog: a SIGKILLed harness or timed-out
-- CI job must not leave a headless fixture nvim running forever. Normal runs
-- still exit via the .stop handshake.
local parent_pid = vim.uv.os_getppid()
local max_seconds = tonumber(os.getenv("NVIMCP_BOOT_MAX_SECONDS") or "")
if not max_seconds or max_seconds <= 0 then
	max_seconds = 300
end
local started_ns = vim.uv.hrtime()
local exit_reason = "stop"
while vim.fn.filereadable(stop_file) == 0 do
	if parent_pid <= 1 or not vim.uv.kill(parent_pid, 0) then
		exit_reason = "parent exited"
		break
	end
	if (vim.uv.hrtime() - started_ns) >= max_seconds * 1e9 then
		exit_reason = "lifetime exceeded"
		break
	end
	vim.wait(200)
end
if exit_reason ~= "stop" then
	io.stderr:write(("nvimcp boot fixture exiting: %s (parent %d, max %ds)\n"):format(exit_reason, parent_pid, max_seconds))
end
vim.fn.delete(stop_file)
vim.fn.delete(sock_file)
vim.fn.delete(pid_file)
