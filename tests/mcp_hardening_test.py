#!/usr/bin/env python3

# Hardening tests for the MCP/JSON-RPC boundary: untrusted JSON integers,
# lone surrogates, nesting depth, NaN/Infinity, unserializable nvim results,
# and oversized newline-terminated stdin lines must fail safely.

import json
import os
import sys
from contextlib import contextmanager

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "proxy"))

from nvimcp_proxy import JSON_DUMP_KW
from nvimcp_proxy import mcp as mcp_mod
from nvimcp_proxy.errors import INTERNAL_ERROR, INVALID_PARAMS, INVALID_REQUEST, PARSE_ERROR
from nvimcp_proxy.mcp import MAX_FORWARD_DEPTH, MAX_JSON_DEPTH, StdioEndpoint
from nvimcp_proxy.mp import MAX_DEPTH, MAX_INT, MIN_INT, mp_encode


n_fail = 0


def ok(name, cond, detail=""):
    global n_fail
    print(("PASS %s" if cond else "FAIL %s") % name + ("" if cond else ": " + str(detail)[:300]))
    if not cond:
        n_fail += 1


class FakeBuffer:
    def __init__(self, sink):
        self.sink = sink

    def write(self, data):
        self.sink += data

    def flush(self):
        pass


class FakeStdout:
    REAL = sys.stdout

    def __init__(self, sink):
        self.buffer = FakeBuffer(sink)

    def write(self, data):
        FakeStdout.REAL.write(data)

    def flush(self):
        FakeStdout.REAL.flush()


@contextmanager
def endpoint():
    sink = bytearray()
    state = {"eof": 0, "write_errors": 0, "forwarded": [], "logs": []}

    def on_needs_nvim(mcp_id, what, params):
        state["forwarded"].append((mcp_id, what, params))

    def on_eof():
        state["eof"] += 1

    def on_write_error():
        state["write_errors"] += 1

    def log(msg):
        state["logs"].append(msg)

    old = sys.stdout
    sys.stdout = FakeStdout(sink)
    ep = StdioEndpoint(on_needs_nvim, on_eof, on_write_error, log)
    try:
        yield ep, state, sink
    finally:
        sys.stdout = old


def responses(sink):
    out = []
    for line in bytes(sink).decode("utf-8").split("\n"):
        if line.strip():
            out.append(json.loads(line))
    return out


def err_text(r):
    return (r or {}).get("error", {}).get("message", "")


def t_oversize_int_rejected():
    with endpoint() as (ep, state, sink):
        for i, bad in enumerate((MAX_INT + 1, MIN_INT - 1, 10**100, -(10**100)), 1):
            line = json.dumps({
                "jsonrpc": "2.0", "id": i, "method": "tools/call",
                "params": {"name": "x", "arguments": {"n": bad}},
            }).encode("utf-8")
            ep._on_line(line)
            r = responses(sink)[-1]
            ok("oversize int case %d -> -32602 integer range, not forwarded" % i,
               r.get("id") == i and r.get("error", {}).get("code") == INVALID_PARAMS
               and "integer" in err_text(r) and "range" in err_text(r)
               and not state["forwarded"], r)
    with endpoint() as (ep, state, sink):
        line = json.dumps({
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": {"name": "x", "arguments": {"lo": MIN_INT, "hi": MAX_INT}},
        }).encode("utf-8")
        ep._on_line(line)
        ok("64-bit boundary ints are accepted and forwarded",
           len(state["forwarded"]) == 1
           and state["forwarded"][0][2]["arguments"] == {"lo": MIN_INT, "hi": MAX_INT}
           and not responses(sink), (state["forwarded"], responses(sink)))


