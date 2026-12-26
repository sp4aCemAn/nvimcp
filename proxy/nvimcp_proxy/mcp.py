from __future__ import annotations

import json
import math
import os
import sys
from typing import Any, Callable, Dict, List

from . import (
    DEFAULT_PROTOCOL_VERSION,
    JSON_DUMP_KW,
    SERVER_NAME,
    SERVER_VERSION,
)
from .errors import (
    INTERNAL_ERROR,
    INVALID_PARAMS,
    INVALID_REQUEST,
    METHOD_NOT_FOUND,
    PARSE_ERROR,
)
from .mp import MAX_DEPTH, MAX_INT, MIN_INT

# An unterminated client line larger than this is treated as a broken or
# hostile stream: report, then close. Generous enough for any real MCP call.
DEFAULT_MAX_LINE = 16 * 1024 * 1024

# Parsed JSON documents may be a little deeper than forwarded tool params
# (e.g. extra ignored fields), but stay far below Python's recursion limit.
MAX_JSON_DEPTH = MAX_DEPTH * 4
# Client params are wrapped by the bridge in three outer containers before
# mp_encode sees them, so leave that headroom below mp.MAX_DEPTH.
MAX_FORWARD_DEPTH = MAX_DEPTH - 8

# Client-agnostic operating notes sent in the MCP initialize result. The
# nvimcp server is an editor-state bridge, not a filesystem API; the final
# line targets code-mode clients that namespace every MCP server's tools.
INSTRUCTIONS = (
    "nvimcp connects to a live Neovim editor session (open buffers, LSP, terminals), NOT a filesystem API: "
    "there is no list_files or filesystem listing; use normal file tools for files on disk.\n"
    "Workflow: call buffer_list first to get buffer_ids, then buffer_info/buffer_read/buffer_search, and buffer_edit when editing is enabled.\n"
    "LSP tools: lsp_clients, lsp_diagnostics, lsp_definition, lsp_references, lsp_hover. "
    "Terminal tools (only when enabled and supported by nvimterminals): term_list, term_read, term_send.\n"
    "Conventions: omitted buffer_id means the current buffer for buffer tools and lsp_definition/lsp_references/lsp_hover; "
    "it means all buffers for lsp_diagnostics and all active clients for lsp_clients. Buffer lines are 1-based; "
    "LSP position inputs are 1-based line and 0-based character; lsp_diagnostics output line/col are 1-based. "
    "Content fields are secret-scrubbed and outputs capped where noted; excluded paths (default .env) are hidden and denied where supported.\n"
    "Code mode: in clients that namespace MCP tools (e.g. OpenCode), call tools.nvimcp.<tool_name>({...}), "
    "e.g. tools.nvimcp.buffer_list({}), not tools.nvimcp.list_files; other clients call bare names from tools/list. "
    "If unsure which tools exist, list or search them before guessing."
)

RequestMeta = Dict[str, Any]


def _reject_json_constant(name: str) -> Any:
    raise ValueError("invalid JSON constant %s" % name)


def _has_lone_surrogate(s: str) -> bool:
    for ch in s:
        o = ord(ch)
        if 0xD800 <= o <= 0xDFFF:
            return True
    return False


def _check_json_value(value: Any, max_depth: int, label: str) -> None:
    """Validate untrusted JSON-derived data before reflection/forwarding.

    Rejects lone surrogates, integers outside msgpack's 64-bit range,
    non-finite floats (e.g. 1e400 parsed as inf), non-string object keys,
    unsupported types, and nesting deeper than max_depth. Iterative so the
    validation itself never recurses.
    """
    stack = [(value, 0)]
    while stack:
        v, depth = stack.pop()
        if v is None or isinstance(v, bool):
            continue
        if isinstance(v, str):
            if _has_lone_surrogate(v):
                raise ValueError("%s contains an invalid Unicode surrogate" % label)
        elif isinstance(v, int):
            if v < MIN_INT or v > MAX_INT:
                raise ValueError("%s contains an integer outside the msgpack 64-bit range" % label)
        elif isinstance(v, float):
            if not math.isfinite(v):
                raise ValueError("%s contains a non-finite number" % label)
        elif isinstance(v, list):
            if depth >= max_depth:
                raise ValueError("%s exceeds maximum nesting depth of %d" % (label, max_depth))
            for item in v:
                stack.append((item, depth + 1))
        elif isinstance(v, dict):
            if depth >= max_depth:
                raise ValueError("%s exceeds maximum nesting depth of %d" % (label, max_depth))
            for k, item in v.items():
                if not isinstance(k, str):
                    raise ValueError("%s contains a non-string object key" % label)
                if _has_lone_surrogate(k):
                    raise ValueError("%s contains an invalid Unicode surrogate" % label)
                stack.append((item, depth + 1))
        else:
            raise ValueError("%s contains an unsupported value" % label)


