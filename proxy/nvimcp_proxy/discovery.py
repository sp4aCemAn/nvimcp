from __future__ import annotations

import glob
import json
import os
import re
import subprocess
import sys
import tempfile
from typing import Any, Callable, Dict, List, Optional, Tuple

from .errors import NoSessionError

SessionEntry = Dict[str, Any]


def session_recency(entry: SessionEntry) -> Tuple[float, float]:
    """(registered_at, shard mtime) used to order same-cwd registrations."""
    reg = entry.get("registered_at")
    mtime = entry.get("_mtime")
    reg_v = float(reg) if isinstance(reg, (int, float)) and not isinstance(reg, bool) else 0.0
    mtime_v = float(mtime) if isinstance(mtime, (int, float)) and not isinstance(mtime, bool) else 0.0
    return (reg_v, mtime_v)

# nvim's own RPC address carries its pid in the final component, e.g.
# /run/user/1000/nvim.12345/0 (Linux) or .../nvim.<pid>.0 (macOS).
_NVIM_ADDR_PID_RE = re.compile(r"(?:^|[/\\])nvim\.(\d+)(?=[./\\]|$)")


class SessionFinder:
    """Session selection policy: registry files, terminal ancestry, cwd ranking.

    Attributes keep the proxy's arg names so the moved method bodies work
    unchanged. log/warn are the proxy's debug/warning sinks."""

    def __init__(
        self,
        socket_arg: Optional[str],
        pid_arg: Optional[int],
        sessions_file_arg: Optional[str],
        skip_ancestry: bool,
        log: Callable[[str], None],
        warn: Callable[[str], None],
    ) -> None:
        self.socket_arg = socket_arg
        self.pid_arg = pid_arg
        self.sessions_file_arg = sessions_file_arg
        self.skip_ancestry = skip_ancestry
        self._log = log
        self._warn = warn
        self._ancestors: Optional[List[int]] = None

    def _ancestor_pids(self) -> List[int]:
        """Ancestor chain, computed once and cached.

        Discovery re-runs on every retry while parked; re-walking with ps(1)
        each time is a process storm under load (32 spawns per pass), and a
        timed-out walk truncates the chain — losing the exact-owner match and
        silently falling back to cwd heuristics. The chain is launch-time
        truth; a re-walk after an intermediate shell exits follows the
        re-parented chain and misses the nvim ancestor entirely."""
        if self._ancestors is None:
            self._ancestors = self._ancestor_pid_chain()
        return self._ancestors

    def _ppid_via_proc(self, pid: int) -> Optional[int]:
        """Parent pid from /proc/<pid>/status. The status file is stable
        key/value text; /proc/<pid>/stat is deliberately NOT used because
        the comm field may contain spaces and breaks naive field splits."""
        try:
            with open("/proc/%d/status" % pid, encoding="ascii", errors="replace") as f:
                for line in f:
                    if line.startswith("PPid:"):
                        return int(line.split()[1])
        except (OSError, ValueError):
            return None
        return None

    def _ancestor_pid_chain(self) -> List[int]:
        """Nearest-first pids of this process's ancestors.

        An agent (and therefore this proxy) launched inside an nvim terminal
        window is a descendant of that nvim session's process, so matching a
        session pid in this chain is an exact owner match — even when the
        agent's shell cd'ed elsewhere. Linux reads the chain from /proc with
        zero subprocesses; elsewhere ps(1) keeps it portable (no /proc)."""
        chain: List[int] = []
        pid = os.getpid()
        if sys.platform.startswith("linux"):
            for _ in range(32):
                ppid = self._ppid_via_proc(pid)
                if ppid is None or ppid <= 1:
                    break
                chain.append(ppid)
                pid = ppid
            return chain
        for _ in range(32):
            try:
                out = subprocess.run(["ps", "-o", "ppid=", "-p", str(pid)], capture_output=True, text=True, timeout=2).stdout
            except Exception:
                break
            try:
                ppid = int(out.strip().split()[0]) if out.strip() else 0
            except (ValueError, IndexError):
                break
            if ppid <= 1:
                break
            chain.append(ppid)
            pid = ppid
        return chain

    def _session_candidates(self, base: str) -> List[str]:
        """Registry files under one runtime base: legacy sessions.json plus the
        per-pid shards in base/sessions/. Both hold the same {pid: entry} shape,
        so the discovery loop parses them interchangeably."""
        paths: List[str] = []
        legacy = os.path.join(base, "sessions.json")
        if os.path.isfile(legacy):
            paths.append(legacy)
        paths += sorted(glob.glob(os.path.join(base, "sessions", "*.json")))
        return paths

    def _sessions_files(self) -> List[str]:
        if self.sessions_file_arg:
            if os.path.isdir(self.sessions_file_arg):
                cands = self._session_candidates(self.sessions_file_arg)
                return cands or [self.sessions_file_arg]
            return [self.sessions_file_arg]
        xdg = os.environ.get("XDG_RUNTIME_DIR")
        if xdg:
            return self._session_candidates(os.path.join(xdg, "nvimcp"))
        if sys.platform == "darwin":
            # stdpath("run") on macOS is $TMPDIR/nvim.<user>/<random> (unique per
            # nvim process), so session registry paths are not stable: find every
            # running session by globbing (the dir may be named after the
            # username or the uid).
            tmp = tempfile.gettempdir()
            paths: List[str] = []
            for b in sorted(glob.glob(os.path.join(tmp, "nvim.*"))):
                for d in sorted(glob.glob(os.path.join(b, "*", "nvimcp"))):
                    for p in self._session_candidates(d):
                        if p not in paths:
                            paths.append(p)
            return paths
        return self._session_candidates("/run/user/%d/nvimcp" % os.getuid())

    def _describe(self, entries: List[SessionEntry]) -> str:
        return ", ".join("pid %s (%s)" % (e.get("pid"), e.get("cwd", "?")) for e in entries)

    def _session_alive(self, entry: SessionEntry) -> bool:
        pid = entry.get("pid")
        if not isinstance(pid, int) or pid <= 0:
            return True
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except OSError:
            return True
        return True

    def _related(self, session_cwd: Optional[str], cli_cwd: Optional[str]) -> bool:
        """Only an exact cwd or an nvim cwd that is an ANCESTOR of the client
        cwd is related (nvim at repo root, client in a subdir). A child
        directory of the client is never related: a client started in a
        parent directory must not bind to an unrelated project session."""
        if not session_cwd or not cli_cwd:
            return False
        s = os.path.realpath(session_cwd)
        c = os.path.realpath(cli_cwd)
        if s == c:
            return True
        try:
            common = os.path.commonpath([s, c])
        except ValueError:
            return False
        return common == s

    def _same_cwd(self, session_cwd: Optional[str], cli_cwd: str) -> bool:
        if not session_cwd or not cli_cwd:
            return False
        return os.path.realpath(session_cwd) == os.path.realpath(cli_cwd)

    def _rank(self, entry: SessionEntry, cli_cwd: str) -> int:
        s = entry.get("cwd")
        if not s:
            return 99
        s = os.path.realpath(s)
        c = os.path.realpath(cli_cwd)
        if s == c:
            return 0
        try:
            common = os.path.commonpath([s, c])
        except ValueError:
            return 99
        if common != s:
            return 99

        def depth(p: str) -> int:
            return len([x for x in os.path.relpath(p, common).split(os.sep) if x not in (".", "")])

        return depth(s) + depth(c)

    def _nvim_env_pid(self) -> Optional[int]:
        """Pid named by $NVIM (nvim's RPC address), when recognizable."""
        addr = os.environ.get("NVIM")
        if not addr:
            return None
        m = _NVIM_ADDR_PID_RE.search(addr)
        if not m:
            return None
        try:
            pid = int(m.group(1))
        except (TypeError, ValueError):
            return None
        return pid if pid > 0 else None

    @staticmethod
    def _with_match(entry: SessionEntry, match: str) -> SessionEntry:
        entry["_match"] = match
        return entry

    def discover(self) -> SessionEntry:
        if self.socket_arg:
            return self._with_match({"socket": self.socket_arg, "pid": None}, "socket")
        paths = self._sessions_files()
        if (
            not paths
            and not self.sessions_file_arg
            and not os.environ.get("XDG_RUNTIME_DIR")
            and sys.platform != "darwin"
        ):
            raise NoSessionError(
                "no sessions registry at /run/user/%d/nvimcp (sessions.json or sessions/*.json); "
                "is nvim running with nvimcp started? "
                "(this is the Linux default path; on macOS pass --sessions-file, --pid "
                "or --socket)" % os.getuid()
            )
        entries: List[SessionEntry] = []
        seen_sockets: set[str] = set()
        for path in paths:
            try:
                with open(path, encoding="utf-8") as f:
                    data = json.load(f)
            except FileNotFoundError:
                continue
            except (OSError, ValueError) as err:
                self._warn("cannot read sessions file %s: %s" % (path, err))
                continue
            for e in (data or {}).values():
                if isinstance(e, dict) and isinstance(e.get("socket"), str) and e["socket"] not in seen_sockets:
                    seen_sockets.add(e["socket"])
                    e["_mtime"] = os.path.getmtime(path)
                    entries.append(e)
        alive = [e for e in entries if self._session_alive(e)]
        if len(alive) < len(entries):
            dead = [e for e in entries if e not in alive]
            self._log("ignoring dead sessions: %s" % self._describe(dead))
            entries = alive
        if self.pid_arg is not None:
            for e in entries:
                if e.get("pid") == self.pid_arg:
                    return self._with_match(e, "pid")
            extra = "; available: %s" % self._describe(entries) if entries else ""
            raise NoSessionError("no nvimcp session with pid %s%s" % (self.pid_arg, extra))
        # Terminal ancestry: an agent launched inside an nvim terminal (any
        # child of an nvimcp session's process tree) belongs to that session,
        # regardless of the shell's cwd. $NVIM (the hosting nvim's RPC
        # address) is a lower-priority explicit owner hint next to ancestry;
        # both also count as explicit bindings when the env is recognizable.
        if not self.skip_ancestry:
            for apid in self._ancestor_pids():
                for e in entries:
                    if e.get("pid") == apid:
                        self._log("matched session pid %s via terminal ancestry" % apid)
                        return self._with_match(e, "ancestry")
            nvim_pid = self._nvim_env_pid()
            if nvim_pid is not None:
                for e in entries:
                    if e.get("pid") == nvim_pid:
                        self._log("matched session pid %s via $NVIM" % nvim_pid)
                        return self._with_match(e, "nvim")
        cwd = os.getcwd()
        cwd_hits = [e for e in entries if self._same_cwd(e.get("cwd"), cwd)]
        if len(cwd_hits) == 1:
            return self._with_match(cwd_hits[0], "exact")
        if len(cwd_hits) > 1:
            ranked = sorted(cwd_hits, key=session_recency, reverse=True)
            if session_recency(ranked[0]) == session_recency(ranked[1]):
                raise NoSessionError(
                    "multiple nvimcp sessions in %s with equal registration time; "
                    "pass --pid or --socket to pin: %s"
                    % (cwd, self._describe(cwd_hits))
                )
            self._log(
                "multiple exact sessions in %s; choosing newest registered pid %s"
                % (cwd, ranked[0].get("pid"))
            )
            return self._with_match(ranked[0], "exact")
        related = [e for e in entries if self._related(e.get("cwd"), cwd)]
        related.sort(key=lambda e: self._rank(e, cwd))
        if related:
            top_rank = self._rank(related[0], cwd)
            top = [e for e in related if self._rank(e, cwd) == top_rank]
            if len(top) > 1:
                raise NoSessionError(
                    "several nvimcp sessions equally related to %s; pass --pid or --socket to pin: %s"
                    % (cwd, self._describe(top))
                )
            return self._with_match(top[0], "related")
        if not entries:
            raise NoSessionError(
                "no nvimcp sessions found in %s; start nvim and run :NvimcpStart" % (", ".join(paths) or "default locations")
            )
        # No cwd-related session anywhere. Sole live session is unambiguous —
        # connect. Otherwise stay strict: only sessions whose nvimcp config has
        # fallback_recent=true may be picked (their opt-in is published in the
        # sessions file); zero or multiple opted-in sessions -> loud error.
        if len(entries) > 1:
            opted = [e for e in entries if e.get("fallback_recent")]
            if not opted:
                raise NoSessionError(
                    "no nvimcp session related to %s; set fallback_recent=true in the nvimcp "
                    "config of the session you want agents opened anywhere to reach, or pass "
                    "--pid/--socket. Available: %s" % (cwd, self._describe(entries))
                )
            if len(opted) > 1:
                raise NoSessionError(
                    "no session related to %s and several opted in to fallback_recent; pass "
                    "--pid or --socket. Available (opted): %s" % (cwd, self._describe(opted))
                )
            newest = max(opted, key=lambda e: e.get("registered_at") or e.get("_mtime") or 0)
            self._warn(
                "no nvimcp session related to %s; connecting to opted-in session pid %s (%s)"
                % (cwd, newest.get("pid"), newest.get("cwd"))
            )
            return self._with_match(newest, "fallback")
        return self._with_match(entries[0], "sole")