def t_lone_surrogate_rejected():
    with endpoint() as (ep, state, sink):
        cases = [
            ("argument", b'{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x","arguments":{"s":"\\ud800"}}}', 1),
            ("name", b'{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"\\ud800","arguments":{}}}', 2),
        ]
        for label, line, mid in cases:
            ep._on_line(line)
            r = responses(sink)[-1]
            ok("lone surrogate in tool %s -> -32602, not forwarded" % label,
               r.get("id") == mid and r.get("error", {}).get("code") == INVALID_PARAMS
               and "surrogate" in err_text(r) and not state["forwarded"], r)
        ep._on_line(b'{"jsonrpc":"2.0","id":"\\ud800","method":"ping"}')
        r = responses(sink)[-1]
        ok("lone surrogate in id -> -32600 with null id",
           r.get("id") is None and r.get("error", {}).get("code") == INVALID_REQUEST
           and "surrogate" in err_text(r), r)
        ep._on_line(b'{"jsonrpc":"2.0","id":3,"method":"x\\ud800"}')
        r = responses(sink)[-1]
        ok("lone surrogate in method -> -32600 with echoed id",
           r.get("id") == 3 and r.get("error", {}).get("code") == INVALID_REQUEST
           and "surrogate" in err_text(r), r)
    with endpoint() as (ep, state, sink):
        for ensure_ascii in (True, False):
            msg = {
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": {"name": "x", "arguments": {"s": "🎉 héllo 世界"}},
            }
            ep._on_line(json.dumps(msg, ensure_ascii=ensure_ascii).encode("utf-8"))
        ok("valid UTF-8 and escaped surrogate pairs still forward unchanged",
           len(state["forwarded"]) == 2
           and all(f[2]["arguments"]["s"] == "🎉 héllo 世界" for f in state["forwarded"]),
           state["forwarded"])


def nested_list(n):
    v = None
    for _ in range(n):
        v = [v]
    return v


def t_deep_json_rejected():
    under = nested_list(MAX_FORWARD_DEPTH - 2)
    over = nested_list(MAX_FORWARD_DEPTH - 1)
    with endpoint() as (ep, state, sink):
        line = json.dumps({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": "x", "arguments": {"a": under}},
        }).encode("utf-8")
        ep._on_line(line)
        ok("params just under depth limit accepted and bridge-envelope encodable",
           len(state["forwarded"]) == 1 and not responses(sink)
           and len(mp_encode([0, 1, "nvim_exec_lua", ["lua", ["call_tool", state["forwarded"][0][2]]]])) > 0,
           responses(sink))
    with endpoint() as (ep, state, sink):
        line = json.dumps({
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": {"name": "x", "arguments": {"a": over}},
        }).encode("utf-8")
        ep._on_line(line)
        r = responses(sink)[-1]
        ok("params over depth limit -> -32602 depth, not forwarded",
           r.get("id") == 2 and r.get("error", {}).get("code") == INVALID_PARAMS
           and "depth" in err_text(r) and not state["forwarded"], r)
    with endpoint() as (ep, state, sink):
        line = (b'{"jsonrpc":"2.0","id":3,"method":"ping","params":{"x":'
                + b"[" * MAX_JSON_DEPTH + b"]" * MAX_JSON_DEPTH + b"}}")
        ep._on_line(line)
        r = responses(sink)[-1]
        ok("over-limit JSON nesting -> -32700 parse error",
           r.get("id") is None and r.get("error", {}).get("code") == PARSE_ERROR
           and "nesting" in err_text(r), r)
    with endpoint() as (ep, state, sink):
        n = MAX_JSON_DEPTH * 20
        ep._on_line(b"[" * n + b"]" * n)
        r = responses(sink)[-1]
        ok("extreme JSON recursion -> -32700 parse error, no RecursionError escape",
           r.get("error", {}).get("code") == PARSE_ERROR and not state["forwarded"], r)


def t_nan_and_input_constants_safe():
    ok("JSON_DUMP_KW disables NaN/Infinity output", JSON_DUMP_KW.get("allow_nan") is False, JSON_DUMP_KW)
    with endpoint() as (ep, state, sink):
        ep._on_line(b'{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"x","arguments":{"v":NaN}}}')
        r = responses(sink)[-1]
        ok("input NaN constant -> -32700 parse error",
           r.get("error", {}).get("code") == PARSE_ERROR and not state["forwarded"], r)
        ep._on_line(b'{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x","arguments":{"v":1e400}}}')
        r = responses(sink)[-1]
        ok("input overflow float -> -32602 non-finite",
           r.get("id") == 2 and r.get("error", {}).get("code") == INVALID_PARAMS
           and "non-finite" in err_text(r) and not state["forwarded"], r)
    with endpoint() as (ep, state, sink):
        for i, bad in enumerate((float("nan"), float("inf"), float("-inf")), 1):
            ep.result_from_nvimcp({"mcp_id": i, "what": "call_tool"}, {"result": {"x": bad}})
        rs = responses(sink)
        ok("NaN/Infinity nvim results become -32603 serialization errors, valid JSON",
           len(rs) == 3
           and all(x.get("error", {}).get("code") == INTERNAL_ERROR and "serialize" in err_text(x) for x in rs)
           and b"NaN" not in bytes(sink) and b"Infinity" not in bytes(sink), rs)
    with endpoint() as (ep, state, sink):
        ep.send_result(9, {"x": float("nan")})
        r = responses(sink)[-1]
        ok("direct send with NaN falls back to safe -32603 response",
           r.get("id") == 9 and r.get("error", {}).get("code") == INTERNAL_ERROR, r)


