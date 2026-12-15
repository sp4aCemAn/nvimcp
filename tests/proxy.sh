#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"

fail=0
NVIM=""
PYTHON=""
WORK_DIR=""
BOOT_DIR=""
BOOT_CHILD_PID=""
BOOTPID=""
SOCK=""
OTHER_PID=""
E2E_SUB=""
ANCESTRY_CWD=""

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
	if [ -n "${OTHER_PID:-}" ] && kill -0 "$OTHER_PID" 2>/dev/null; then
		kill "$OTHER_PID" 2>/dev/null || true
		wait "$OTHER_PID" 2>/dev/null || true
	fi
	if [ -n "${E2E_SUB:-}" ] && [ -e "$E2E_SUB" ]; then
		if ! rm -rf "$E2E_SUB" 2>/dev/null; then
			echo "WARN could not remove temp directory $E2E_SUB" >&2
			cleanup_failed=1
		fi
	fi
	if [ -n "${ANCESTRY_CWD:-}" ] && [ -e "${ANCESTRY_CWD:-}" ]; then
		if ! rm -rf "$ANCESTRY_CWD" 2>/dev/null; then
			echo "WARN could not remove temp directory $ANCESTRY_CWD" >&2
			cleanup_failed=1
		fi
	fi
	if [ -n "${WORK_DIR:-}" ] && [ -e "$WORK_DIR" ]; then
		if ! rm -rf "$WORK_DIR" 2>/dev/null; then
			echo "WARN could not remove temp directory $WORK_DIR" >&2
			cleanup_failed=1
		fi
	fi
	if [ "$cleanup_failed" -ne 0 ]; then
		echo "WARN proxy test cleanup completed with errors" >&2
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
			echo "FAIL proxy tests: boot nvim exited before publishing handshake (pid $BOOT_CHILD_PID)" >&2
			if [ -f "$BOOT_DIR/boot.log" ]; then
				echo "--- boot nvim log ---" >&2
				tail -50 "$BOOT_DIR/boot.log" >&2 || true
			fi
			return 1
		fi
		sleep 0.1
	done
	echo "FAIL proxy tests: boot nvim pid $BOOT_CHILD_PID did not publish handshake within 10s" >&2
	if [ -f "$BOOT_DIR/boot.log" ]; then
		echo "--- boot nvim log ---" >&2
		tail -50 "$BOOT_DIR/boot.log" >&2 || true
	fi
	return 1
}

run_proxy_test_in() {
	local dir=$1
	shift
	local out status
	set +e
	out=$(cd "$dir" && "$@" 2>&1)
	status=$?
	set -e
	printf '%s\n' "$out"
	if [ "$status" -ne 0 ]; then
		echo "FAIL proxy_test exited with status $status: $*"
		fail=1
		return 1
	fi
	if ! printf '%s\n' "$out" | grep -Fxq "proxy tests: all passed"; then
		echo "FAIL proxy_test did not report 'proxy tests: all passed': $*"
		fail=1
		return 1
	fi
	return 0
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if ! command -v python3 >/dev/null 2>&1; then
	echo "SKIP proxy tests: python3 not found"
	exit 0
fi
PYTHON=$(command -v python3)

"$PYTHON" tests/msgpack_test.py || fail=1
"$PYTHON" tests/discovery_test.py || fail=1
# state-machine characterization suite (parking, windows, timeouts, EOF;
# former KNOWN-ISSUE pins were flipped with their Phase 1 fixes)
"$PYTHON" tests/statemachine_test.py || fail=1
"$PYTHON" tests/mcp_hardening_test.py || fail=1

if ! command -v nvim >/dev/null 2>&1; then
	echo "FAIL proxy tests: nvim not found in PATH" >&2
	exit 1
fi
NVIM=$(command -v nvim)

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/nvimcp-proxy-e2e.XXXXXX")
BOOT_DIR="$WORK_DIR/boot"
mkdir -p "$BOOT_DIR"
export NVIMCP_BOOT_DIR="$BOOT_DIR"

NVIMCP_E2E_FIXTURE_TOKEN=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
if [ -z "$NVIMCP_E2E_FIXTURE_TOKEN" ]; then
	echo "FAIL proxy tests: could not generate fixture token" >&2
	exit 1
fi
export NVIMCP_E2E_FIXTURE_TOKEN

# Terminal-ancestry client: launch from a temp cwd verified to be outside the
# repo tree (and therefore outside the boot fixture's tests/ cwd too).
REPO_REAL="$(cd "$REPO" && pwd -P)"
for base in "${TMPDIR:-/tmp}" /tmp; do
	[ -d "$base" ] || continue
	cand=$(mktemp -d "$base/nvimcp-ancestry.XXXXXX") || continue
	cand_real="$(cd "$cand" && pwd -P)"
	case "$cand_real/" in
		"$REPO_REAL/"*)
			rm -rf "$cand"
			;;
		*)
			ANCESTRY_CWD="$cand_real"
			break
			;;
	esac
