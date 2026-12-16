#!/usr/bin/env bash
# Host-side wrapper for the containerized nvimcp test environment.
#
# Runs Docker Compose (or a Compose-compatible Apple container runtime) as the
# invoking host user: never uses sudo, never overrides the container user, and
# never exposes writable repository mounts or runtime networking.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
COMPOSE_FILE="$REPO_DIR/compose.yaml"
SERVICE="nvimcp-tests"

die() {
	printf 'container.sh: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'USAGE'
Usage: ./tests/container.sh [command] [args...]

Commands:
  run [command [args...]]   Run the test suite in the container (default).
                            With no command, runs the image's default test
                            runner (/usr/local/bin/nvimcp-run-tests). A command
                            after the service name (optionally after --)
                            is executed by the container entrypoint.
  build [--no-cache]        Build the test image (needs network access to
                            fetch the pinned base image, nvim, and
                            nvimterminals). Pass --no-cache to rebuild clean.
  shell                     Open an interactive bash shell in the same
                            non-root, read-only, networkless environment.
  config                    Print the resolved Compose configuration.
  help, --help, -h          Show this help.

Environment:
  NVIMCP_TEST_IMAGE         Override the image tag (default: nvimcp-test:local).

Security defaults come from compose.yaml: user 1000:1000, read-only rootfs
and repository mount, tmpfs-only /tmp, all capabilities dropped,
no-new-privileges, and network_mode: none at test runtime.
USAGE
}

require_tools() {
	command -v docker >/dev/null 2>&1 || die "docker CLI not found in PATH"
	docker compose version >/dev/null 2>&1 || die "docker compose plugin not available"
}

require_non_root_host() {
	if [ "$(id -u)" -eq 0 ]; then
		die "refusing to run as root; run as a regular host user"
	fi
}

compose() {
	docker compose -f "$COMPOSE_FILE" "$@"
}

cmd_run() {
	# Drop an optional leading "--" separator before the container command.
	if [ "${1:-}" = "--" ]; then
		shift
	fi
	if [ "$#" -gt 0 ]; then
		compose run --rm "$SERVICE" "$@"
	else
		compose run --rm "$SERVICE"
	fi
}

cmd_build() {
	local arg
	for arg in "$@"; do
		case "$arg" in
			--no-cache) ;;
			*) die "unknown build option: $arg (supported: --no-cache)" ;;
		esac
	done
	if [ "$#" -gt 0 ]; then
		compose build --no-cache
	else
		compose build
	fi
}

cmd_shell() {
	if [ "$#" -gt 0 ]; then
		die "shell takes no arguments"
	fi
	if [ -t 0 ] && [ -t 1 ]; then
		compose run --rm "$SERVICE" /bin/bash
	else
		compose run --rm -T "$SERVICE" /bin/bash
	fi
}

cmd_config() {
	if [ "$#" -gt 0 ]; then
		die "config takes no arguments"
	fi
	compose config
}

main() {
	if [ "$#" -eq 0 ]; then
		set -- run
	fi
	local cmd="$1"
	shift
	case "$cmd" in
		run) cmd_run "$@" ;;
		build) cmd_build "$@" ;;
		shell) cmd_shell "$@" ;;
		config) cmd_config "$@" ;;
		help|-h|--help) usage ;;
		*) die "unknown command: $cmd (try --help)" ;;
	esac
}

if [ "${1:-}" = "help" ] || [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
	usage
	exit 0
fi
case "${1:-run}" in
	run|build|shell|config) ;;
	*) die "unknown command: $1 (try --help)" ;;
esac
require_non_root_host
require_tools
main "$@"
