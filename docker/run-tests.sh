#!/bin/bash
# Standalone nvimcp gate runner for the test image.
#
# Runs as the unprivileged tester user. The workspace may be bind-mounted
# read-only, so tests run against a private copy under /tmp; no files are
# cleared or written in /workspace. All suites run even if one fails and the
# script exits non-zero if any suite fails.
set -uo pipefail

if [ "$(id -u)" -eq 0 ]; then
	echo "nvimcp test runner refuses to run as root (uid 0)" >&2
	exit 1
fi

WORKSPACE="${NVIMCP_WORKSPACE:-/workspace}"
if [ ! -d "$WORKSPACE" ]; then
	echo "workspace not found: $WORKSPACE" >&2
	exit 2
fi

if [ -d /opt/nvimterminals ]; then
	export NVIMTERMINALS_PATH=/opt/nvimterminals
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/nvimcp-gate.XXXXXX")" || exit 2
WORK_REPO="$TMP_ROOT/repo"

cleanup() {
	local status=$?
	trap - EXIT INT TERM HUP
	rm -rf "$TMP_ROOT" 2>/dev/null || true
	exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

mkdir -p "$WORK_REPO" || exit 2
if ! cp -a "$WORKSPACE/." "$WORK_REPO/"; then
	echo "FAIL could not copy workspace $WORKSPACE into $WORK_REPO" >&2
	exit 2
fi
cd "$WORK_REPO" || exit 2

FAILED=()
fail=0

run_suite() {
	local name="$1"
	shift
	echo "=== suite: $name ==="
	local status=0
	"$@" || status=$?
	if [ "$status" -eq 0 ]; then
		echo "PASS suite: $name"
	else
		echo "FAIL suite: $name (exit $status)"
		FAILED+=("$name")
		fail=1
	fi
}

run_suite "proxy" bash tests/proxy.sh
run_suite "sanitize" nvim --headless -l tests/sanitize_test.lua
run_suite "lifecycle" nvim --headless -l tests/lifecycle.lua
run_suite "integration" bash tests/integration.sh

if [ -n "${NVIMTERMINALS_PATH:-}" ] && [ -d "${NVIMTERMINALS_PATH}" ]; then
	echo "terminal plugin path: $NVIMTERMINALS_PATH"
	run_suite "terminal" env NVIMTERMINALS_PATH="$NVIMTERMINALS_PATH" \
		nvim --headless -l tests/terminal.lua
else
	echo "SKIP suite: terminal (no NVIMTERMINALS_PATH directory)"
fi

MYPY_CACHE="$TMP_ROOT/mypy-cache"
if [ -x /opt/mypy-venv/bin/python ]; then
	run_suite "mypy" /opt/mypy-venv/bin/python -m mypy --cache-dir "$MYPY_CACHE"
elif command -v mypy >/dev/null 2>&1; then
	run_suite "mypy" mypy --cache-dir "$MYPY_CACHE"
elif python3 -c 'import mypy' >/dev/null 2>&1; then
	run_suite "mypy" python3 -m mypy --cache-dir "$MYPY_CACHE"
else
	echo "SKIP suite: mypy (not installed)"
fi

echo "=== summary ==="
if [ "$fail" -ne 0 ]; then
	echo "FAILED suites: ${FAILED[*]}"
	exit 1
fi
echo "ALL suites passed"
exit 0
