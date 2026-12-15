#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"

fail=0
check() {
	if [ "$1" = "$2" ]; then
		echo "PASS $3"
	else
		echo "FAIL $3: got '$1' want '$2'"
		fail=1
	fi
}

NVIM=""
WORK_DIR=""
BOOT_DIR=""
BOOT_CHILD_PID=""
BOOTPID=""
SOCK=""
SHARD=""

stop_boot() {
	local pid="${BOOT_CHILD_PID:-}"
	[ -n "$pid" ] || return 0
	local rc=0
	local i
	if kill -0 "$pid" 2>/dev/null; then
		if [ -n "${BOOT_DIR:-}" ]; then
			: > "$BOOT_DIR/.stop" 2>/dev/null || true
		fi
		for i in $(seq 1 50); do
			kill -0 "$pid" 2>/dev/null || break
			sleep 0.1
		done
		if kill -0 "$pid" 2>/dev/null; then
			echo "WARN boot nvim pid $pid did not exit on .stop; terminating" >&2
			kill "$pid" 2>/dev/null || true
			for i in $(seq 1 20); do
				kill -0 "$pid" 2>/dev/null || break
				sleep 0.1
			done
			if kill -0 "$pid" 2>/dev/null; then
				echo "WARN boot nvim pid $pid ignored SIGTERM; killing" >&2
				kill -9 "$pid" 2>/dev/null || true
				sleep 0.2
			fi
			rc=1
		fi
	fi
	local status=0
	wait "$pid" 2>/dev/null || status=$?
	if [ "$status" -ne 0 ] && [ "$status" -ne 127 ]; then
		echo "WARN boot nvim pid $pid exited with status $status" >&2
		rc=1
	fi
	BOOT_CHILD_PID=""
	return "$rc"
}

cleanup() {
	local status=$?
	local cleanup_failed=0
	trap - EXIT INT TERM HUP
	set +e
	if [ -n "${BOOT_CHILD_PID:-}" ]; then
		stop_boot || cleanup_failed=1
	fi
	if [ -n "${WORK_DIR:-}" ] && [ -e "$WORK_DIR" ]; then
		if ! rm -rf "$WORK_DIR" 2>/dev/null; then
			echo "WARN could not remove temp directory $WORK_DIR" >&2
			cleanup_failed=1
		fi
	fi
	if [ "$cleanup_failed" -ne 0 ]; then
		echo "WARN integration test cleanup completed with errors" >&2
	fi
	exit "$status"
}

