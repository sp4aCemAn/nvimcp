from __future__ import annotations

import json
import selectors
import socket
import time
from typing import Any, Callable, Dict, List, Optional

from . import JSON_DUMP_KW
from .discovery import SessionEntry
from .errors import INTERNAL_ERROR, NO_SESSION, NoSessionError, SESSION_TIMEOUT
from .mp import Incomplete, mp_decode_one, mp_encode

RPC_REQUEST = 0
RPC_RESPONSE = 1
RPC_NOTIFICATION = 2

NVIMCP_RPC_LUA = "return require('nvimcp.server').rpc(...)"
HEALTH_LUA = "return require('nvimcp.server').socket_path() ~= nil"

# A msgpack frame from nvim larger than this can never complete (the Lua
# server caps tool output far below it); treat it as a broken peer.
NVIM_FRAME_LIMIT = 64 * 1024 * 1024

RequestMeta = Dict[str, Any]


class NvimBridge:
    """nvim msgpack-RPC side: the unix socket, the pending request table and
    the health probe. send_error/result_from write to the MCP endpoint;
    on_died/on_ready notify the app about the connection lifecycle."""

    def __init__(
        self,
        timeout: float,
        log: Callable[[str], None],
        sel: selectors.BaseSelector,
        send_error: Callable[[Any, int, str], None],
        result_from: Callable[[RequestMeta, Any], None],
        on_died: Callable[[str, int], None],
        on_ready: Callable[[], None],
    ) -> None:
        self.timeout = timeout
        self.log = log
        self.sel = sel
        self.send_error = send_error
        self.result_from = result_from
        self.on_died = on_died
        self.on_ready = on_ready
        self.sock: Optional[socket.socket] = None
        self.connected: bool = False
        self.rx = bytearray()
        self.tx = bytearray()
        self.events: Optional[int] = None
        self.rx_limit = NVIM_FRAME_LIMIT
        self.pending: Dict[int, RequestMeta] = {}
        self.next_msgid: int = 1

    def connect(self, target: SessionEntry) -> None:
        if self.sock is not None:
            return
        path = target["socket"]
        s: Optional[socket.socket] = None
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(3.0)
            s.connect(path)
            s.setblocking(False)
        except OSError as e:
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass
            raise NoSessionError(
                "cannot connect to nvim socket %s: %s (is the nvim session still alive?)"
                % (path, e)
            )
        assert s is not None
        self.sock = s
        self.connected = False
        self.rx = bytearray()
        self.tx = bytearray()
        self.events = None
        try:
            self.sel.register(s, selectors.EVENT_READ, "nvim")
        except Exception as e:
            self.sock = None
            try:
                self.sel.unregister(s)
            except (KeyError, ValueError, OSError):
                pass
            try:
                s.close()
            except OSError:
                pass
            if isinstance(e, (OSError, ValueError, KeyError)):
                raise NoSessionError(
                    "cannot connect to nvim socket %s: %s (is the nvim session still alive?)"
                    % (path, e)
                )
            raise
        self.events = selectors.EVENT_READ
        reason = self._request(
            "nvim_exec_lua", [HEALTH_LUA, []], {"kind": "health", "pid": target.get("pid")}
        )
        if reason is not None:
            # A synchronous health write failure already tore the socket down;
            # an encode failure has not, so tear down here too. Surface it as
            # a discovery/connect failure so the app's wait-window and retry
            # invariants stay armed.
            if self.sock is not None:
                self.die(reason)
            raise NoSessionError(reason)

    def send_tool(self, mcp_id: Any, what: str, params: Dict[str, Any]) -> None:
        self._request(
            "nvim_exec_lua",
            [NVIMCP_RPC_LUA, [what, params]],
            {"kind": "mcp", "mcp_id": mcp_id, "what": what},
        )

    def _request(self, method: str, params: List[Any], meta: RequestMeta) -> Optional[str]:
        msgid = self.next_msgid
        self.next_msgid += 1
        meta["deadline"] = time.monotonic() + self.timeout
        if self.sock is None:
            reason = "nvim session disconnected"
            if meta["kind"] == "mcp":
                self.send_error(meta["mcp_id"], NO_SESSION, reason)
            return reason
        self.pending[msgid] = meta
        try:
            frame = mp_encode([RPC_REQUEST, msgid, method, params])
        except Exception as e:
            self.pending.pop(msgid, None)
            reason = "nvim rpc encode failed: %s" % e
            if meta["kind"] == "mcp":
                self.send_error(meta["mcp_id"], INTERNAL_ERROR, reason)
            return reason
        self.tx.extend(frame)
        return self._flush_tx()

    def _flush_tx(self) -> Optional[str]:
        """Drain queued outbound frames. EAGAIN/partial sends are normal;
        return a failure reason only when the connection died."""
        sock = self.sock
        if sock is None:
            return None
        while self.tx:
            try:
                sent = sock.send(self.tx)
            except BlockingIOError:
                break
            except InterruptedError:
                continue
            except OSError as e:
                reason = "nvim socket write failed: %s" % e
                self.die(reason)
                return reason
            if sent <= 0:
                reason = "nvim socket write failed: connection closed"
                self.die(reason)
                return reason
            del self.tx[:sent]
        return self._sync_interest()

    def _sync_interest(self) -> Optional[str]:
        if self.sock is None:
            return None
        desired = selectors.EVENT_READ
        if self.tx:
            desired |= selectors.EVENT_WRITE
        if desired == self.events:
            return None
        try:
            self.sel.modify(self.sock, desired, "nvim")
        except (KeyError, ValueError, OSError) as e:
            reason = "nvim socket selector error: %s" % e
            self.die(reason)
            return reason
        self.events = desired
        return None

    def poll(self, mask: int = selectors.EVENT_READ) -> None:
        if self.sock is None:
            return
        if mask & selectors.EVENT_WRITE:
            if self._flush_tx() is not None or self.sock is None:
                return
        if not (mask & selectors.EVENT_READ):
            return
        try:
            chunk = self.sock.recv(65536)
        except BlockingIOError:
            return
        except OSError as e:
            self.die("nvim socket error: %s" % e)
            return
        if not chunk:
            self.die("nvim session disconnected")
            return
        self.rx += chunk
        while True:
            try:
                value, off = mp_decode_one(self.rx, 0)
            except Incomplete:
                if len(self.rx) > self.rx_limit:
                    self.die("nvim msgpack frame exceeded %d bytes" % self.rx_limit)
                return
            except RecursionError:
                self.die("msgpack decode error: nesting too deep")
                return
            except ValueError as e:
                self.die("msgpack decode error: %s" % e)
                return
            del self.rx[:off]
            try:
                self._handle(value)
            except RecursionError:
                self.die("msgpack decode error: nesting too deep")
                return
            if self.sock is None:
                return

    def _handle(self, value: Any) -> None:
        if not isinstance(value, list) or len(value) < 4 or value[0] != RPC_RESPONSE:
            return
        msgid, err, result = value[1], value[2], value[3]
        if not isinstance(msgid, int) or isinstance(msgid, bool):
            self.die("malformed nvim response: invalid msgid")
            return
        meta = self.pending.pop(msgid, None)
        if meta is None:
            return
        if err is not None:
            text = self._err_text(err)
            if meta["kind"] == "health":
                self.die("nvim rejected the nvimcp health check: %s%s" % (text, self._plugin_hint(text)))
            else:
                self.send_error(meta["mcp_id"], INTERNAL_ERROR, "nvim rpc failed: %s" % text)
            return
        if meta["kind"] == "health":
            if result is True:
                self.connected = True
                self.log("connected to nvim pid %s" % meta.get("pid"))
                self.on_ready()
            else:
                self.die("nvim has nvimcp loaded but the server is not started (run :NvimcpStart in nvim)")
            return
        self.result_from(meta, result)

    def _err_text(self, err: Any) -> str:
        try:
            if isinstance(err, dict):
                msg = err.get("message")
                return str(msg) if msg else json.dumps(err, default=str, **JSON_DUMP_KW)
            return str(err)
        except Exception:
            try:
                return str(err)
            except Exception:
                try:
                    return repr(err)
                except Exception:
                    return "<unprintable error>"

    def _plugin_hint(self, text: str) -> str:
        if "nvimcp" in text and "not found" in text:
            return "; the nvim session does not have the nvimcp plugin loaded"
        return ""

    def check_timeouts(self, now: float) -> None:
        for msgid in list(self.pending):
            meta = self.pending[msgid]
            if meta["deadline"] > now:
                continue
            if meta["kind"] == "health":
                self.die("nvim health check timed out", SESSION_TIMEOUT)
                return
            del self.pending[msgid]
            self.send_error(
                meta["mcp_id"], SESSION_TIMEOUT, "nvim rpc timed out after %.0fs (%s)" % (self.timeout, meta["what"])
            )

    def die(self, reason: str, code: int = NO_SESSION) -> None:
        """Tear the connection down, failing every in-flight and parked
        request with reason/code. Death defaults to NO_SESSION; a hung
        health probe passes SESSION_TIMEOUT."""
        self.close()
        for msgid in list(self.pending):
            meta = self.pending.pop(msgid)
            if meta["kind"] == "mcp":
                self.send_error(meta["mcp_id"], code, reason)
        self.on_died(reason, code)

    def close(self) -> None:
        if self.sock is not None:
            try:
                self.sel.unregister(self.sock)
            except (KeyError, ValueError, OSError):
                pass
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None
        self.connected = False
        self.rx = bytearray()
        self.tx = bytearray()
        self.events = None