done
if [ -z "$ANCESTRY_CWD" ]; then
	echo "FAIL proxy tests: could not create an ancestry cwd outside the repo ($REPO_REAL)" >&2
	exit 1
fi

export NVIMCP_ANCESTRY_CWD="$ANCESTRY_CWD"
export NVIMCP_ANCESTRY_OUT="$WORK_DIR/ancestry.out"
export NVIMCP_ANCESTRY_STATUS="$WORK_DIR/ancestry.status"
export NVIMCP_E2E_PYTHON="$PYTHON"
export NVIMCP_E2E_SCRIPT="$REPO/tests/proxy_test.py"
export NVIMCP_ANCESTRY_RUNNER="$WORK_DIR/run-ancestry.sh"
cat > "$NVIMCP_ANCESTRY_RUNNER" <<'EOF'
#!/bin/sh
(
	cd "$NVIMCP_ANCESTRY_CWD" || exit 1
	"$NVIMCP_E2E_PYTHON" "$NVIMCP_E2E_SCRIPT"
) >"$NVIMCP_ANCESTRY_OUT" 2>&1
status=$?
printf '%s\n' "$status" > "$NVIMCP_ANCESTRY_STATUS"
exit "$status"
EOF

"$NVIM" --headless -l "$REPO/tests/boot.lua" >"$BOOT_DIR/boot.log" 2>&1 &
BOOT_CHILD_PID=$!
if ! wait_for_boot; then
	exit 1
fi
SOCK=$(cat "$BOOT_DIR/.boot.sock")
BOOTPID=$(cat "$BOOT_DIR/.boot.pid")
if [ -z "$SOCK" ] || [ -z "$BOOTPID" ]; then
	echo "FAIL proxy tests: boot handshake files were empty (socket='$SOCK' pid='$BOOTPID')" >&2
	exit 1
fi
echo "target socket: $SOCK (pid $BOOTPID)"

# Fixture guard regressions: without the env token, and with a mismatched
# token/marker, proxy_test must fail before issuing any mutation.
if env -u NVIMCP_E2E_FIXTURE_TOKEN "$PYTHON" "$REPO/tests/proxy_test.py" --socket "$SOCK" >"$WORK_DIR/no-guard.out" 2>&1; then
	echo "FAIL proxy_test refuses missing fixture guard"
	fail=1
else
	echo "PASS proxy_test refuses missing fixture guard"
fi
if env NVIMCP_E2E_FIXTURE_TOKEN="wrong-$NVIMCP_E2E_FIXTURE_TOKEN" "$PYTHON" "$REPO/tests/proxy_test.py" --socket "$SOCK" >"$WORK_DIR/wrong-guard.out" 2>&1; then
	echo "FAIL proxy_test refuses mismatched fixture marker"
	fail=1
else
	echo "PASS proxy_test refuses mismatched fixture marker"
fi
line2=$("$NVIM" --server "$SOCK" --remote-expr 'luaeval("vim.api.nvim_buf_get_lines(0, 1, 2, false)[1]")' 2>/dev/null || true)
if [ "$line2" = "original line two" ]; then
	echo "PASS fixture guard failures leave buffer untouched"
else
	echo "FAIL fixture guard failures leave buffer untouched: got '$line2'"
	fail=1
fi

run_proxy_test_in "$REPO" "$PYTHON" "$REPO/tests/proxy_test.py" --socket "$SOCK" || fail=1
run_proxy_test_in "$REPO" "$PYTHON" "$REPO/tests/proxy_test.py" --pid "$BOOTPID" || fail=1
# The harness shell itself may be a descendant of the user's own live nvim
# session (e.g. opencode running inside a term); --skip-ancestry keeps these
# cwd-based e2e cases pinned to the boot fixture.
run_proxy_test_in "$REPO/tests" "$PYTHON" "$REPO/tests/proxy_test.py" --skip-ancestry || fail=1
E2E_SUB=$(mktemp -d "$REPO/tests/.e2e-sub.XXXXXX")
run_proxy_test_in "$E2E_SUB" "$PYTHON" "$REPO/tests/proxy_test.py" --skip-ancestry || fail=1
rmdir "$E2E_SUB"
E2E_SUB=""

