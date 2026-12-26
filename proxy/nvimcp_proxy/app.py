from __future__ import annotations

import argparse
import selectors
import signal
import sys
import time
from typing import Any, Dict, List, NoReturn, Optional, Tuple

from .bridge import NvimBridge
from .discovery import SessionFinder, SessionEntry, session_recency
from .errors import NO_SESSION, ProxyError
from .mcp import StdioEndpoint

DEFAULT_TIMEOUT: float = 30.0
DEFAULT_WAIT: float = 10.0
SELECT_TICK: float = 0.5
CONNECT_RETRY: float = 0.5

# Bindings that were chosen by fallback heuristics rather than explicit
# ownership (socket/pid/ancestry/$NVIM) or an exact client-cwd match. Only
# these may be superseded once a healthier exact-cwd session registers.
HEURISTIC_MATCHES = frozenset(("related", "fallback", "sole"))

ParkedRequest = Tuple[Any, str, Dict[str, Any]]


class NvimcpProxy:
    def __init__(self, args: argparse.Namespace) -> None:
        self.finder = SessionFinder(
            args.socket, args.pid, args.sessions_file,
            getattr(args, "skip_ancestry", False), self._log, self._warn,
        )
        self.wait = args.wait
        self.debug = args.debug
        self.sel = selectors.DefaultSelector()
        self.mcp = StdioEndpoint(self._needs_nvim, self._on_stdin_eof, self._stdout_dead, self._log)
        self.bridge = NvimBridge(
            args.timeout, self._log, self.sel,
            self.mcp.send_error, self.mcp.result_from_nvimcp,
            self._nvim_died, self._nvim_ready,
        )
        self.parked: List[ParkedRequest] = []
        self.target: Optional[SessionEntry] = None
        self.connect_started: Optional[float] = None
        self.next_connect_retry: float = 0.0
        self.last_connect_err: Optional[str] = None
        self.exit_code: Optional[int] = None
        self.stdin_closed: bool = False

    def _log(self, msg: str) -> None:
        if self.debug:
            print("[nvimcp-proxy] %s" % msg, file=sys.stderr)

    def _warn(self, msg: str) -> None:
        print("[nvimcp-proxy] %s" % msg, file=sys.stderr)

    def run(self) -> int:
        self.sel.register(0, selectors.EVENT_READ, "stdin")
        for sig in (signal.SIGINT, signal.SIGTERM):
            signal.signal(sig, lambda *_: self._shutdown(0))
        try:
            while self.exit_code is None:
                events = self.sel.select(self._select_timeout())
                for key, mask in events:
                    if self.exit_code is not None:
                        break
                    if key.data == "stdin":
                        self.mcp.poll()
                    elif key.data == "nvim":
                        self.bridge.poll(mask)
                if self.exit_code is None:
                    self._pump_connect()
                    self.bridge.check_timeouts(time.monotonic())
                    self._finish_eof_if_drained()
        finally:
            self.bridge.close()
            self.sel.close()
        return self.exit_code if self.exit_code is not None else 0

    def _shutdown(self, code: int) -> None:
        self.exit_code = code

    def _on_stdin_eof(self) -> None:
        self._flush_parked_on_eof()
        self.stdin_closed = True
        try:
            self.sel.unregister(0)
        except (KeyError, ValueError, OSError):
            pass
        if self.exit_code is not None:
            return
        # If connected requests are still in flight, keep the loop alive so
        # their responses (or a deterministic timeout/death error) reach the
        # still-open stdout instead of being silently dropped. With only
        # parked/local work pending, preserve the pinned immediate EOF exit.
        if self.bridge.sock is not None and self._has_pending_mcp():
            return
        self._shutdown(0)

    def _stdout_dead(self) -> None:
        self._shutdown(1)

    def _has_pending_mcp(self) -> bool:
        return any(m.get("kind") == "mcp" for m in self.bridge.pending.values())

    def _finish_eof_if_drained(self) -> None:
        if self.exit_code is not None or not self.stdin_closed:
            return
        if self.bridge.sock is not None and self._has_pending_mcp():
            return
        self._shutdown(0)

    def _reset_connect_window(self) -> None:
        """Clear the parked-discovery window. Every transition that ends a
        discovery episode calls this so the next parked request gets a fresh
        wait window instead of inheriting a stale stamp/backoff/error."""
        self.connect_started = None
        self.next_connect_retry = 0.0
        self.last_connect_err = None

    def _nvim_died(self, reason: str, code: int) -> None:
        self.target = None
        for mcp_id, _what, _params in self.parked:
            self.mcp.send_error(mcp_id, code, reason)
        self.parked = []
        self._reset_connect_window()

    def _nvim_ready(self) -> None:
        self._reset_connect_window()
        while self.parked:
            if self.bridge.sock is None:
                # Connection disappeared before the replay finished; fail the
                # remaining parked requests through the normal death path.
                self._nvim_died("nvim session disconnected", NO_SESSION)
                return
            mcp_id, what, params = self.parked.pop(0)
            self.bridge.send_tool(mcp_id, what, params)

    def _flush_parked_on_eof(self) -> None:
        """stdin closed while parked requests wait on a session: report the
        pending discovery error (or a generic one) and exit. No last-ditch
        connect: the loop tears down right after this, so a fresh health
        round trip could never complete — and the client is gone anyway."""
        if not self.parked:
            return
        err = self.last_connect_err or "no nvimcp session found"
        for mcp_id, _what, _params in self.parked:
            self.mcp.send_error(mcp_id, NO_SESSION, err)
        self.parked = []
        self._reset_connect_window()

    def _select_timeout(self) -> float:
        timeout = SELECT_TICK
        if self.parked and self.bridge.sock is None and self.connect_started is not None:
            now = time.monotonic()
            deadline = self.connect_started + self.wait
            timeout = min(timeout, max(0.0, deadline - now), CONNECT_RETRY)
        if not self.bridge.pending:
            return timeout
        now = time.monotonic()
        nearest = min(m["deadline"] for m in self.bridge.pending.values())
        return max(0.0, min(nearest - now, timeout))

    def _needs_nvim(self, mcp_id: Any, what: str, params: Dict[str, Any]) -> None:
        try:
            if not self.bridge.connected:
                self._connect()
                self._park(mcp_id, what, params)
                return
            if self._try_supersede(mcp_id, what, params):
                return
            self.bridge.send_tool(mcp_id, what, params)
        except ProxyError as e:
            if self.wait > 0:
                # No session (yet): park and retry discovery within the wait
                # window so a client may start before nvim does.
                self._park(mcp_id, what, params)
                self.last_connect_err = str(e)
                if self.connect_started is None:
                    self.connect_started = time.monotonic()
            else:
                self.mcp.send_error(mcp_id, e.code, str(e))

    def _try_supersede(self, mcp_id: Any, what: str, params: Dict[str, Any]) -> bool:
        """Replace a heuristic binding (ancestor/fallback/sole) when a session
        matching the client cwd has registered, an older exact-cwd binding
        when a newer exact-cwd session registered, or a cwd/heuristic binding
        when pid-ancestry/$NVIM ownership becomes available. Runs on a client
        call only while idle, so in-flight requests, queued writes and parked
        replays are never torn down mid-stream."""
        target = self.target
        if target is None:
            return False
        target_match = target.get("_match")
        if target_match not in HEURISTIC_MATCHES and target_match != "exact":
            return False
        if self.bridge.pending or self.bridge.tx or self.parked:
            return False
        try:
            candidate = self.finder.discover()
        except ProxyError:
            # Keep the healthy heuristic binding when rediscovery is
            # ambiguous or temporarily unavailable.
            return False
        candidate_match = candidate.get("_match")
        if candidate_match not in ("exact", "ancestry", "nvim") or candidate.get("socket") == target.get("socket"):
            return False
        if target_match == "exact" and candidate_match == "exact" and session_recency(candidate) <= session_recency(target):
            return False
        self._log(
            "switching from %s session pid %s to exact-cwd session pid %s"
            % (target_match, target.get("pid"), candidate.get("pid"))
        )
        self.bridge.close()
        self.target = None
        self.bridge.connect(candidate)
        self.target = candidate
        self._park(mcp_id, what, params)
        return True

    def _park(self, mcp_id: Any, what: str, params: Dict[str, Any]) -> None:
        if not any(pe[0] == mcp_id for pe in self.parked):
            self.parked.append((mcp_id, what, params))

    def _pump_connect(self) -> None:
        """Retry discovery while parked requests are older than the wait
        window; report errors to their clients when the window expires."""
        if self.bridge.sock is not None or not self.parked:
            return
        now = time.monotonic()
        if self.connect_started is not None and now - self.connect_started > self.wait:
            err = self.last_connect_err or "no nvimcp session found"
            for mcp_id, _what, _params in self.parked:
                self.mcp.send_error(
                    mcp_id, NO_SESSION, "%s (waited %.0fs for an nvim session)" % (err, self.wait)
                )
            self.parked = []
            self._reset_connect_window()
            return
        if now >= self.next_connect_retry:
            self.next_connect_retry = now + CONNECT_RETRY
            try:
                self._connect()
            except ProxyError as e:
                if self.parked:
                    self.last_connect_err = str(e)
                    if self.connect_started is None:
                        self.connect_started = now

    def _connect(self) -> None:
        target = self.finder.discover()
        self.bridge.connect(target)
        self.target = target