def _json_depth_exceeds(value: Any, max_depth: int) -> bool:
    stack = [(value, 0)]
    while stack:
        v, depth = stack.pop()
        if isinstance(v, list):
            if depth >= max_depth:
                return True
            for item in v:
                stack.append((item, depth + 1))
        elif isinstance(v, dict):
            if depth >= max_depth:
                return True
            for item in v.values():
                stack.append((item, depth + 1))
    return False


class StdioEndpoint:
    """MCP/JSON-RPC side of the bridge: stdin line framing, method routing,
    stdout responses. Orchestration (parking, connecting, nvim calls) stays
    in the app; the endpoint hands off via callbacks."""

    def __init__(
        self,
        on_needs_nvim: Callable[[Any, str, Dict[str, Any]], None],
        on_eof: Callable[[], None],
        on_write_error: Callable[[], None],
        log: Callable[[str], None],
    ) -> None:
        self.rx = bytearray()
        self.on_needs_nvim = on_needs_nvim
        self.on_eof = on_eof
        self.on_write_error = on_write_error
        self.log = log
        self.max_line = DEFAULT_MAX_LINE

    def _reject_oversized_line(self) -> None:
        self.send_error(None, INVALID_REQUEST,
                        "stdin line exceeds %d bytes; closing" % self.max_line)
        self.on_eof()

    def poll(self) -> None:
        try:
            chunk = os.read(0, 65536)
        except OSError:
            self.on_eof()
            return
        if not chunk:
            self.on_eof()
            return
        self.rx += chunk
        while True:
            i = self.rx.find(b"\n")
            if i < 0:
                break
            if i > self.max_line:
                self.rx = bytearray()
                self._reject_oversized_line()
                return
            line = bytes(self.rx[:i])
            del self.rx[: i + 1]
            self._on_line(line)
        if len(self.rx) > self.max_line:
            self.rx = bytearray()
            self._reject_oversized_line()

    def _on_line(self, line: bytes) -> None:
        text = line.strip()
        if not text:
            return
        try:
            msg = json.loads(text, parse_constant=_reject_json_constant)
        except (ValueError, RecursionError) as e:
            self.send_error(None, PARSE_ERROR, "parse error: %s" % e)
            return
        if _json_depth_exceeds(msg, MAX_JSON_DEPTH):
            self.send_error(None, PARSE_ERROR,
                            "parse error: JSON nesting exceeds %d" % MAX_JSON_DEPTH)
            return
        if isinstance(msg, list):
            # Batching existed in exactly one (now superseded) protocol
            # revision and was removed from the spec in 2025-06-18; no
            # known client sends it. Refuse visibly instead of dropping
            # silently, matching the reference SDK's stance.
            self.send_error(None, INVALID_REQUEST,
                            "batch requests are not supported")
        elif isinstance(msg, dict):
            if isinstance(msg.get("method"), str):
                self._on_msg(msg)
            elif msg.get("id") is not None:
                # recognizable request without a usable method
                self.send_error(msg.get("id"), INVALID_REQUEST,
                                "invalid request: 'method' must be a string")
            else:
                # unidentifiable payload: JSON-RPC says do not respond
                self.log("ignoring payload without id or method")

    def _on_msg(self, msg: Dict[str, Any]) -> None:
        mcp_id = msg.get("id")
        if mcp_id is None:
            self.on_notification(msg.get("method"))
            return
        method = msg["method"]
        params = msg.get("params")
        if not isinstance(params, dict):
            params = {}
        try:
            _check_json_value(mcp_id, MAX_JSON_DEPTH, "id")
        except ValueError as e:
            self.send_error(None, INVALID_REQUEST, "invalid request: %s" % e)
            return
        try:
            _check_json_value(method, MAX_JSON_DEPTH, "method")
        except ValueError as e:
            self.send_error(mcp_id, INVALID_REQUEST, "invalid request: %s" % e)
            return
        try:
            _check_json_value(params, MAX_FORWARD_DEPTH, "params")
        except ValueError as e:
            self.send_error(mcp_id, INVALID_PARAMS, str(e))
            return
        if method == "initialize":
            pv = params.get("protocolVersion")
            self.send_result(mcp_id, {
                "protocolVersion": pv if isinstance(pv, str) and pv else DEFAULT_PROTOCOL_VERSION,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
                "instructions": INSTRUCTIONS,
            })
        elif method == "ping":
            self.send_result(mcp_id, {})
        elif method == "tools/list":
            self.on_needs_nvim(mcp_id, "list_tools", {})
        elif method == "tools/call":
            name = params.get("name")
            arguments = params.get("arguments")
            if not isinstance(name, str) or not name:
                self.send_error(mcp_id, INVALID_PARAMS, "tools/call requires params.name")
            elif arguments is not None and not isinstance(arguments, dict):
                self.send_error(mcp_id, INVALID_PARAMS, "params.arguments must be an object")
            else:
                self.on_needs_nvim(mcp_id, "call_tool", {"name": name, "arguments": arguments or {}})
        elif method == "prompts/list":
            self.send_result(mcp_id, {"prompts": []})
        elif method == "resources/list":
            self.send_result(mcp_id, {"resources": []})
        elif method == "resources/templates/list":
            self.send_result(mcp_id, {"resourceTemplates": []})
        elif method == "logging/setLevel":
            self.send_result(mcp_id, {})
        else:
            self.send_error(mcp_id, METHOD_NOT_FOUND, "method not found: %s" % method)

    def on_notification(self, method: Any) -> None:
        pass

    def result_from_nvimcp(self, meta: RequestMeta, result: Any) -> None:
        what = meta["what"]
        if not isinstance(result, dict):
            self.send_error(meta["mcp_id"], INTERNAL_ERROR, "nvimcp returned an unexpected response for %s" % what)
            return
        if result.get("error") is not None:
            if what == "call_tool":
                self.send_result(meta["mcp_id"], {
                    "content": [{"type": "text", "text": str(result["error"])}],
                    "isError": True,
                })
            else:
                self.send_error(meta["mcp_id"], INTERNAL_ERROR, str(result["error"]))
            return
        if what == "list_tools":
            tools = result.get("tools", [])
            self.send_result(meta["mcp_id"], {"tools": tools if isinstance(tools, list) else []})
        else:
            try:
                text = json.dumps(result.get("result"), **JSON_DUMP_KW)
                text.encode("utf-8")
            except (TypeError, ValueError, RecursionError, OverflowError) as e:
                self.send_error(
                    meta["mcp_id"], INTERNAL_ERROR,
                    "nvimcp returned a result that could not be serialized: %s" % e,
                )
                return
            self.send_result(meta["mcp_id"], {
                "content": [{"type": "text", "text": text}]
            })

    def send_result(self, mcp_id: Any, result: Any) -> None:
        self._send({"jsonrpc": "2.0", "id": mcp_id, "result": result})

    def send_error(self, mcp_id: Any, code: int, message: str) -> None:
        self._send({"jsonrpc": "2.0", "id": mcp_id, "error": {"code": code, "message": message}})

    def _send(self, msg: Dict[str, Any]) -> None:
        try:
            data = (json.dumps(msg, **JSON_DUMP_KW) + "\n").encode("utf-8")
        except (TypeError, ValueError, RecursionError, OverflowError) as e:
            self.log("cannot serialize response: %s" % type(e).__name__)
            fallback_id = msg.get("id") if isinstance(msg, dict) else None
            try:
                json.dumps(fallback_id, **JSON_DUMP_KW).encode("utf-8")
            except (TypeError, ValueError, RecursionError, OverflowError):
                fallback_id = None
            fallback = {
                "jsonrpc": "2.0",
                "id": fallback_id,
                "error": {"code": INTERNAL_ERROR, "message": "response serialization failed"},
            }
            data = (json.dumps(fallback, **JSON_DUMP_KW) + "\n").encode("utf-8")
        try:
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
        except (BrokenPipeError, OSError):
            self.on_write_error()