# terminal-ancestry match: launch the e2e client from INSIDE the boot nvim
# (remote jobstart -> the shell is the boot session's process child) from an
# unrelated cwd -> must connect to the boot session without any cwd relation
rm -f "$NVIMCP_ANCESTRY_OUT" "$NVIMCP_ANCESTRY_STATUS"
ANCESTRY_JOB=$("$NVIM" --server "$SOCK" --remote-expr 'jobstart(["/bin/sh", $NVIMCP_ANCESTRY_RUNNER])' 2>&1 || true)
if [[ "$ANCESTRY_JOB" =~ ^[0-9]+$ ]] && [ "$ANCESTRY_JOB" -gt 0 ]; then
	ANCESTRY_FINISHED=0
	for _ in $(seq 1 150); do
		if [ -s "$NVIMCP_ANCESTRY_STATUS" ]; then
			ANCESTRY_FINISHED=1
			break
		fi
		sleep 0.2
	done
	if [ "$ANCESTRY_FINISHED" = 1 ]; then
		ANCESTRY_STATUS=$(cat "$NVIMCP_ANCESTRY_STATUS")
		ANCESTRY_OUT=$(cat "$NVIMCP_ANCESTRY_OUT" 2>/dev/null || true)
		if [ "$ANCESTRY_STATUS" = "0" ] && printf '%s\n' "$ANCESTRY_OUT" | grep -Fxq "proxy tests: all passed"; then
			echo "PASS terminal-ancestry e2e (client child of boot nvim, unrelated cwd)"
		else
			echo "FAIL terminal-ancestry e2e: status=$ANCESTRY_STATUS output=$(printf '%s' "$ANCESTRY_OUT" | tail -c 500)"
			fail=1
		fi
	else
		echo "FAIL terminal-ancestry e2e: timed out waiting for client output"
		if [ -f "$NVIMCP_ANCESTRY_OUT" ]; then
			tail -5 "$NVIMCP_ANCESTRY_OUT" || true
		fi
		fail=1
	fi
else
	echo "FAIL terminal-ancestry e2e: jobstart failed: $ANCESTRY_JOB"
	fail=1
fi

# wait/retry: client starts with NO sessions file yet; file appears mid-wait;
# parked tools/list must connect after discovery succeeds. Then a second run
# with no file at all must surface the waited-error (timeout path).
"$PYTHON" - "$REPO" "$BOOTPID" "$SOCK" <<'PY' || fail=1
import json, os, select, shutil, subprocess, sys, tempfile, threading, time, traceback

repo, bootpid, sock = sys.argv[1], sys.argv[2], sys.argv[3]
fb = tempfile.mkdtemp(prefix="nvimcp-wait-e2e.")
n_fail = [0]
procs = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else ": " + str(detail)[:300]))
    if not cond:
        n_fail[0] += 1


def read_line(stream, timeout):
    ready, _, _ = select.select([stream], [], [], timeout)
    if not ready:
        return None
    data = stream.readline()
    return data if data else b""


def send_req(proc, msg, timeout=10):
    proc.stdin.write((json.dumps(msg) + "\n").encode())
    proc.stdin.flush()
    line = read_line(proc.stdout, timeout)
    if line is None:
        raise TimeoutError("timed out waiting for response to %s" % msg.get("method"))
    if line == b"":
        raise RuntimeError("proxy closed stdout while waiting for %s" % msg.get("method"))
    return json.loads(line)


def stop_proc(proc):
    if proc is None:
        return
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        try:
            if stream is not None and not stream.closed:
                stream.close()
        except OSError:
            pass
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=3)
    except (OSError, subprocess.TimeoutExpired):
        pass