def main() -> NoReturn:
    p = argparse.ArgumentParser(
        prog="nvimcp-proxy",
        description="Bridge an MCP client on stdio to a live Neovim session running nvimcp.",
        epilog=(
            "session selection: --socket wins; else --pid from the sessions file; else "
            "terminal ancestry or $NVIM naming a registered session; else the session whose "
            "nvim cwd matches this process cwd; else the closest ancestor session; else "
            "fallback_recent opt-in or the only session"
        ),
    )
    p.add_argument("--socket", help="connect to this nvimcp unix socket directly")
    p.add_argument("--pid", type=int, help="pick this nvim pid from the session registry")
    p.add_argument("--sessions-file", help="session registry file or directory (default: $XDG_RUNTIME_DIR/nvimcp; on macOS all <TMPDIR>/nvim.<user>/<random>/nvimcp candidates are scanned; reads legacy sessions.json and sessions/<pid>.json shards)")
    p.add_argument("--skip-ancestry", action="store_true", help="disable terminal-ancestry/$NVIM session matching (testing hook; owner matching is otherwise always on)")
    p.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT, help="per-nvim-rpc timeout in seconds (default 30)")
    p.add_argument(
        "--wait",
        type=float,
        default=DEFAULT_WAIT,
        help="seconds to retry session discovery while requests are parked before failing; 0 disables (default 10)",
    )
    p.add_argument("--debug", action="store_true", help="log proxy activity to stderr")
    args = p.parse_args()
    sys.exit(NvimcpProxy(args).run())


if __name__ == "__main__":
    main()
