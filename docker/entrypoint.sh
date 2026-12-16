#!/bin/bash
# nvimcp test container entrypoint.
#
# Defense in depth: the image ends with USER 1000:1000, and Compose adds
# no-new-privileges, but refuse root anyway. Keep all writable state under
# /tmp so the container root filesystem can remain read-only.
set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
	echo "nvimcp test image refuses to run as root (uid 0); expected uid 1000" >&2
	exit 1
fi

export HOME=/tmp/home
export TMPDIR=/tmp
export XDG_CONFIG_HOME=/tmp/home/.config
export XDG_DATA_HOME=/tmp/home/.local/share
export XDG_STATE_HOME=/tmp/home/.local/state
export XDG_CACHE_HOME=/tmp/home/.cache
export XDG_RUNTIME_DIR=/tmp/runtime

# Create writable directories in the tmpfs and ensure they are owned by us
# before chmod-ing them (avoid following a pre-created /tmp path).
ensure_dir() {
	local dir="$1"
	local mode="$2"
	mkdir -p "$dir"
	if [ ! -O "$dir" ] || [ -L "$dir" ]; then
		echo "refusing writable directory not owned by uid $(id -u): $dir" >&2
		exit 1
	fi
	chmod "$mode" "$dir"
}

if [ ! -d /tmp ] || [ ! -w /tmp ]; then
	echo "/tmp is not a writable directory; mount a tmpfs at /tmp" >&2
	exit 1
fi

ensure_dir "$HOME" 700
ensure_dir "$XDG_CONFIG_HOME" 700
ensure_dir "$XDG_DATA_HOME" 700
ensure_dir "$XDG_STATE_HOME" 700
ensure_dir "$XDG_CACHE_HOME" 700
ensure_dir "$XDG_RUNTIME_DIR" 700

if [ -d /opt/nvimterminals ]; then
	export NVIMTERMINALS_PATH=/opt/nvimterminals
fi

if [ "$#" -eq 0 ]; then
	echo "usage: docker run ... nvimcp-test [command [args...]]" >&2
	exit 64
fi

exec "$@"