late_path = os.path.join(fb, "late-sessions.json")
p = None
watchdog = None
try:
    p = subprocess.Popen(
        [sys.executable, os.path.join(repo, "proxy", "nvimcp-proxy.py"),
         "--sessions-file", late_path, "--wait", "8", "--pid", bootpid],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    procs.append(p)
    driver_result = {"ran": False, "ok": False, "exc": None}

    def kill_p():
        try:
            if p.poll() is None:
                p.kill()
        except OSError:
            pass

    def driver():
        try:
            init = send_req(p, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
            check("late-arrival initialize succeeded",
                  "result" in init and init.get("result", {}).get("serverInfo", {}).get("name") == "nvimcp",
                  init)
            resp = send_req(p, {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
            names = [x.get("name") for x in resp.get("result", {}).get("tools", [])]
            check("late-arrival tools/list succeeded after retry",
                  "result" in resp and "buffer_read" in names, resp)
            driver_result["ran"] = True
            driver_result["ok"] = True
        except BaseException as e:
            driver_result["exc"] = e
            driver_result["ran"] = True
            check("late-arrival driver completed without exception", False, traceback.format_exc())

    watchdog = threading.Timer(25, kill_p)
    watchdog.daemon = True
    watchdog.start()
    thread = threading.Thread(target=driver, daemon=True)
    thread.start()
    time.sleep(2.5)
    with open(late_path, "w", encoding="utf-8") as f:
        json.dump({"99991": {"pid": int(bootpid), "socket": sock, "cwd": "/tmp/unrelated",
                             "registered_at": 1}}, f)
    thread.join(20)
    if thread.is_alive():
        check("late-arrival driver finished before timeout", False, "driver thread still running")
    else:
        check("late-arrival driver completed", driver_result["ran"] and driver_result["ok"],
              driver_result["exc"] or driver_result)
    try:
        p.stdin.close()
    except OSError:
        pass
    try:
        code = p.wait(timeout=5)
    except subprocess.TimeoutExpired:
        p.kill()
        code = p.wait()
    check("late-arrival proxy exits 0 after EOF", code == 0, code)
finally:
    if watchdog is not None:
        watchdog.cancel()
    stop_proc(p)
    try:
        os.unlink(late_path)
    except OSError:
        pass

missing_path = os.path.join(fb, "missing.json")
p2 = None
try:
    p2 = subprocess.Popen(
        [sys.executable, os.path.join(repo, "proxy", "nvimcp-proxy.py"),
         "--sessions-file", missing_path, "--wait", "2"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    procs.append(p2)
    p2.stdin.write((json.dumps({"jsonrpc": "2.0", "id": 9, "method": "tools/list", "params": {}}) + "\n").encode())
    p2.stdin.flush()
    line = read_line(p2.stdout, 15)
    if line is None:
        check("waited-error surfaces on timeout", False, "timed out waiting for proxy response")
    elif line == b"":
        check("waited-error surfaces on timeout", False, "proxy closed stdout without response")
    else:
        parsed = json.loads(line)
        err = parsed.get("error", {}).get("message", "")
        check("waited-error surfaces on timeout", "waited" in err and "no nvimcp session" in err, err)
    try:
        p2.stdin.close()
    except OSError:
        pass
    try:
        code2 = p2.wait(timeout=5)
    except subprocess.TimeoutExpired:
        p2.kill()
        code2 = p2.wait()
    check("timeout proxy exits 0 after EOF", code2 == 0, code2)
finally:
    stop_proc(p2)
    for proc in procs:
        stop_proc(proc)
    shutil.rmtree(fb, ignore_errors=True)

sys.exit(1 if n_fail[0] else 0)
PY

# fallback scenarios run from a cwd unrelated to both live entries (siblings
# under the unique temp work dir)
mkdir -p "$WORK_DIR/fallback-client" "$WORK_DIR/fb-entry-other" "$WORK_DIR/fb-entry-boot"

# Second live session (not an ancestor of this harness): keeps the fallback
# fixture at two live entries so the sole-live-session shortcut is not taken.
sleep 60 &
OTHER_PID=$!

"$PYTHON" - "$WORK_DIR/fallback-optin.json" "$OTHER_PID" "$BOOTPID" "$SOCK" \
	"$WORK_DIR/fb-entry-other" "$WORK_DIR/fb-entry-boot" <<'PY'
import json, sys
path, other_pid, boot_pid, boot_sock, cwd_other, cwd_boot = sys.argv[1:7]
data = {
    "99991": {"pid": int(other_pid), "socket": "/nonexistent-nvimcp-e2e-other.sock",
              "cwd": cwd_other, "registered_at": 3000000},
    "99994": {"pid": int(boot_pid), "socket": boot_sock,
              "cwd": cwd_boot, "registered_at": 2000000, "fallback_recent": True},
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f)
PY

# recency/opt-in fallback: two live entries with unrelated cwds; only boot
# opted in (and it is not the newest) -> must pick boot via fallback_recent
run_proxy_test_in "$WORK_DIR/fallback-client" "$PYTHON" "$REPO/tests/proxy_test.py" \
	--sessions-file "$WORK_DIR/fallback-optin.json" || fail=1

"$PYTHON" - "$WORK_DIR/fallback-strict.json" "$OTHER_PID" "$BOOTPID" "$SOCK" \
	"$WORK_DIR/fb-entry-other" "$WORK_DIR/fb-entry-boot" <<'PY'
import json, sys
path, other_pid, boot_pid, boot_sock, cwd_other, cwd_boot = sys.argv[1:7]
data = {
    "99992": {"pid": int(other_pid), "socket": "/nonexistent-nvimcp-e2e-other.sock",
              "cwd": cwd_other, "registered_at": 2000000},
    "99994": {"pid": int(boot_pid), "socket": boot_sock,
              "cwd": cwd_boot, "registered_at": 1000000},
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f)
PY

"$PYTHON" - "$WORK_DIR/fallback-multi.json" "$OTHER_PID" "$BOOTPID" "$SOCK" \
	"$WORK_DIR/fb-entry-other" "$WORK_DIR/fb-entry-boot" <<'PY'
import json, sys
path, other_pid, boot_pid, boot_sock, cwd_other, cwd_boot = sys.argv[1:7]
data = {
    "99993": {"pid": int(other_pid), "socket": "/nonexistent-nvimcp-e2e-other.sock",
              "cwd": cwd_other, "registered_at": 2000000, "fallback_recent": True},
    "99994": {"pid": int(boot_pid), "socket": boot_sock,
              "cwd": cwd_boot, "registered_at": 1000000, "fallback_recent": True},
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f)
PY

# strict default (zero opted in) and ambiguous multiple opt-ins must refuse
# with an actual JSON-RPC error, no result field, and no connection attempt.
"$PYTHON" - "$REPO" "$WORK_DIR/fallback-client" \
	"$WORK_DIR/fallback-strict.json" "$WORK_DIR/fallback-multi.json" <<'PY' || fail=1
import json, subprocess, sys
repo, client_cwd, strict_file, multi_file = sys.argv[1:5]
proxy = repo + "/proxy/nvimcp-proxy.py"
n_fail = 0


def check(name, cond, detail=""):
    global n_fail
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else ": " + str(detail)[:300]))
    if not cond:
        n_fail += 1


def expect_refusal(label, sessions_file, needle):
    proc = subprocess.Popen(
        [sys.executable, proxy, "--sessions-file", sessions_file, "--wait", "0", "--debug"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=client_cwd)
    try:
        payload = (
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}) + "\n"
            + json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}) + "\n"
        ).encode("utf-8")
        try:
            out, err = proc.communicate(input=payload, timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
            check(label + " finishes", False, "timed out")
            return
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            try:
                if stream is not None and not stream.closed:
                    stream.close()
            except OSError:
                pass
    stderr = err.decode("utf-8", "replace")
    stdout = out.decode("utf-8", "replace")
    check(label + " exits 0", proc.returncode == 0, proc.returncode)
    check(label + " does not connect", "connected to nvim" not in stderr, stderr)
    try:
        responses = [json.loads(line) for line in stdout.splitlines() if line.strip()]
    except ValueError as e:
        check(label + " emits valid JSON", False, "%s: %s" % (e, stdout[:200]))
        return
    init = next((r for r in responses if r.get("id") == 1), None)
    check(label + " initialize responded", isinstance(init, dict) and "result" in init, init)
    resp = next((r for r in responses if r.get("id") == 2), None)
    check(label + " tools/list has no result", isinstance(resp, dict) and "result" not in resp, resp)
    err_obj = resp.get("error") if isinstance(resp, dict) else None
    msg = err_obj.get("message", "") if isinstance(err_obj, dict) else ""
    check(label + " is JSON-RPC error with fallback reason",
          isinstance(err_obj, dict) and "fallback_recent" in msg and needle in msg,
          msg or err_obj or resp)
    check(label + " did not report connection error", "cannot connect to nvim socket" not in msg, msg)


expect_refusal("strict no-match refuses without opt-in", strict_file, "fallback_recent=true")
expect_refusal("multiple opt-ins refuse ambiguity", multi_file, "several opted in")
sys.exit(1 if n_fail else 0)
PY

exit "$fail"