def t_unserializable_nvim_result():
    with endpoint() as (ep, state, sink):
        ep.result_from_nvimcp({"mcp_id": 1, "what": "call_tool"}, {"result": {"b": b"\xff"}})
        r = responses(sink)[-1]
        ok("call_tool bytes result -> -32603 serialization error",
           r.get("id") == 1 and r.get("error", {}).get("code") == INTERNAL_ERROR
           and "serialize" in err_text(r), r)
        ep.result_from_nvimcp({"mcp_id": 2, "what": "call_tool"}, {"result": {"s": "\ud800"}})
        r = responses(sink)[-1]
        ok("call_tool lone-surrogate result -> -32603 serialization error",
           r.get("id") == 2 and r.get("error", {}).get("code") == INTERNAL_ERROR
           and "serialize" in err_text(r), r)
        ep.result_from_nvimcp({"mcp_id": 3, "what": "list_tools"}, {"tools": [{"name": b"x"}]})
        r = responses(sink)[-1]
        ok("list_tools unserializable payload -> safe fallback -32603",
           r.get("id") == 3 and r.get("error", {}).get("code") == INTERNAL_ERROR, r)
        ep.result_from_nvimcp({"mcp_id": 4, "what": "call_tool"}, {"result": {"b": "é"}})
        r = responses(sink)[-1]
        ok("normal UTF-8 result still compact JSON with non-ascii preserved",
           r.get("id") == 4 and r["result"]["content"][0]["text"] == '{"b":"é"}', r)
    with endpoint() as (ep, state, sink):
        ep.send_result("\ud800", {})
        ep.send_result(5, {"s": "\ud800"})
        rs = responses(sink)
        ok("reflection of lone surrogate falls back to safe -32603 responses",
           len(rs) == 2
           and rs[0].get("id") is None and rs[0].get("error", {}).get("code") == INTERNAL_ERROR
           and rs[1].get("id") == 5 and rs[1].get("error", {}).get("code") == INTERNAL_ERROR, rs)


def t_terminated_oversize_line():
    with endpoint() as (ep, state, sink):
        ep.max_line = 64
        big = (b'{"jsonrpc":"2.0","id":1,"method":"ping","params":{"pad":"'
               + b"x" * 80 + b'"}}\n')
        follow = b'{"jsonrpc":"2.0","id":2,"method":"ping"}\n'
        chunks = iter([big + follow])
        orig_read = mcp_mod.os.read
        mcp_mod.os.read = lambda fd, n: next(chunks)
        try:
            ep.poll()
        finally:
            mcp_mod.os.read = orig_read
        rs = responses(sink)
        ok("oversized newline-terminated line -> -32600 exact limit text",
           len(rs) == 1 and rs[0].get("id") is None
           and rs[0].get("error", {}).get("code") == INVALID_REQUEST
           and err_text(rs[0]) == "stdin line exceeds 64 bytes; closing", rs)
        ok("oversized terminated line is not dispatched and closes via EOF path",
           state["eof"] == 1 and state["forwarded"] == [], state)
    with endpoint() as (ep, state, sink):
        line = b'{"jsonrpc":"2.0","id":3,"method":"ping"}'
        ep.max_line = len(line)
        chunks = iter([line + b"\n"])
        orig_read = mcp_mod.os.read
        mcp_mod.os.read = lambda fd, n: next(chunks)
        try:
            ep.poll()
        finally:
            mcp_mod.os.read = orig_read
        rs = responses(sink)
        ok("line exactly at max_line still accepted",
           len(rs) == 1 and rs[0].get("id") == 3 and rs[0].get("result") == {}, rs)


def main():
    for t in [
            t_oversize_int_rejected,
            t_lone_surrogate_rejected,
            t_deep_json_rejected,
            t_nan_and_input_constants_safe,
            t_unserializable_nvim_result,
            t_terminated_oversize_line,
    ]:
        t()
    if n_fail > 0:
        print("mcp hardening tests: %d failures" % n_fail)
        sys.exit(1)
    print("mcp hardening tests: all passed")


try:
    main()
except Exception:
    import traceback
    traceback.print_exc()
    print("mcp hardening tests: aborted")
    sys.exit(1)