wait_for_boot() {
	local i
	for i in $(seq 1 100); do
		if [ -s "$BOOT_DIR/.boot.sock" ] && [ -s "$BOOT_DIR/.boot.pid" ]; then
			return 0
		fi
		if ! kill -0 "$BOOT_CHILD_PID" 2>/dev/null; then
			echo "FAIL integration tests: boot nvim exited before publishing handshake (pid $BOOT_CHILD_PID)" >&2
			if [ -f "$BOOT_DIR/boot.log" ]; then
				echo "--- boot nvim log ---" >&2
				tail -50 "$BOOT_DIR/boot.log" >&2 || true
			fi
			return 1
		fi
		sleep 0.1
	done
	echo "FAIL integration tests: boot nvim pid $BOOT_CHILD_PID did not publish handshake within 10s" >&2
	if [ -f "$BOOT_DIR/boot.log" ]; then
		echo "--- boot nvim log ---" >&2
		tail -50 "$BOOT_DIR/boot.log" >&2 || true
	fi
	return 1
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if ! command -v nvim >/dev/null 2>&1; then
	echo "FAIL integration tests: nvim not found in PATH" >&2
	exit 1
fi
NVIM=$(command -v nvim)

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/nvimcp-integration-e2e.XXXXXX")
BOOT_DIR="$WORK_DIR/boot"
mkdir -p "$BOOT_DIR"
export NVIMCP_BOOT_DIR="$BOOT_DIR"
NVIMCP_E2E_FIXTURE_TOKEN=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
if [ -z "$NVIMCP_E2E_FIXTURE_TOKEN" ]; then
	echo "FAIL integration tests: could not generate fixture token" >&2
	exit 1
fi
export NVIMCP_E2E_FIXTURE_TOKEN

"$NVIM" --headless -l "$REPO/tests/boot.lua" >"$BOOT_DIR/boot.log" 2>&1 &
BOOT_CHILD_PID=$!
if ! wait_for_boot; then
	exit 1
fi
SOCK=$(cat "$BOOT_DIR/.boot.sock")
BOOTPID=$(cat "$BOOT_DIR/.boot.pid")
if [ -z "$SOCK" ] || [ -z "$BOOTPID" ]; then
	echo "FAIL integration tests: boot handshake files were empty (socket='$SOCK' pid='$BOOTPID')" >&2
	exit 1
fi
SHARD="$(dirname "$SOCK")/sessions/$BOOTPID.json"
echo "target socket: $SOCK (pid $BOOTPID)"

Q="'"
N() {
	"$NVIM" --server "$SOCK" --remote-expr "$1"
}

tools_ok=$(N "luaeval(\"tostring(vim.tbl_count(require(${Q}nvimcp.tools${Q}).list()) >= 10)\")")
check "$tools_ok" "true" "cross-process: tools/list" || true

line_one=$(N "luaeval(\"tostring(require(${Q}nvimcp.server${Q}).rpc(${Q}call_tool${Q}, {name=${Q}buffer_read${Q}, arguments={}}).result.lines[1])\")")
check "$line_one" "original line one" "cross-process: buffer_read" || true

edit_ok=$(N "luaeval(\"tostring(require(${Q}nvimcp.server${Q}).rpc(${Q}call_tool${Q}, {name=${Q}buffer_edit${Q}, arguments={start_line=2, end_line=2, text=${Q}edited over rpc${Q}}}).error == nil)\")")
check "$edit_ok" "true" "cross-process: buffer_edit" || true

result1=$(N "luaeval(\"(function() local ok, res = pcall(vim.api.nvim_buf_get_lines, 0, 1, 2, false) if ok then return res[1] end return 'ERR' end)()\")")
check "$result1" "edited over rpc" "cross-process: edit visible" || true

guard_result=$(N "luaeval(\"(function() local r = require(${Q}nvimcp.server${Q}).rpc(${Q}call_tool${Q}, {name=${Q}buffer_edit${Q}, arguments={start_line=1, end_line=1, text=${Q}x${Q}}}); if r.error == nil then return ${Q}NO_ERROR${Q} end return tostring(r.error) end)()\")" || true)
if printf '%s' "$guard_result" | grep -q "unsaved"; then
	echo "PASS cross-process: force guard refuses unsaved buffer"
else
	echo "FAIL cross-process: force guard refuses unsaved buffer: got '$guard_result'"
	fail=1
fi

after_guard=$(N "luaeval(\"(function() local r = require(${Q}nvimcp.server${Q}).rpc(${Q}call_tool${Q}, {name=${Q}buffer_read${Q}, arguments={start_line=1, end_line=2}}); if r.error ~= nil then return ${Q}ERR:${Q} .. tostring(r.error) end return table.concat(r.result.lines, ${Q}|${Q}) end)()\")" || true)
check "$after_guard" "original line one|edited over rpc" "cross-process: force guard leaves buffer unchanged" || true

unknown_err=$(N "luaeval(\"tostring(require(${Q}nvimcp.server${Q}).rpc(${Q}nonexistent${Q}).error ~= nil)\")")
check "$unknown_err" "true" "cross-process: unknown method" || true

sock_path=$(N "luaeval(\"require(${Q}nvimcp.server${Q}).socket_path()\")")
check "$sock_path" "$SOCK" "cross-process: socket path matches" || true

check "$([ -f "$SHARD" ] && echo yes || echo no)" "yes" "cross-process: sessions shard published" || true

if stop_boot; then
	echo "PASS cross-process: boot fixture stops cleanly"
else
	echo "FAIL cross-process: boot fixture stops cleanly"
	fail=1
fi

check "$([ -e "$SHARD" ] && echo yes || echo no)" "no" "cross-process: VimLeave cleans sessions shard" || true

check "$([ -e "$SOCK" ] && echo yes || echo no)" "no" "cross-process: socket removed on exit" || true

exit "$fail"
