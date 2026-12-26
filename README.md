# nvimcp

MCP (Model Context Protocol) server for Neovim, shipped as a Neovim plugin.
Exposes your live nvim session — buffers and LSP state — to any MCP client
(opencode, Claude Code, Claude Desktop, Cursor, ...).

Design: all tool logic lives inside the nvim session as a Lua plugin; a thin
zero-dependency stdio proxy bridges any MCP client to it over Neovim's own
RPC socket. No `eval`-style escape hatch — clients call named, fixed tools
with JSON arguments only.

## Status

**Current release:** the in-nvim server with buffer/LSP tools, the
zero-dependency stdio proxy that lets any MCP client (opencode, Claude Code,
Claude Desktop, Cursor, ...) drive a live nvim session, and opt-in terminal
integration via [nvimterminals](https://github.com/sp4aCemAn/nvimterminals)
(`term_list` / `term_read` / `term_send`) with agent control and command
policy owned entirely by nvimterminals. The session registry, proxy discovery,
rate limiting, and terminal sends are built for many live nvim sessions with
several agents attached at once.

## Requirements

- Neovim 0.12+
- Python 3.8+ (only for the stdio proxy; the nvim plugin itself needs nothing else)

## Install

With lazy.nvim:

```lua
{
	"sp4aCemAn/nvimcp",
	config = function()
		require("nvimcp").setup({})
	end,
}
```

By default the server starts automatically (`autostart = true`).

## Commands

- `:NvimcpStart` — start the server
- `:NvimcpStop` — stop it
- `:NvimcpStatus` — floating status pane (when running: socket path and session shard; proxy path; tool list)

## Connecting MCP clients

    MCP client <— stdio (line-delimited JSON-RPC) —> nvimcp-proxy
              <— unix socket (msgpack-RPC) —> live nvim —> nvimcp tools

`proxy/nvimcp-proxy.py` (Python stdlib only) finds your nvim session
automatically: `--socket` wins; else `--pid` picks from the session registry; else
**terminal ancestry** — an agent launched inside one of this session's
terminals (any process descendant of that nvim) belongs to that session, even
if the agent's shell cd'ed to a different directory; else `$NVIM` when it names
a live registered nvim session (the address carries the nvim pid); else the
session whose nvim cwd matches the directory the client was launched from, or
the closest **ancestor** of it (nvim at the repo root, client in a subdir — a
session in a child directory is never treated as related); when several live
sessions share the exact client cwd the most recently registered one is
chosen, while equal-registration-time exact ties and equally related ancestor
ties are refused rather than guessed, so pin with `--pid`/`--socket`. With no
related session left, with several live sessions it connects only to a session
whose nvimcp config set `fallback_recent = true` (warned; strict refusal
otherwise), or to the sole live session when that's the only one. A heuristic
binding (ancestor, fallback, or sole session) is replaced on a later tool call
once idle if an exact-cwd session registers for the client directory; an
existing exact-cwd binding is likewise replaced when a newer exact-cwd session
registers, and otherwise kept. Pid ancestry and `$NVIM` ownership always take
primacy over cwd matches: a cwd/heuristic binding upgrades once an ancestry or
`$NVIM`-owned session becomes available.
Entries left behind by crashed
nvim sessions are detected by pid and ignored. The registry is sharded per
session: every nvim session publishes exactly one file,
`$XDG_RUNTIME_DIR/nvimcp/sessions/<pid>.json` — a writer never touches
another session's entry, so concurrent sessions cannot clobber each other's
registrations (the old shared `sessions.json` read-modify-write could, which
silently hid live sessions from discovery). The proxy reads shards plus any
legacy `sessions.json`, so sessions started before the shard change stay
discoverable until they restart; on macOS (where `XDG_RUNTIME_DIR` is
unset) it scans `<TMPDIR>/nvim.*/<random>/nvimcp`
instead, since nvim's per-process runtime directory is not a stable path
there. It connects lazily on the first tool
request, so nvim can be started before or after the client, and it reconnects
if you restart nvim mid-session. If no session exists yet, requests park and
discovery is retried for up to `--wait` seconds (default 10) before an error
is reported — so a client started while nvim is still booting does not fail.

Your client config needs the proxy's absolute path — where that lives depends
on your plugin manager, so don't guess: run `:NvimcpStatus` in nvim and copy
the `proxy:` line (or `:lua print(require("nvimcp").proxy_path())`). Client
configs don't expand `~` or env vars, so paste the real absolute path. With
lazy.nvim it is typically
`/home/you/.local/share/nvim/lazy/nvimcp/proxy/nvimcp-proxy.py`
(macOS: `/Users/you/.local/share/nvim/lazy/nvimcp/proxy/nvimcp-proxy.py`).

opencode — `opencode.json`:

```json
{
  "mcp": {
    "nvimcp": {
      "type": "local",
      "command": [
        "python3",
        "/home/you/.local/share/nvim/lazy/nvimcp/proxy/nvimcp-proxy.py"
      ],
      "enabled": true
    }
  }
}
```

Claude Code:

```sh
claude mcp add nvimcp -- python3 /home/you/.local/share/nvim/lazy/nvimcp/proxy/nvimcp-proxy.py
```

GitHub Copilot CLI (`~/.copilot/mcp-config.json`):

```json
{
  "mcpServers": {
    "nvimcp": {
      "type": "local",
      "command": "python3",
      "args": [
        "/Users/you/.local/share/nvim/lazy/nvimcp/proxy/nvimcp-proxy.py"
      ],
      "tools": ["*"]
    }
  }
}
```

Any MCP client that spawns a local stdio server works the same way; the proxy
is agent-agnostic.

Claude Desktop (`claude_desktop_config.json`) and Cursor (`~/.cursor/mcp.json`):

```json
{
  "mcpServers": {
    "nvimcp": {
      "command": "python3",
      "args": ["/home/you/.local/share/nvim/lazy/nvimcp/proxy/nvimcp-proxy.py"]
    }
  }
}
```

Multiple nvim sessions? Pin one with `--pid <pid>` (see `:NvimcpStatus` or the
sessions directory) or `--socket <path>`. The rate budget is per nvim session,
shared by every agent attached to it — agents can be chatty, so tune
`rate_limit` up or disable it when many agents pair with one session.
Debugging: run the proxy directly with `--debug` and paste JSON lines into it.

### MCP interface

The server's initialize instructions describe the intended workflow. In
code-mode clients that namespace MCP tools (for example OpenCode), tools are
called as `tools.nvimcp.<tool_name>({...})` (for example
`tools.nvimcp.buffer_list({})`). nvimcp exposes live editor state,
not the filesystem: there is no `list_files` tool — use your normal filesystem
tools for files on disk. Call `buffer_list` first to get a `buffer_id`. An
unknown tool name returns an error listing the available tools.

## Config

```lua
require("nvimcp").setup({})
-- defaults:
{
	autostart = true,            -- start server on load
	start_if = nil,              -- function():boolean to suppress autostart
	socket_dir = nil,            -- default: $XDG_RUNTIME_DIR-equivalent (stdpath("run"))/nvimcp
	write_sessions = true,       -- maintain session registry shards (sessions/<pid>.json) for client discovery
	fallback_recent = false,     -- agents opened anywhere may reach THIS session when no
	                             -- cwd/ancestor/terminal-ancestry/$NVIM match exists (see
	                             -- Connecting MCP clients)
	rate_limit = { calls = 60, window = 5 }, -- allowed tool calls per window (seconds),
	                             -- per nvim session across all attached agents; denied calls
	                             -- don't consume the budget (retries can't extend a lockout); nil disables
	max_output_lines = 500,      -- cap on line output from buffer_read/term_read/term_send
	allow_edit = true,           -- register buffer_edit on first registry load; false = read-only server (restart to change)
	disable = {},                -- tool names to unregister, e.g. { "buffer_edit" }
	exclude = { ".env" },        -- filenames/paths/globs hidden and denied by buffer/LSP tools (see Security)
	terminals = {                -- opt-in — policy lives in nvimterminals
		enabled = false,
		approve = true,
	},
}
```

Proof-vault mode (read-only, for untrusted codebases; start nvim with this):

```lua
{ allow_edit = false }
```

Path exclusions (`exclude`) are additive: the built-in `.env` entry always
stays, and your entries are appended and deduped (invalid entries are warned
about and ignored). For example:

```lua
require("nvimcp").setup({
	exclude = { ".env", ".env.*", "*.pem", "secrets.json", "private/**" },
})
```

Entries match against a buffer's basename and full normalized path. Globs
support `*`, `**`, `?`, `[...]`, and `{a,b}` via Neovim's glob matcher; exact
strings match the basename, full path, or a `/` path suffix (`secrets/key.txt`);
`~` and trailing slashes are normalized; matching is case-insensitive on
macOS/Windows; symlinks are checked via their realpath. Excluded buffers are
hidden from `buffer_list` and denied by the other buffer tools, and excluded
locations/diagnostics are filtered out of LSP outputs (see Security).

## Tools

Buffers:

- `buffer_list` — loaded buffers (id, name, filetype, modified, buftype);
  buffers matching `exclude` are omitted
- `buffer_info` — detailed info for a buffer incl. cursor and diagnostics counts
- `buffer_read` — read lines (ranged); line content always scrubbed and capped by `max_output_lines`
- `buffer_edit` — replace a line range; refuses modified or readonly buffers
  unless `force=true`, never touches non-modifiable buffers; `end_line` may
  exceed the line count to append
- `buffer_search` — literal string search (or Lua pattern with `regex=true`);
  caps at 200 matches, `truncated=true` means there may be more

Excluded buffers are denied by `buffer_info`, `buffer_read`, `buffer_search`,
and `buffer_edit` (see Security).

LSP:

- `lsp_clients` — clients attached to a buffer
- `lsp_diagnostics` — diagnostics for a buffer or all buffers (sorted by
  path/line); `severity_max` narrows results (1=errors only, 2=+warnings,
  3=+info, 4=+hints default)
- `lsp_definition` / `lsp_references` / `lsp_hover` — position-based LSP requests
  (default to the cursor position of the target buffer, so editor state can
  steer the AI's queries)

Terminals (opt-in, requires the
[nvimterminals](https://github.com/sp4aCemAn/nvimterminals) plugin with its
agent-control API):

- `term_list` — named terminals (name, running/dead, pid, exit code, agent
  permission, line count); `include_dead: true` adds exited terminals, which
  keep their scrollback
- `term_read` — read a terminal's scrollback: last `n` lines by default
  (`n` defaults to `max_output_lines`), or a `[start_line, start_line+n)`
  window with `start_line` (scrubbed + capped like `buffer_read`); `condensed`
  (default true) collapses long blank runs into row-span markers — pass
  `condensed=false` for the raw grid rows; read-only, always available, works
  on running and exited terminals
- `term_send` — send a line of input to a terminal; **authorization lives
  entirely in nvimterminals**: the terminal needs agent control enabled
  (`:TermAgent`) and its command policy (`:TermPolicy`) must allow the line
  (deny rules win, `*` allows all, empty policy denies everything). Denials
  come back as tool errors carrying the reason string verbatim.
  - `wait_ms` (default 250) makes the send settle before returning: the
    tool call yields into nvim's event loop until the terminal buffer commits
    output anywhere (fresh shells paint at the top of the screen, so a
    tail-only check would miss it), then reads back a small tail
  - `read_lines` (default 25) includes the output in the result itself:
    `settled` (did output arrive inside the window), `lines` (scrubbed;
    `condensed` defaults to true and collapses long blank runs — pass
    `condensed=false` for raw grid rows), `line_range` where it landed, and
    `read_from` (`end` or `start`); a long-running command returns
    `settled: false` — re-read later with `term_read`; `read_lines: 0` skips
    the read entirely
  - one send at a time per terminal: the call claims the terminal for the
    duration of send + settle + read, so a second agent sending to the same
    name while the first is mid-flight gets a fast `busy` tool error instead
    of interleaving output — retry shortly; reads and other terminals are
    unaffected, and denials/failures release the claim immediately
- the three tools register when `terminals.enabled = true` and nvimterminals
  is loaded; `term_send` additionally requires the agent-control API,
  `term_read`/`term_list` work with older builds too

## Security

- Communication happens over a user-owned Unix socket at
  `stdpath("run")/nvimcp/nvimcp-<pid>.sock` (mode 600) — on Linux
  that resolves to `$XDG_RUNTIME_DIR/nvimcp/...`, on macOS to
  `<TMPDIR>/nvim.<user>/<random>/nvimcp/...`. No TCP listening.
- The session registry lives next to the socket: `stdpath("run")/nvimcp/sessions/`
  (dir mode 700) holding one 600-mode shard per session with pid, socket path,
  cwd, config dir, and the `fallback_recent` opt-in flag. Nothing else is
  written there, and no session content crosses it.
- Runtime directory/socket permissions are best-effort: modes 700/600 are set
  on paths nvimcp creates, but pre-existing runtime directories are not
  re-verified and pre-created symlinks at nvimcp paths are not specially
  guarded against — keep `stdpath("run")`/`XDG_RUNTIME_DIR` private.
- Tool handlers are fixed Lua functions; the client sends arguments, never code.
- The proxy is a fixed translator: it calls two hard-coded `nvim_exec_lua`
  expressions — `require('nvimcp.server').rpc(...)` for tool calls and a
  health probe (`require('nvimcp.server').socket_path() ~= nil`); client
  data only ever crosses as tool arguments, never as code.
- Path exclusions (`exclude`, default `{ ".env" }`) are additive: `exclude`
  entries are appended to the built-in `.env`, deduped, and invalid entries
  are warned about and ignored. Matching applies to the basename and full
  normalized path; globs support `*`, `**`, `?`, `[...]`, and `{a,b}`; exact
  strings match the basename, full path, or `/` path suffix; symlinks are
  checked via their realpath. Excluded buffers are hidden from `buffer_list` and denied by
  `buffer_info`/`buffer_read`/`buffer_search`/`buffer_edit`; LSP outputs skip
  excluded buffers and filter excluded result locations and diagnostics.
  Limitations: this is a path/name-based boundary, not a filesystem sandbox;
  terminal tools can still show excluded content if a shell command prints it
  (only secret-pattern scrubbing applies), and content copied into a
  differently named buffer cannot be detected by path.
- Secret scrubbing is always on for content-bearing text fields, separately
  from path exclusions (no config toggle):
  `buffer_read`/`buffer_search`/`term_read`/`term_send` line content,
  LSP diagnostic messages, definition/reference source lines, and hover text
  pass through `sanitize.scrub`. Terminal output is scrubbed before
  condensing, so both `condensed=true` and `condensed=false` paths are
  covered. `max_output_lines` caps line output from `buffer_read`,
  `term_read`, and `term_send` readbacks; `buffer_search` caps at 200
  matches, diagnostics at 200, and definition/reference locations at 100.
  Limitations: metadata fields, tool/proxy error strings, and some
  non-content fields are not centrally scrubbed, and `lsp_hover` text is
  scrubbed but not line-capped — treat error text and metadata as potentially
  sensitive.
- `allow_edit` is sampled once when the tool registry first loads. Changing
  `false→true` in a live session does not register `buffer_edit` until the
  server/registry reloads (restart nvim); changing `true→false` makes an
  already-registered `buffer_edit` refuse calls immediately with an
  `allow_edit=false` error.
- Terminal tools are opt-in and read-only by default; `term_send` is
  authorized exclusively by nvimterminals (global `agent.enabled` +
  per-terminal agent toggle + command policy, deny-first; denials never run
  the command). nvimcp never overrides that policy. Terminal output returned
  by any tool is scrubbed through the same pipeline as buffer output, in both
  condensed and raw paths.

## Agent workflows (interactive programs)

Agent shells are pty-less, so interactive programs (`ssh`, `scp`, `sudo`,
installers) hang or fail there — that's what the terminal tools are for:

- first create a terminal `TermToggle deploy`
- arm the terminal once per session: `:TermAgent deploy`, then `:TermPolicy
deploy` with patterns (`^scp`, `^ssh ...`); deny-first, so add explicit
  `deny <pattern>` lines for anything the agent should never send
- send/observe runs through `term_send` (output inline via the settle window)
  and `term_read` — one send claims its terminal until settled, so parallel
  agents sharing a terminal get a `busy` error and should retry; **credentials
  you type into a password prompt never land
  in the terminal buffer** (echo off), but the agent can feed any command the
  policy allows; do not pattern-allow whatever the agent should not type
- for passwordless agent-only flows (e.g. ssh/scp to a VM), bootstrap a key
  once — via the machine's `ssh-copy-id`, or by hand through a controlled
  terminal — then plain shell commands work without the terminal tools

## Running the tests

```sh
nvim --headless -l tests/sanitize_test.lua # sanitize unit tests
nvim --headless -l tests/lifecycle.lua     # unit + tool behavior (exit 0 = pass)
./tests/integration.sh                     # cross-process round-trip over the socket
./tests/proxy.sh                           # msgpack/discovery/statemachine + MCP hardening units,
                                           # plus MCP-over-stdio e2e (needs python3 + nvim)
nvim --headless -l tests/terminal.lua      # term_* tools e2e (skips unless nvimterminals is on
                                           # the runtimepath; NVIMTERMINALS_PATH=/path/to/nvimterminals
                                           # tests a dev checkout, and an explicit invalid path fails)
```

`tests/proxy_test.py` is the live-session e2e driver run by `tests/proxy.sh`,
which starts an isolated fixture nvim and sets `NVIMCP_E2E_FIXTURE_TOKEN`.
Running it standalone requires that fixture guard token plus a matching
fixture session; it refuses to run against an unverified session.

### Containerized tests (Docker / Apple container)

`compose.yaml` and `tests/container.sh` run the same gates in a pinned,
non-root, networkless environment. Prerequisites: `docker` with Compose
(`docker compose version`; Apple's `container` runtime works the same way
when wired to the Docker CLI), plus network access for the one-time image
build.

```sh
./tests/container.sh build             # build image [--no-cache]
./tests/container.sh                   # run full test suite (alias: run)
./tests/container.sh run [command [args...]]  # run a command in the sandbox
./tests/container.sh shell             # interactive bash shell in the sandbox
./tests/container.sh config            # print resolved Compose configuration
```

Security posture: the container runs as non-root UID/GID `1000:1000`
(`tester`), with a read-only root filesystem and the repository bind-mounted
read-only at `/workspace`; only `/tmp` is writable (tmpfs with
`nosuid,nodev,noexec`, 512 MiB), backing `HOME`, the XDG directories,
`TMPDIR`, and `XDG_RUNTIME_DIR`. All capabilities are dropped,
`no-new-privileges` is set, runtime networking is disabled
(`network_mode: none`), no ports or named volumes are exposed, and
process/memory limits are set. Only `build` uses the network, to fetch the
pinned base image, Neovim, and nvimterminals; the tests themselves never
touch the network. Terminal tests use the pinned nvimterminals checkout at
`/opt/nvimterminals` (`NVIMTERMINALS_PATH=/opt/nvimterminals`), not a host
checkout.
