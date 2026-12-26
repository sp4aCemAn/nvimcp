#!/usr/bin/env python3

# Characterization tests for the proxy state machine: parking, connect retry,
# wait windows, timeouts, health handling, framing, and death/reconnect.
# No KNOWN-ISSUE pins remain: bug A (stale wait window) was fixed in
# Phase 1a and bug B (EOF honesty) in Phase 1b; their pins were flipped in
# the same commits as the fixes. When adding a new pin for a found bug,
# mark it KNOWN-ISSUE and flip it only together with the production fix.
#
# Phase 2 error model (pinned here): -32001 session unavailable (not found,
# refused, unreachable, gone), -32002 session operation timed out, -32603
# reserved for nvim-side internal faults (rpc failures, malformed tool
# replies), standard -32700/-32602/-32601 for client-side framing. Phase 3:
# batch arrays and id-bearing dicts without a method string are refused
# with -32600 (never dropped silently); oversized unterminated stdin lines
# and impossible nvim frames are capped and fatal.
#
# Run: python3 tests/statemachine_test.py

import errno
import json
import os
import selectors
import signal
import sys
import types
from contextlib import contextmanager

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "proxy"))

from nvimcp_proxy import app as app_mod
from nvimcp_proxy import bridge as bridge_mod
from nvimcp_proxy import mcp as mcp_mod
from nvimcp_proxy import mp as mp_mod
from nvimcp_proxy.app import NvimcpProxy, CONNECT_RETRY, SELECT_TICK
from nvimcp_proxy.bridge import HEALTH_LUA, NVIMCP_RPC_LUA
from nvimcp_proxy.errors import NoSessionError, ProxyError
from nvimcp_proxy.mp import mp_decode_one, mp_encode

n_fail = 0


def ok(name, cond, detail=""):
	global n_fail
	print(("PASS %s" if cond else "FAIL %s") % name + ("" if cond else ": " + str(detail)[:300]))
	if not cond:
		n_fail += 1


class Clock:
	def __init__(self, now=1000.0):
		self.now = now

	def monotonic(self):
		return self.now

	def advance(self, dt):
		self.now += dt


class FakeBuffer:
	def __init__(self, sink):
		self.sink = sink
		self.raise_on_write = False

	def write(self, data):
		if self.raise_on_write:
			raise BrokenPipeError(32, "broken pipe")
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


class FakeSelector:
	def __init__(self):
		self.registered = []
		self.interests = {}
		self.register_error = None
		self.modify_error = None
		self.select_script = []

	def register(self, fileobj, events, data):
		if self.register_error:
			raise self.register_error
		self.registered.append((fileobj, data))
		self.interests[fileobj] = events

	def modify(self, fileobj, events, data):
		if self.modify_error:
			raise self.modify_error
		if fileobj not in self.interests:
			raise KeyError(fileobj)
		self.interests[fileobj] = events
		self.registered = [(f, data if f is fileobj else d) for f, d in self.registered]

	def unregister(self, fileobj):
		self.registered = [r for r in self.registered if r[0] is not fileobj]
		self.interests.pop(fileobj, None)

	def events_for(self, fileobj):
		return self.interests.get(fileobj)

	def select(self, timeout=None):
		if not self.select_script:
			return []
		item = self.select_script.pop(0)
		return item() if callable(item) else item

	def close(self):
		pass


class FakeSocket:
	def __init__(self, chunks=()):
		self._chunks = list(chunks)
		self.sent = []
		self.path = None
		self.closed = False
		self.connect_error = None
		self.recv_error = None
		self.send_error = None
		self.block_writes = False
		self.send_limit = None
		self.send_steps = []
		self.send_calls = 0

	def settimeout(self, t):
		self.timeout = t

	def connect(self, path):
		if self.connect_error:
			raise self.connect_error
		self.path = path

	def setblocking(self, b):
		self.blocking = b

	def send(self, data):
		self.send_calls += 1
		if self.send_steps:
			step = self.send_steps.pop(0)
			if isinstance(step, BaseException):
				raise step
			n = len(data) if step is None else min(len(data), int(step))
			if n > 0:
				self.sent.append(bytes(data[:n]))
			return n
		if self.send_error:
			raise self.send_error
		if self.block_writes:
			raise BlockingIOError(errno.EAGAIN, "Resource temporarily unavailable")
		n = len(data) if self.send_limit is None else min(len(data), self.send_limit)
		if n > 0:
			self.sent.append(bytes(data[:n]))
		return n

	def sendall(self, data):
		raise AssertionError("bridge must use nonblocking send(), not sendall()")

	def recv(self, n):
		if self.recv_error:
			raise self.recv_error
		return self._chunks.pop(0) if self._chunks else b""

	def close(self):
		self.closed = True


@contextmanager
def env(wait=10.0, timeout=30.0):
	"""A proxy with a fake clock, fake stdout, and a fake selector.

	The real selector created in __init__ is closed immediately; no real fds
	are used because bridge.connect runs against FakeSocket (see
	patched_socket)."""
	clock = Clock()
	sink = bytearray()
	old = (sys.stdout, app_mod.time, bridge_mod.time)
	stub = types.SimpleNamespace(monotonic=clock.monotonic)
	sys.stdout = FakeStdout(sink)
	app_mod.time = stub
	bridge_mod.time = stub
	args = types.SimpleNamespace(
		socket=None, pid=None, sessions_file=None, skip_ancestry=True,
		timeout=timeout, wait=wait, debug=False,
	)
	p = NvimcpProxy(args)
	real_sel = p.sel
	p.sel = FakeSelector()
	p.bridge.sel = p.sel
	real_sel.close()
	try:
		yield p, clock, sink
	finally:
		sys.stdout, app_mod.time, bridge_mod.time = old


@contextmanager
def patched_socket(s):
	orig = bridge_mod.socket.socket
	bridge_mod.socket.socket = lambda *a, **k: s
	try:
		yield
	finally:
		bridge_mod.socket.socket = orig


@contextmanager
def patched_sockets(socks):
	it = iter(socks)
	orig = bridge_mod.socket.socket
	bridge_mod.socket.socket = lambda *a, **k: next(it)
	try:
		yield
	finally:
		bridge_mod.socket.socket = orig


@contextmanager
def patched_mp_encode(fn):
	orig = bridge_mod.mp_encode
	bridge_mod.mp_encode = fn
	try:
		yield
	finally:
		bridge_mod.mp_encode = orig


@contextmanager
def no_nan_json():
	kw = bridge_mod.JSON_DUMP_KW
	had = "allow_nan" in kw
	old = kw.get("allow_nan")
	kw["allow_nan"] = False
	try:
		yield
	finally:
		if had:
			kw["allow_nan"] = old
		else:
			kw.pop("allow_nan", None)


def scripted_run(p, script):
	sel = p.sel
	sel.select_script = list(script)
	old_int = signal.getsignal(signal.SIGINT)
	old_term = signal.getsignal(signal.SIGTERM)
	try:
		return p.run()
	finally:
		signal.signal(signal.SIGINT, old_int)
		signal.signal(signal.SIGTERM, old_term)


def responses(sink):
	out = []
	for line in bytes(sink).decode("utf-8").split("\n"):
		if line.strip():
			out.append(json.loads(line))
	return out


def by_id(sink, mcp_id):
	for r in responses(sink):
		if r.get("id") == mcp_id:
			return r
	return None


def err_text(r):
	return (r or {}).get("error", {}).get("message", "")


def client(p, mcp_id, method, params=None):
	p.mcp._on_line(json.dumps(
		{"jsonrpc": "2.0", "id": mcp_id, "method": method, "params": params or {}}
	).encode("utf-8"))


def feed(p, sock, *msgs):
	sock._chunks.append(b"".join(mp_encode(m) for m in msgs))
	p.bridge.poll()


def establish(p, sock):
	"""Connect + health handshake with no client requests in flight.
	Health takes msgid 1; the first tool request afterwards takes msgid 2."""
	p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 4242}
	with patched_socket(sock):
		p._connect()
	feed(p, sock, [1, 1, None, True])


def no_session(p, msg="no nvimcp sessions found in /fake-default"):
	"""discovery failures surface as NoSessionError since Phase 2; helpers
	must raise what discovery.py actually raises now."""
	def boom():
		raise NoSessionError(msg)
	p.finder.discover = boom


def t_heuristic_binding_superseded_by_exact():
	with env() as (p, clock, sink):
		old_sock = FakeSocket()
		new_sock = FakeSocket()
		calls = []
		old = {"socket": "/old.sock", "pid": 111, "cwd": "/repo", "_match": "related"}
		new = {"socket": "/new.sock", "pid": 222, "cwd": "/repo/sub", "_match": "exact"}

		def discover():
			calls.append(1)
			return old if len(calls) == 1 else new

		p.finder.discover = discover
		with patched_sockets([old_sock, new_sock]):
			p._connect()
			feed(p, old_sock, [1, 1, None, True])
			client(p, 1, "tools/list")
			ok("heuristic binding switched to exact-cwd session",
				old_sock.closed and p.bridge.sock is new_sock and not p.bridge.connected,
				(old_sock.closed, p.bridge.sock is new_sock, p.bridge.connected))
			ok("current request parked during exact health probe",
				p.parked == [(1, "list_tools", {})] and not responses(sink),
				(p.parked, responses(sink)))
			ok("no tool frame sent to old heuristic session",
				len(old_sock.sent) == 1, old_sock.sent)
			hello, _off = mp_decode_one(new_sock.sent[0])
			ok("exact session receives health probe first",
				hello == [0, 2, "nvim_exec_lua", [HEALTH_LUA, []]], hello)
			feed(p, new_sock, [1, 2, None, True])
			ok("parked request replayed on exact session",
				p.bridge.connected and not p.parked and len(new_sock.sent) == 2,
				(p.bridge.connected, p.parked, len(new_sock.sent)))
			replayed, _off = mp_decode_one(new_sock.sent[1])
			ok("replayed list_tools targets exact session",
				replayed == [0, 3, "nvim_exec_lua", [NVIMCP_RPC_LUA, ["list_tools", {}]]],
				replayed)


def t_exact_binding_kept_when_same():
	with env() as (p, clock, sink):
		s = FakeSocket()
		calls = []

		def discover():
			calls.append(1)
			return {"socket": "/exact.sock", "pid": 1, "_match": "exact"}

		p.finder.discover = discover
		with patched_socket(s):
			p._connect()
		feed(p, s, [1, 1, None, True])
		client(p, 1, "tools/list")
		client(p, 2, "tools/list")
		ok("exact binding stays on same socket across calls",
			len(calls) == 2 and len(s.sent) == 3 and p.bridge.connected,
			(calls, len(s.sent), p.bridge.connected))


def t_exact_binding_superseded_by_newer_exact():
	with env() as (p, clock, sink):
		old_sock = FakeSocket()
		new_sock = FakeSocket()
		old = {"socket": "/old.sock", "pid": 111, "_match": "exact", "registered_at": 10, "_mtime": 1.0}
		new = {"socket": "/new.sock", "pid": 222, "_match": "exact", "registered_at": 20, "_mtime": 2.0}
		state = {"target": old}
		p.finder.discover = lambda: state["target"]
		with patched_sockets([old_sock, new_sock]):
			p._connect()
			feed(p, old_sock, [1, 1, None, True])
			state["target"] = new
			client(p, 1, "tools/list")
			ok("newer exact session closes old exact binding",
				old_sock.closed and p.bridge.sock is new_sock and len(p.parked) == 1
				and len(new_sock.sent) == 1,
				(old_sock.closed, p.bridge.sock is new_sock, p.parked, len(new_sock.sent)))
			feed(p, new_sock, [1, 2, None, True])
			ok("request replayed on newer exact session",
				p.bridge.connected and not p.parked and len(new_sock.sent) == 2,
				(p.bridge.connected, p.parked, len(new_sock.sent)))


def t_exact_binding_superseded_by_ancestry():
	with env() as (p, clock, sink):
		old_sock = FakeSocket()
		new_sock = FakeSocket()
		old = {"socket": "/old.sock", "pid": 111, "_match": "exact", "registered_at": 999, "_mtime": 9.0}
		new = {"socket": "/anc.sock", "pid": 333, "_match": "ancestry", "registered_at": 1, "_mtime": 1.0}
		state = {"target": old}
		p.finder.discover = lambda: state["target"]
		with patched_sockets([old_sock, new_sock]):
			p._connect()
			feed(p, old_sock, [1, 1, None, True])
			state["target"] = new
			client(p, 1, "tools/list")
			ok("pid ancestry supersedes exact cwd binding regardless of recency",
				old_sock.closed and p.bridge.sock is new_sock and len(p.parked) == 1
				and len(new_sock.sent) == 1,
				(old_sock.closed, p.bridge.sock is new_sock, p.parked, len(new_sock.sent)))
			feed(p, new_sock, [1, 2, None, True])
			ok("request replayed on ancestry session",
				p.bridge.connected and not p.parked and len(new_sock.sent) == 2,
				(p.bridge.connected, p.parked, len(new_sock.sent)))


def t_heuristic_supersede_waits_for_idle():
	with env() as (p, clock, sink):
		old_sock = FakeSocket()
		new_sock = FakeSocket()
		old = {"socket": "/old.sock", "pid": 111, "_match": "sole"}
		new = {"socket": "/new.sock", "pid": 222, "_match": "exact"}
		state = {"target": old}
		calls = []

		def discover():
			calls.append(1)
			return state["target"]

		p.finder.discover = discover
		with patched_sockets([old_sock, new_sock]):
			p._connect()
			feed(p, old_sock, [1, 1, None, True])
			client(p, 1, "tools/list")
			ok("heuristic call with no better session stays on current bind",
				len(calls) == 2 and p.bridge.sock is old_sock and len(old_sock.sent) == 2,
				(calls, p.bridge.sock is old_sock, len(old_sock.sent)))
			state["target"] = new
			client(p, 2, "tools/list")
			ok("in-flight request prevents switching mid-stream",
				len(calls) == 2 and p.bridge.sock is old_sock and len(old_sock.sent) == 3,
				(calls, p.bridge.sock is old_sock, len(old_sock.sent)))
			ok("second heuristic request queued on old session",
				not new_sock.sent and not p.parked,
				(new_sock.sent, p.parked))
			feed(p, old_sock, [1, 2, None, {"tools": []}], [1, 3, None, {"tools": []}])
			ok("old session responses complete before switch",
				len(responses(sink)) == 2 and p.bridge.sock is old_sock,
				(responses(sink), p.bridge.sock is old_sock))
			client(p, 3, "tools/list")
			ok("idle heuristic binding switches on next call",
				old_sock.closed and p.bridge.sock is new_sock and len(new_sock.sent) == 1
				and p.parked == [(3, "list_tools", {})],
				(old_sock.closed, p.bridge.sock is new_sock, len(new_sock.sent), p.parked))
			feed(p, new_sock, [1, 4, None, True])
			feed(p, new_sock, [1, 5, None, {"tools": []}])
			ok("switched request completes on exact session",
				by_id(sink, 3) is not None and len(responses(sink)) == 3,
				responses(sink))


def t_heuristic_supersede_keeps_binding_on_bad_rediscovery():
	with env() as (p, clock, sink):
		s = FakeSocket()
		old = {"socket": "/old.sock", "pid": 111, "_match": "fallback"}
		state = {"mode": "ambiguous"}
		p.finder.discover = lambda: old
		with patched_socket(s):
			p._connect()
		feed(p, s, [1, 1, None, True])

		def rediscover():
			if state["mode"] == "ambiguous":
				raise NoSessionError("several nvimcp sessions equally related")
			return {"socket": "/closer.sock", "pid": 333, "_match": "related"}

		p.finder.discover = rediscover
		client(p, 1, "tools/list")
		ok("ambiguous rediscovery keeps healthy heuristic binding",
			p.bridge.sock is s and p.bridge.connected and len(s.sent) == 2
			and not responses(sink),
			(p.bridge.sock is s, len(s.sent), responses(sink)))
		state["mode"] = "closer-related"
		client(p, 2, "tools/list")
		ok("non-exact rediscovery does not replace heuristic binding",
			p.bridge.sock is s and len(s.sent) == 3, len(s.sent))
		feed(p, s, [1, 2, None, {"tools": []}], [1, 3, None, {"tools": []}])
		ok("both calls complete on preserved binding",
			by_id(sink, 1) is not None and by_id(sink, 2) is not None, responses(sink))


def t_explicit_bindings_not_superseded():
	for match in ("socket", "pid", "ancestry", "nvim", None):
		with env() as (p, clock, sink):
			s = FakeSocket()
			calls = []
			target = {"socket": "/held.sock", "pid": 111}
			if match is not None:
				target["_match"] = match

			def discover(t=target, c=calls):
				c.append(1)
				if len(c) == 1:
					return t
				return {"socket": "/new.sock", "pid": 222, "_match": "exact"}

			p.finder.discover = discover
			with patched_socket(s):
				p._connect()
			feed(p, s, [1, 1, None, True])
			client(p, 1, "tools/list")
			ok("binding %r is not superseded by exact-cwd session" % (match,),
				len(calls) == 1 and p.bridge.sock is s and len(s.sent) == 2,
				(calls, p.bridge.sock is s, len(s.sent)))


def t_supersede_connect_failure_parks_and_retries():
	with env() as (p, clock, sink):
		old_sock = FakeSocket()
		bad_sock = FakeSocket()
		bad_sock.connect_error = OSError("refused")
		new_sock = FakeSocket()
		old = {"socket": "/old.sock", "pid": 111, "_match": "related"}
		new = {"socket": "/new.sock", "pid": 222, "_match": "exact"}
		state = {"target": old}
		p.finder.discover = lambda: state["target"]
		with patched_sockets([old_sock, bad_sock, new_sock]):
			p._connect()
			feed(p, old_sock, [1, 1, None, True])
			state["target"] = new
			client(p, 1, "tools/list")
			ok("failed exact connect closes old binding and parks request",
				old_sock.closed and p.bridge.sock is None and len(p.parked) == 1
				and p.connect_started == clock.now
				and "cannot connect to nvim socket" in (p.last_connect_err or ""),
				(old_sock.closed, p.bridge.sock, p.parked, p.connect_started, p.last_connect_err))
			ok("no error emitted while wait window armed", not responses(sink), responses(sink))
			clock.advance(CONNECT_RETRY)
			p._pump_connect()
			ok("pump retries and connects exact session",
				p.bridge.sock is new_sock and len(new_sock.sent) == 1,
				(p.bridge.sock is new_sock, len(new_sock.sent)))
			feed(p, new_sock, [1, 2, None, True])
			ok("parked request replayed after retry success",
				p.bridge.connected and not p.parked and len(new_sock.sent) == 2,
				(p.bridge.connected, p.parked, len(new_sock.sent)))


def t_initialize_local():
	with env() as (p, clock, sink):
		client(p, 1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})
		client(p, 2, "ping")
		client(p, 3, "prompts/list")
		client(p, 4, "resources/list")
		client(p, 5, "resources/templates/list")
		client(p, 6, "logging/setLevel", {"level": "info"})
		rs = responses(sink)
		ok("local methods answered without nvim", len(rs) == 6 and not p.parked and not p.bridge.connected, rs)
		init = by_id(sink, 1)
		ok("initialize echoes protocol version", init["result"]["protocolVersion"] == "2025-06-18", init)
		ok("initialize serverInfo", init["result"]["serverInfo"] == {"name": "nvimcp", "version": "0.2.0"}, init)
		ok("initialize capabilities", init["result"]["capabilities"] == {"tools": {"listChanged": False}}, init)
		expected_instructions = (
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
		ok("instructions present and pinned",
			init["result"].get("instructions") == expected_instructions, init)


def t_initialize_defaults():
	with env() as (p, clock, sink):
		client(p, 1, "initialize", {})
		ok("missing protocolVersion -> default",
			by_id(sink, 1)["result"]["protocolVersion"] == "2024-11-05", responses(sink))


def t_malformed_input():
	with env() as (p, clock, sink):
		p.mcp._on_line(b"{oops")
		client(p, 1, "tools/call", {})
		client(p, 2, "tools/call", {"name": "x", "arguments": "not-a-dict"})
		client(p, 3, "bogus/method")
		p.mcp._on_line(b'{"jsonrpc": "2.0", "method": "notifications/initialized"}')
		p.mcp._on_line(b'{"jsonrpc": "2.0", "id": 9}')
		p.mcp._on_line(b'[{"jsonrpc": "2.0", "id": 10, "method": "ping"}]')
		p.mcp._on_line(b'5')
		p.mcp._on_line(b'{"foo": "bar"}')
		rs = responses(sink)
		ok("parse error -32700 with null id",
			by_id(sink, None)["error"]["code"] == -32700, rs)
		ok("missing name -32602",
			by_id(sink, 1)["error"]["code"] == -32602 and "params.name" in err_text(by_id(sink, 1)), rs)
		ok("bad arguments -32602",
			by_id(sink, 2)["error"]["code"] == -32602 and "must be an object" in err_text(by_id(sink, 2)), rs)
		ok("unknown method -32601",
			by_id(sink, 3)["error"]["code"] == -32601 and "bogus/method" in err_text(by_id(sink, 3)), rs)
		ok("id-bearing dict without method -> -32600 with its id (Phase 3: no silent drops)",
			by_id(sink, 9)["error"]["code"] == -32600 and "method" in err_text(by_id(sink, 9)), by_id(sink, 9))
		ok("batch array -> -32600 refused (removed from the protocol in 2025-06-18)",
			sum(1 for r in rs if r.get("id") is None and r.get("error", {}).get("code") == -32600
				and "batch" in err_text(r)) == 1, rs)
		ok("notification, scalar and id-less/method-less dict ignored; nothing parked",
			len(rs) == 6 and not p.parked, rs)


def t_park_then_replay_in_order():
	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 4242}
		with patched_socket(s):
			client(p, 1, "tools/list")
			client(p, 2, "tools/call", {"name": "buffer_read", "arguments": {}})
		ok("requests park while health pending", len(p.parked) == 2 and not responses(sink), p.parked)
		hello, _off = mp_decode_one(s.sent[0])
		ok("first frame is the health probe",
			hello == [0, 1, "nvim_exec_lua", [HEALTH_LUA, []]], hello)
		feed(p, s, [1, 1, None, True])
		ok("parked replayed FIFO after health OK",
			p.parked == [] and p.bridge.connected and len(s.sent) == 3, (p.parked, len(s.sent)))
		call, _off = mp_decode_one(s.sent[2])
		ok("replayed call keeps original params",
			call == [0, 3, "nvim_exec_lua", [NVIMCP_RPC_LUA, ["call_tool", {"name": "buffer_read", "arguments": {}}]]], call)
		feed(p, s, [1, 3, None, {"result": {"z": 1}}], [1, 2, None, {"tools": []}])
		ok("client responses follow nvim response order, not request order",
			[r["id"] for r in responses(sink)] == [2, 1], responses(sink))
		ok("call result json-dumped",
			by_id(sink, 2)["result"]["content"][0]["text"] == '{"z":1}', responses(sink))


def t_stdin_line_cap():
	# Phase 3: an unterminated client line over the cap is reported and
	# closes the session instead of buffering forever.
	with env() as (p, clock, sink):
		p.mcp.max_line = 64
		chunks = iter([b"x" * 80])
		orig_read = mcp_mod.os.read
		mcp_mod.os.read = lambda fd, n: next(chunks)
		try:
			p.mcp.poll()
		finally:
			mcp_mod.os.read = orig_read
		r = by_id(sink, None)
		ok("oversized unterminated line -> -32600 with exact limit text",
			r is not None and r["error"]["code"] == -32600 and "exceeds 64 bytes" in err_text(r), r)
		ok("cap routes through the EOF close path (exit 0)", p.exit_code == 0, p.exit_code)


def t_bridge_frame_cap():
	# Phase 3: an nvim msgpack frame that can never complete over the cap
	# kills the connection rather than growing rx forever.
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		p.bridge.rx_limit = 32
		s._chunks.append(b"\xdb" + (10 ** 9).to_bytes(4, "big") + b"x" * 40)
		p.bridge.poll()
		r = by_id(sink, 1)
		ok("incomplete frame over cap -> exact death reason at -32001, socket closed",
			err_text(r) == "nvim msgpack frame exceeded 32 bytes"
			and r["error"]["code"] == -32001 and not p.bridge.sock, (r, p.bridge.sock))


def t_park_dedups_by_mcp_id():
	with env() as (p, clock, sink):
		p._park(5, "call_tool", {})
		p._park(5, "call_tool", {})
		p._park(6, "list_tools", {})
		ok("park dedups same mcp_id", len(p.parked) == 2, p.parked)


def t_wait_zero_fails_immediately():
	with env(wait=0.0) as (p, clock, sink):
		no_session(p, "nope")
		client(p, 1, "tools/list")
		r = by_id(sink, 1)
		ok("wait=0 -> immediate -32001 (NoSessionError.code) with discovery error text",
			r["error"]["code"] == -32001 and err_text(r) == "nope", r)
		ok("nothing parked", not p.parked, p.parked)


def t_wait_window_expiry_errors():
	with env() as (p, clock, sink):
		calls = []
		def boom():
			calls.append(clock.now)
			raise ProxyError("no nvimcp sessions found in /fake-default")
		p.finder.discover = boom
		client(p, 1, "tools/list")
		ok("parked, connect_started stamped, first error remembered",
			len(p.parked) == 1 and p.connect_started == 1000.0
			and p.last_connect_err == "no nvimcp sessions found in /fake-default" and len(calls) == 1,
			(p.parked, p.connect_started, p.last_connect_err, calls))
		p._pump_connect()
		ok("first pump retries discovery immediately", len(calls) == 2 and p.next_connect_retry == 1000.5, (calls, p.next_connect_retry))
		clock.advance(0.4)
		p._pump_connect()
		ok("pump inside CONNECT_RETRY window does not re-discover", len(calls) == 2, calls)
		clock.advance(3.0)
		p._pump_connect()
		ok("pump after CONNECT_RETRY does re-discover", len(calls) == 3, calls)
		ok("still no error before window expiry", not responses(sink), responses(sink))
		clock.advance(6.7)
		p._pump_connect()
		r = by_id(sink, 1)
		ok("window expiry sends waited-Ns error, exact text, -32001",
			err_text(r) == "no nvimcp sessions found in /fake-default (waited 10s for an nvim session)"
			and r["error"]["code"] == -32001, r)
		ok("parked cleared after expiry", not p.parked, p.parked)


def t_wait_window_rearms_after_expiry():
	# Fixed in Phase 1a (was bug A "stale wait window"): a window expiry
	# resets connect_started/retry/backoff/error, so the NEXT parked request
	# gets a real, fresh wait window.
	with env() as (p, clock, sink):
		no_session(p, "gone")
		client(p, 1, "tools/list")
		clock.advance(10.1)
		p._pump_connect()
		ok("first request failed after its own window", by_id(sink, 1) is not None, responses(sink))
		ok("expiry reset the window state",
			p.connect_started is None and p.last_connect_err is None and p.next_connect_retry == 0.0,
			(p.connect_started, p.last_connect_err, p.next_connect_retry))
		client(p, 2, "tools/list")
		p._pump_connect()
		ok("second request parks in a FRESH window (no instant fail)",
			by_id(sink, 2) is None and p.connect_started == 1010.1, (responses(sink), p.connect_started))
		clock.advance(10.1)
		p._pump_connect()
		ok("second request gets its own waited-Ns error at -32001",
			"waited 10s" in err_text(by_id(sink, 2))
			and by_id(sink, 2)["error"]["code"] == -32001 and not p.parked
			and p.connect_started is None, (by_id(sink, 2), p.connect_started))


def t_window_resets_on_ready():
	# Fixed in Phase 1a: health-ready clears the window so a later failed
	# episode re-arms from scratch instead of inheriting a stale stamp.
	with env() as (p, clock, sink):
		calls = []
		def failing():
			calls.append(1)
			raise ProxyError("gone")
		p.finder.discover = failing
		client(p, 1, "tools/list")
		ok("failed discovery armed the window",
			p.connect_started == 1000.0 and p.last_connect_err == "gone", (p.connect_started, p.last_connect_err))
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
		clock.advance(CONNECT_RETRY)
		with patched_socket(s):
			p._pump_connect()
		ok("retry connected; window stays armed until health resolves",
			p.bridge.sock is not None and p.connect_started == 1000.0, p.connect_started)
		feed(p, s, [1, 1, None, True])
		ok("health-ready reset the window and replayed parked",
			p.connect_started is None and p.last_connect_err is None
			and p.next_connect_retry == 0.0 and not p.parked,
			(p.connect_started, p.last_connect_err, p.next_connect_retry, p.parked))
		s._chunks.append(b"")
		p.bridge.poll()
		ok("death reset the window too",
			not p.bridge.sock and p.connect_started is None and p.next_connect_retry == 0.0,
			(p.bridge.sock, p.connect_started))
		p.finder.discover = failing
		client(p, 2, "tools/list")
		ok("a post-death park re-arms a fresh window",
			len(calls) == 2 and p.connect_started == clock.now and p.parked == [(2, "list_tools", {})],
			(calls, p.connect_started, p.parked))


def t_health_false_and_err():
	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 4242}
		with patched_socket(s):
			client(p, 1, "tools/list")
		feed(p, s, [1, 1, None, False])
		r = by_id(sink, 1)
		ok("health False -> parked fail with :NvimcpStart reason at -32001, socket closed",
			"NvimcpStart" in err_text(r) and r["error"]["code"] == -32001
			and not p.bridge.sock and not p.bridge.connected, r)
	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 4242}
		with patched_socket(s):
			client(p, 1, "tools/list")
		feed(p, s, [1, 1, {"message": "module 'nvimcp' not found"}, None])
		r = by_id(sink, 1)
		ok("health error + plugin-not-found hint",
			"nvim rejected the nvimcp health check" in err_text(r)
			and "does not have the nvimcp plugin loaded" in err_text(r), r)


def t_call_tool_error_is_error_result():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		feed(p, s, [1, 2, None, {"error": "boom"}])
		r = by_id(sink, 1)
		ok("call_tool nvimcp error becomes isError content (not protocol error)",
			r["result"]["isError"] is True and r["result"]["content"][0]["text"] == "boom", r)


def t_non_tool_error_is_protocol_error():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/list")
		feed(p, s, [1, 2, None, {"error": "boom"}])
		r = by_id(sink, 1)
		ok("list_tools nvimcp error becomes -32603 with verbatim text",
			r["error"]["code"] == -32603 and err_text(r) == "boom", r)


def t_tools_passthrough():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/list")
		feed(p, s, [1, 2, None, {"tools": [{"name": "t"}]}])
		ok("list_tools passes tools through",
			by_id(sink, 1)["result"]["tools"] == [{"name": "t"}], by_id(sink, 1))
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/list")
		feed(p, s, [1, 2, None, {"tools": "wrong"}])
		ok("list_tools non-list tools -> []",
			by_id(sink, 1)["result"]["tools"] == [], by_id(sink, 1))


def t_non_dict_result():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		feed(p, s, [1, 2, None, "surprise"])
		ok("non-dict result -> unexpected response error",
			"unexpected response for call_tool" in err_text(by_id(sink, 1)), by_id(sink, 1))


def t_rpc_level_error():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		feed(p, s, [1, 2, {"message": "kaboom"}, None])
		ok("rpc-level err (non-health) -> -32603 nvim rpc failed",
			by_id(sink, 1)["error"]["code"] == -32603 and err_text(by_id(sink, 1)) == "nvim rpc failed: kaboom",
			by_id(sink, 1))
		ok("rpc-level error does NOT kill the connection", p.bridge.connected and p.bridge.sock is s, p.bridge.connected)


def t_call_result_encoding():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		feed(p, s, [1, 2, None, {"result": {"a": [1, 2], "b": "é"}}])
		ok("call_tool result json-dumped compact, non-ascii preserved",
			by_id(sink, 1)["result"]["content"][0]["text"] == '{"a":[1,2],"b":"é"}', by_id(sink, 1))


def t_ignores_odd_frames():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		feed(p, s, [2], [0, 5, "m", [1]], [1, 999, None, {"result": 1}])
		ok("short/non-response/unknown-msgid frames ignored without output",
			not responses(sink), responses(sink))


def t_mcp_request_timeout():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		clock.advance(31.0)
		p.bridge.check_timeouts(clock.monotonic())
		r = by_id(sink, 1)
		ok("mcp request timeout text exact at -32002",
			err_text(r) == "nvim rpc timed out after 30s (call_tool)"
			and r["error"]["code"] == -32002, r)
		ok("timed-out request dropped from pending, connection kept",
			not p.bridge.pending and p.bridge.connected, (p.bridge.pending, p.bridge.connected))


def t_health_timeout_kills_session():
	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 4242}
		with patched_socket(s):
			client(p, 1, "tools/list")
		clock.advance(31.0)
		p.bridge.check_timeouts(clock.monotonic())
		r = by_id(sink, 1)
		ok("health timeout kills parked with exact reason at -32002",
			err_text(r) == "nvim health check timed out" and r["error"]["code"] == -32002
			and not p.bridge.sock and not p.parked, r)


def t_partial_frames():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		frame = mp_encode([1, 2, None, {"result": 1}])
		s._chunks.append(frame[:3])
		p.bridge.poll()
		ok("partial frame buffers without response",
			not by_id(sink, 1) and len(p.bridge.rx) == 3, (responses(sink), bytes(p.bridge.rx)))
		s._chunks.append(frame[3:])
		p.bridge.poll()
		ok("completing frame decodes and replies",
			by_id(sink, 1)["result"]["content"][0]["text"] == "1", responses(sink))


def t_concatenated_frames():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "a"})
		client(p, 2, "tools/call", {"name": "b"})
		feed(p, s, [1, 2, None, {"result": 1}], [1, 3, None, {"result": 2}])
		ok("concatenated frames both processed in one poll",
			by_id(sink, 1)["result"]["content"][0]["text"] == "1"
			and by_id(sink, 2)["result"]["content"][0]["text"] == "2", responses(sink))


def t_socket_death_paths():
	cases = [
		("recv empty", [], None, "nvim session disconnected"),
		("recv OSError", [], OSError("ebadf"), "nvim socket error: ebadf"),
		("decode error", [b"\xc1"], None, "msgpack decode error: bad msgpack byte 0xc1"),
	]
	for label, chunks, recv_err, want in cases:
		with env() as (p, clock, sink):
			s = FakeSocket()
			establish(p, s)
			client(p, 1, "tools/call", {"name": "x"})
			s._chunks.extend(chunks)
			s.recv_error = recv_err
			p.bridge.poll()
			ok("death path %s: exact reason at -32001, socket closed" % label,
				err_text(by_id(sink, 1)) == want and by_id(sink, 1)["error"]["code"] == -32001
				and not p.bridge.sock, (by_id(sink, 1), want))


def t_send_failure():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		s.send_error = OSError("write boom")
		client(p, 1, "tools/call", {"name": "x"})
		ok("send OSError -> die with write-failed reason at -32001, pending cleared",
			err_text(by_id(sink, 1)) == "nvim socket write failed: write boom"
			and by_id(sink, 1)["error"]["code"] == -32001
			and not p.bridge.sock and not p.bridge.pending, (by_id(sink, 1), p.bridge.pending))


def t_died_fails_parked_and_pending():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		p._park(2, "list_tools", {})
		s._chunks.append(b"")
		p.bridge.poll()
		ok("die fails pending AND parked with the same reason and code",
			err_text(by_id(sink, 1)) == "nvim session disconnected"
			and err_text(by_id(sink, 2)) == "nvim session disconnected"
			and by_id(sink, 1)["error"]["code"] == -32001 == by_id(sink, 2)["error"]["code"]
			and not p.parked, responses(sink))


def t_reconnect_after_death():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		s2 = FakeSocket()
		calls = []
		def discover():
			calls.append(len(calls))
			return {"socket": "/fake2.sock", "pid": 99}
		p.finder.discover = discover
		s._chunks.append(b"")
		p.bridge.poll()
		ok("connection died cleanly first", not p.bridge.sock and not p.bridge.connected, p.bridge.sock)
		with patched_socket(s2):
			client(p, 1, "tools/list")
		ok("after death, next request rediscovers and health-pings again",
			len(calls) == 1 and s2.path == "/fake2.sock" and len(s2.sent) == 1, (calls, s2.path, len(s2.sent)))
		health_msgid = p.bridge.next_msgid - 1
		feed(p, s2, [1, health_msgid, None, True])
		ok("reconnect health OK flips connected back", p.bridge.connected, p.bridge.connected)
		ok("parked request went out on the fresh connection", len(s2.sent) == 2, len(s2.sent))


def t_connect_error_translation():
	s = FakeSocket()
	s.connect_error = PermissionError(13, "denied")
	with env() as (p, clock, sink):
		p.finder.discover = lambda: {"socket": "/nope.sock", "pid": 1}
		with patched_socket(s):
			client(p, 1, "tools/list")
		ok("socket connect OSError parked with translated ProxyError text, no crash",
			len(p.parked) == 1 and "/nope.sock" in p.last_connect_err
			and "is the nvim session still alive?" in p.last_connect_err, p.last_connect_err)


def t_eof_reports_parked_without_last_ditch_connect():
	# Fixed in Phase 1b (was bug B): EOF no longer promises a "one last
	# discovery try". It reports the pending discovery error to every parked
	# request, resets the window, and exits — deterministically, because a
	# fresh async connect could never complete before the loop tears down.
	with env() as (p, clock, sink):
		calls = []
		def boom():
			calls.append(clock.now)
			raise ProxyError("gone")
		p.finder.discover = boom
		client(p, 1, "tools/list")
		p._pump_connect()
		ok("retry slot taken by pump", len(calls) == 2 and p.next_connect_retry > clock.now, (calls, p.next_connect_retry))
		p._on_stdin_eof()
		ok("EOF attempts no further discovery (by design)", len(calls) == 2, calls)
		ok("EOF flush reports raw last_connect_err per parked id at -32001 and resets window",
			err_text(by_id(sink, 1)) == "gone" and by_id(sink, 1)["error"]["code"] == -32001
			and not p.parked and p.connect_started is None and p.last_connect_err is None,
			(by_id(sink, 1), p.connect_started, p.last_connect_err))
		ok("EOF exits 0", p.exit_code == 0, p.exit_code)


def t_eof_with_gate_eligible_reports_instead_of_connecting():
	# Fixed in Phase 1b (bug B twin): previously, if the retry gate had
	# elapsed, EOF would start a doomed connect and silently drop parked
	# requests. Now EOF always reports them.
	with env() as (p, clock, sink):
		no_session(p, "gone")
		client(p, 1, "tools/list")
		calls = []
		def succeed():
			calls.append(1)
			return {"socket": "/late.sock", "pid": 7}
		p.finder.discover = succeed
		clock.advance(CONNECT_RETRY + 0.1)
		p._on_stdin_eof()
		ok("EOF reports parked instead of starting a doomed connect",
			err_text(by_id(sink, 1)) == "gone" and by_id(sink, 1)["error"]["code"] == -32001
			and p.bridge.sock is None and not p.parked and p.exit_code == 0 and not calls,
			(responses(sink), p.bridge.sock, calls))


def t_eof_with_health_pending_reports_parked_generic():
	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
		with patched_socket(s):
			client(p, 1, "tools/list")
		ok("health pending, parked waiting, no error stamp",
			p.bridge.sock is s and p.last_connect_err is None, p.last_connect_err)
		p._on_stdin_eof()
		ok("EOF with pending health still reports parked (generic reason at -32001)",
			err_text(by_id(sink, 1)) == "no nvimcp session found"
			and by_id(sink, 1)["error"]["code"] == -32001 and p.exit_code == 0, by_id(sink, 1))


def t_stdout_broken_pipe_exits_1():
	with env() as (p, clock, sink):
		client(p, 1, "ping")
		sys.stdout.buffer.raise_on_write = True
		client(p, 2, "ping")
		ok("stdout write failure exits with code 1", p.exit_code == 1, p.exit_code)


def t_select_timeout_math():
	with env() as (p, clock, sink):
		ok("idle tick is SELECT_TICK", p._select_timeout() == SELECT_TICK, p._select_timeout())
		p.bridge.pending[99] = {"kind": "mcp", "mcp_id": 9, "what": "x", "deadline": clock.now + 0.2}
		ok("nearest pending deadline caps the tick", abs(p._select_timeout() - 0.2) < 1e-9, p._select_timeout())
		del p.bridge.pending[99]
		p.parked = [(1, "list_tools", {})]
		p.connect_started = clock.now
		clock.advance(9.8)
		ok("remaining wait window caps the tick", abs(p._select_timeout() - 0.2) < 1e-9, p._select_timeout())


def t_stdin_line_framing_and_eof():
	with env() as (p, clock, sink):
		chunks = iter([b'{"jsonrpc": "2.0", "id"', b': 1, "method": "ping"}\n', b""])
		orig_read = mcp_mod.os.read
		mcp_mod.os.read = lambda fd, n: next(chunks)
		try:
			p.mcp.poll()
			ok("partial stdin line held until newline", not responses(sink), responses(sink))
			p.mcp.poll()
			ok("completed line answered", by_id(sink, 1)["result"] == {}, responses(sink))
			p.mcp.poll()
			ok("EOF chunk triggers parked flush + shutdown(0)", p.exit_code == 0, p.exit_code)
		finally:
			mcp_mod.os.read = orig_read


def t_write_backpressure_buffers_until_writable():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		before = len(s.sent)
		s.block_writes = True
		client(p, 1, "tools/list")
		client(p, 2, "tools/call", {"name": "x"})
		ok("backpressure queues frames without dying or calling sendall",
			not responses(sink) and p.bridge.connected and p.bridge.sock is s
			and len(p.bridge.pending) == 2 and len(p.bridge.tx) > 0
			and len(s.sent) == before,
			(responses(sink), p.bridge.pending, bytes(p.bridge.tx), p.bridge.sock))
		ok("queued frames add selector write interest",
			p.sel.events_for(s) == (selectors.EVENT_READ | selectors.EVENT_WRITE),
			p.sel.interests)
		s.block_writes = False
		p.bridge.poll(selectors.EVENT_WRITE)
		ok("writable event drains queued frames and clears write interest",
			not p.bridge.tx and p.bridge.connected and len(p.bridge.pending) == 2
			and p.sel.events_for(s) == selectors.EVENT_READ and len(s.sent) >= before + 1,
			(bytes(p.bridge.tx), p.sel.interests, len(s.sent)))
		buf = b"".join(s.sent[before:])
		frames = []
		off = 0
		while off < len(buf):
			frame, off = mp_decode_one(buf, off)
			frames.append(frame)
		ok("flushed frames are intact and ordered",
			len(frames) == 2
			and frames[0] == [0, 2, "nvim_exec_lua", [NVIMCP_RPC_LUA, ["list_tools", {}]]]
			and frames[1] == [0, 3, "nvim_exec_lua", [NVIMCP_RPC_LUA, ["call_tool", {"name": "x", "arguments": {}}]]],
			frames)
		feed(p, s, [1, 3, None, {"result": 2}], [1, 2, None, {"tools": []}])
		ok("both backpressured requests resolve after flush",
			by_id(sink, 1)["result"]["tools"] == []
			and by_id(sink, 2)["result"]["content"][0]["text"] == "2", responses(sink))


def t_partial_writes_resume_without_corruption():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		before = len(s.sent)
		expected = mp_encode([0, 2, "nvim_exec_lua", [NVIMCP_RPC_LUA, ["list_tools", {}]]])
		s.send_steps = [5, BlockingIOError(errno.EAGAIN, "Resource temporarily unavailable")]
		client(p, 1, "tools/list")
		ok("partial send followed by EAGAIN keeps connection and remainder",
			p.bridge.connected and p.bridge.sock is s and len(p.bridge.pending) == 1
			and bytes(p.bridge.tx) == expected[5:]
			and b"".join(s.sent[before:]) == expected[:5]
			and p.sel.events_for(s) == (selectors.EVENT_READ | selectors.EVENT_WRITE)
			and not responses(sink),
			(bytes(p.bridge.tx), expected[5:], s.sent[before:], p.sel.interests, responses(sink)))
		s.send_steps = [7, None]
		p.bridge.poll(selectors.EVENT_WRITE)
		ok("writable event resumes partial frame across writes and removes WRITE interest",
			not p.bridge.tx and p.bridge.connected and len(p.bridge.pending) == 1
			and b"".join(s.sent[before:]) == expected
			and len(s.sent) - before == 3
			and p.sel.events_for(s) == selectors.EVENT_READ,
			(bytes(p.bridge.tx), s.sent[before:], p.sel.interests))
		feed(p, s, [1, 2, None, {"tools": [{"name": "t"}]}])
		ok("request resolves after resumed partial write",
			by_id(sink, 1)["result"]["tools"] == [{"name": "t"}], responses(sink))


def t_partial_write_failure_cleans_pending_and_tx():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		s.send_steps = [4, OSError("write boom")]
		client(p, 1, "tools/call", {"name": "x"})
		r = by_id(sink, 1)
		ok("write failure after partial frame tears down with exact reason, clears tx/pending",
			err_text(r) == "nvim socket write failed: write boom"
			and r["error"]["code"] == -32001 and not p.bridge.sock
			and not p.bridge.pending and not p.bridge.tx and s.closed,
			(r, p.bridge.pending, bytes(p.bridge.tx), s.closed))


def t_selector_modify_failure_cleans_up():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		p.sel.modify_error = OSError("modify boom")
		s.block_writes = True
		client(p, 1, "tools/call", {"name": "x"})
		r = by_id(sink, 1)
		ok("selector modify failure dies cleanly and clears tx/pending",
			err_text(r) == "nvim socket selector error: modify boom"
			and r["error"]["code"] == -32001 and not p.bridge.sock
			and not p.bridge.pending and not p.bridge.tx and s.closed,
			(r, p.bridge.pending, bytes(p.bridge.tx), s.closed))


def t_connect_register_failure_closes_socket():
	with env() as (p, clock, sink):
		s = FakeSocket()
		p.sel.register_error = OSError("register boom")
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
		with patched_socket(s):
			client(p, 1, "tools/list")
		ok("register failure closes socket and parks with translated error text",
			s.closed and p.bridge.sock is None and not p.bridge.connected
			and not p.bridge.tx and not p.bridge.rx
			and len(p.parked) == 1 and p.connect_started == 1000.0
			and "/fake.sock" in (p.last_connect_err or "")
			and "register boom" in (p.last_connect_err or "")
			and "is the nvim session still alive?" in (p.last_connect_err or "")
			and not p.sel.registered,
			(s.closed, p.bridge.sock, p.parked, p.last_connect_err, p.sel.registered))


def t_socket_create_failure_translates():
	with env() as (p, clock, sink):
		orig = bridge_mod.socket.socket
		def boom(*a, **k):
			raise OSError("no fds")
		bridge_mod.socket.socket = boom
		try:
			p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
			client(p, 1, "tools/list")
		finally:
			bridge_mod.socket.socket = orig
		ok("socket creation OSError translates to parked discovery error, no crash",
			p.bridge.sock is None and len(p.parked) == 1
			and p.connect_started == 1000.0
			and "cannot connect to nvim socket /fake.sock: no fds" in (p.last_connect_err or "")
			and "is the nvim session still alive?" in (p.last_connect_err or ""),
			(p.bridge.sock, p.parked, p.last_connect_err))


def t_health_send_failure_arms_window():
	with env() as (p, clock, sink):
		s = FakeSocket()
		s.send_error = OSError("write boom")
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
		with patched_socket(s):
			client(p, 1, "tools/list")
		ok("health send failure parks request with armed wait window and reason",
			p.bridge.sock is None and not p.bridge.connected and s.closed
			and len(p.parked) == 1 and p.connect_started == 1000.0
			and p.last_connect_err == "nvim socket write failed: write boom"
			and p.next_connect_retry == 0.0 and not responses(sink),
			(p.bridge.sock, p.parked, p.connect_started, p.last_connect_err, responses(sink)))
		no_session(p, "gone")
		p._pump_connect()
		ok("retry after health-send failure refreshes last error within window",
			len(p.parked) == 1 and p.connect_started == 1000.0
			and p.last_connect_err == "gone" and p.next_connect_retry == 1000.5,
			(p.parked, p.connect_started, p.last_connect_err, p.next_connect_retry))
		clock.advance(10.1)
		p._pump_connect()
		r = by_id(sink, 1)
		ok("window still expires boundedly after health-send failure",
			err_text(r) == "gone (waited 10s for an nvim session)"
			and r["error"]["code"] == -32001 and not p.parked and p.connect_started is None,
			(r, p.parked, p.connect_started))


def t_pump_health_send_failure_fails_parked_and_resets():
	with env() as (p, clock, sink):
		no_session(p, "gone")
		client(p, 1, "tools/list")
		s = FakeSocket()
		s.send_error = OSError("write boom")
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
		clock.advance(CONNECT_RETRY)
		with patched_socket(s):
			p._pump_connect()
		r = by_id(sink, 1)
		ok("pump health-send failure fails parked via die and resets window cleanly",
			err_text(r) == "nvim socket write failed: write boom"
			and r["error"]["code"] == -32001
			and not p.parked and p.bridge.sock is None and s.closed
			and p.connect_started is None and p.last_connect_err is None
			and p.next_connect_retry == 0.0,
			(r, p.parked, p.connect_started, p.last_connect_err, p.next_connect_retry))


def t_replay_write_failure_fails_current_and_remaining_parked():
	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 4242}
		with patched_socket(s):
			client(p, 1, "tools/list")
			client(p, 2, "tools/call", {"name": "x"})
			client(p, 3, "tools/call", {"name": "y"})
		ok("three requests parked while health pending",
			len(p.parked) == 3 and len(s.sent) == 1, (p.parked, len(s.sent)))
		s.send_steps = [None, OSError("write boom")]
		feed(p, s, [1, 1, None, True])
		rs = [by_id(sink, i) for i in (1, 2, 3)]
		ok("replay death fails in-flight and remaining parked without assert",
			all(r is not None for r in rs)
			and all(err_text(r) == "nvim socket write failed: write boom" for r in rs)
			and all(r["error"]["code"] == -32001 for r in rs)
			and not p.bridge.sock and not p.bridge.pending and not p.parked
			and p.bridge.tx == bytearray() and s.closed,
			(responses(sink), p.bridge.pending, p.parked, p.bridge.sock))


def t_stale_selector_events_guarded():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		p.bridge.close()
		raised = None
		try:
			p.bridge.poll(selectors.EVENT_READ)
			p.bridge.poll(selectors.EVENT_WRITE)
			p.bridge.poll(selectors.EVENT_READ | selectors.EVENT_WRITE)
		except Exception as e:
			raised = e
		ok("bridge.poll on closed socket is a safe no-op", raised is None, repr(raised))

	with env() as (p, clock, sink):
		calls = []
		p.mcp.poll = lambda: p._on_stdin_eof()
		p.bridge.poll = lambda mask=selectors.EVENT_READ: calls.append(mask)
		code = scripted_run(p, [[
			(types.SimpleNamespace(data="stdin"), selectors.EVENT_READ),
			(types.SimpleNamespace(data="nvim"), selectors.EVENT_READ),
		]])
		ok("event loop stops after exit_code set (no stale nvim poll)",
			code == 0 and calls == [] and p.exit_code == 0, (code, calls, p.exit_code))

	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		p.mcp.poll = lambda: p.bridge.close()
		code = scripted_run(p, [
			[
				(types.SimpleNamespace(data="stdin"), selectors.EVENT_READ),
				(types.SimpleNamespace(data="nvim"), selectors.EVENT_READ),
			],
			lambda: (p._shutdown(0), [])[1],
		])
		ok("stale nvim event after stdin closed socket is ignored safely",
			code == 0 and s.closed and p.bridge.sock is None, (code, s.closed, p.bridge.sock))


def t_eof_drains_inflight_connected_response():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		p._on_stdin_eof()
		ok("EOF with in-flight connected request keeps draining (no exit yet)",
			p.exit_code is None and by_id(sink, 1) is None and p.stdin_closed
			and p.bridge.sock is s and p._has_pending_mcp(),
			(p.exit_code, responses(sink), p.stdin_closed))
		feed(p, s, [1, 2, None, {"result": 7}])
		ok("drained request response is delivered to still-open stdout",
			by_id(sink, 1)["result"]["content"][0]["text"] == "7", responses(sink))
		p._finish_eof_if_drained()
		ok("EOF completes once in-flight responses drain", p.exit_code == 0, p.exit_code)

	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		p._on_stdin_eof()
		s._chunks.append(b"")
		p.bridge.poll()
		p._finish_eof_if_drained()
		ok("EOF drain terminates deterministically when nvim dies",
			err_text(by_id(sink, 1)) == "nvim session disconnected"
			and by_id(sink, 1)["error"]["code"] == -32001 and p.exit_code == 0,
			(responses(sink), p.exit_code))


def t_malformed_deep_nested_frame_dies_cleanly():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		depth = mp_mod.MAX_DEPTH + 16
		s._chunks.append(b"\x91" * depth + b"\x01")
		raised = None
		try:
			p.bridge.poll()
		except Exception as e:
			raised = e
		r = by_id(sink, 1)
		ok("deeply nested peer frame dies cleanly with decode error",
			raised is None and r is not None
			and err_text(r) == "msgpack decode error: msgpack nesting exceeds limit of %d" % mp_mod.MAX_DEPTH
			and r["error"]["code"] == -32001 and not p.bridge.sock,
			(raised, r, p.bridge.sock))


def t_malformed_unhashable_msgid_dies_cleanly():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		s._chunks.append(mp_encode([1, [1], None, {"result": 1}]))
		raised = None
		try:
			p.bridge.poll()
		except Exception as e:
			raised = e
		r = by_id(sink, 1)
		ok("unhashable msgid dies cleanly instead of raising TypeError",
			raised is None and r is not None
			and err_text(r) == "malformed nvim response: invalid msgid"
			and r["error"]["code"] == -32001 and not p.bridge.sock,
			(raised, r, p.bridge.sock))


def t_malformed_bytes_in_error_dict_handled():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		# [1, 2, {"detail": bin("raw")}, None] (mp_encode has no bytes encoder)
		s._chunks.append(b"\x94\x01\x02\x81\xa6detail\xc4\x03raw\xc0")
		raised = None
		try:
			p.bridge.poll()
		except Exception as e:
			raised = e
		r = by_id(sink, 1)
		ok("bytes in rpc error dict serialize safely (connection kept, -32603)",
			raised is None and r is not None
			and r["error"]["code"] == -32603
			and err_text(r) == "nvim rpc failed: {\"detail\":\"b'raw'\"}"
			and p.bridge.connected and p.bridge.sock is s,
			(raised, r, p.bridge.connected))

	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
		with patched_socket(s):
			client(p, 1, "tools/list")
		# [1, 1, {"detail": bin("bad")}, None]
		s._chunks.append(b"\x94\x01\x01\x81\xa6detail\xc4\x03bad\xc0")
		raised = None
		try:
			p.bridge.poll()
		except Exception as e:
			raised = e
		r = by_id(sink, 1)
		ok("bytes in health error dict die cleanly with serialized reason",
			raised is None and r is not None
			and r["error"]["code"] == -32001
			and "nvim rejected the nvimcp health check" in err_text(r)
			and "b'bad'" in err_text(r) and not p.bridge.sock,
			(raised, r, p.bridge.sock))


def t_nonfinite_error_dict_falls_back_safely():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		client(p, 1, "tools/call", {"name": "x"})
		s._chunks.append(mp_encode([1, 2, {"detail": float("nan")}, None]))
		raised = None
		with no_nan_json():
			try:
				p.bridge.poll()
			except Exception as e:
				raised = e
		r = by_id(sink, 1)
		ok("non-finite error dict falls back safely under allow_nan=False (connection kept, -32603)",
			raised is None and r is not None
			and r["error"]["code"] == -32603
			and err_text(r) == "nvim rpc failed: {'detail': nan}"
			and p.bridge.connected and p.bridge.sock is s,
			(raised, r, p.bridge.connected))

	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
		with patched_socket(s):
			client(p, 1, "tools/list")
		s._chunks.append(mp_encode([1, 1, {"detail": float("inf")}, None]))
		raised = None
		with no_nan_json():
			try:
				p.bridge.poll()
			except Exception as e:
				raised = e
		r = by_id(sink, 1)
		ok("non-finite health error dict dies cleanly under allow_nan=False",
			raised is None and r is not None
			and r["error"]["code"] == -32001
			and "nvim rejected the nvimcp health check" in err_text(r)
			and "{'detail': inf}" in err_text(r) and not p.bridge.sock,
			(raised, r, p.bridge.sock))


def t_request_encode_failure_cleans_up_and_maps_error():
	with env() as (p, clock, sink):
		s = FakeSocket()
		establish(p, s)
		sent_before = len(s.sent)
		def boom(*a, **k):
			raise ValueError("out of range integer")
		with patched_mp_encode(boom):
			client(p, 1, "tools/call", {"name": "x"})
			r = by_id(sink, 1)
			ok("mcp encode failure maps to safe -32603 error, leaves no pending/tx/frame",
				r is not None and r["error"]["code"] == -32603
				and err_text(r) == "nvim rpc encode failed: out of range integer"
				and not p.bridge.pending and not p.bridge.tx
				and len(s.sent) == sent_before
				and p.bridge.connected and p.bridge.sock is s,
				(r, p.bridge.pending, bytes(p.bridge.tx), len(s.sent) - sent_before, p.bridge.connected))
		client(p, 2, "tools/list")
		frame, _off = mp_decode_one(s.sent[-1])
		feed(p, s, [1, frame[1], None, {"tools": [{"name": "t"}]}])
		ok("connection remains usable after encode failure",
			by_id(sink, 2)["result"]["tools"] == [{"name": "t"}], responses(sink))

	with env() as (p, clock, sink):
		s = FakeSocket()
		p.finder.discover = lambda: {"socket": "/fake.sock", "pid": 1}
		def boom(*a, **k):
			raise RecursionError("too deep")
		with patched_mp_encode(boom), patched_socket(s):
			client(p, 1, "tools/list")
		ok("health encode failure tears down socket and arms parked window",
			s.closed and p.bridge.sock is None and not p.bridge.pending and not p.bridge.tx
			and len(p.parked) == 1 and p.connect_started == 1000.0
			and p.last_connect_err == "nvim rpc encode failed: too deep"
			and not responses(sink),
			(s.closed, p.bridge.sock, p.parked,
				p.connect_started, p.last_connect_err, responses(sink)))


def main():
	for t in [
		t_initialize_local,
		t_initialize_defaults,
		t_malformed_input,
		t_stdin_line_cap,
		t_bridge_frame_cap,
		t_park_then_replay_in_order,
		t_park_dedups_by_mcp_id,
		t_wait_zero_fails_immediately,
		t_wait_window_expiry_errors,
		t_wait_window_rearms_after_expiry,
		t_window_resets_on_ready,
		t_health_false_and_err,
		t_call_tool_error_is_error_result,
		t_non_tool_error_is_protocol_error,
		t_tools_passthrough,
		t_non_dict_result,
		t_rpc_level_error,
		t_call_result_encoding,
		t_ignores_odd_frames,
		t_mcp_request_timeout,
		t_health_timeout_kills_session,
		t_partial_frames,
		t_concatenated_frames,
		t_socket_death_paths,
		t_send_failure,
		t_died_fails_parked_and_pending,
		t_reconnect_after_death,
		t_connect_error_translation,
		t_eof_reports_parked_without_last_ditch_connect,
		t_eof_with_gate_eligible_reports_instead_of_connecting,
		t_eof_with_health_pending_reports_parked_generic,
		t_stdout_broken_pipe_exits_1,
		t_select_timeout_math,
		t_stdin_line_framing_and_eof,
		t_write_backpressure_buffers_until_writable,
		t_partial_writes_resume_without_corruption,
		t_partial_write_failure_cleans_pending_and_tx,
		t_selector_modify_failure_cleans_up,
		t_connect_register_failure_closes_socket,
		t_socket_create_failure_translates,
		t_health_send_failure_arms_window,
		t_pump_health_send_failure_fails_parked_and_resets,
		t_replay_write_failure_fails_current_and_remaining_parked,
		t_stale_selector_events_guarded,
		t_heuristic_binding_superseded_by_exact,
		t_exact_binding_kept_when_same,
		t_exact_binding_superseded_by_newer_exact,
		t_exact_binding_superseded_by_ancestry,
		t_heuristic_supersede_waits_for_idle,
		t_heuristic_supersede_keeps_binding_on_bad_rediscovery,
		t_explicit_bindings_not_superseded,
		t_supersede_connect_failure_parks_and_retries,
		t_eof_drains_inflight_connected_response,
		t_malformed_deep_nested_frame_dies_cleanly,
		t_malformed_unhashable_msgid_dies_cleanly,
		t_malformed_bytes_in_error_dict_handled,
		t_nonfinite_error_dict_falls_back_safely,
		t_request_encode_failure_cleans_up_and_maps_error,
	]:
		t()
	if n_fail > 0:
		print("statemachine tests: %d failures" % n_fail)
		sys.exit(1)
	print("statemachine tests: all passed")


try:
	main()
except Exception:
	import traceback
	traceback.print_exc()
	print("statemachine tests: aborted")
	sys.exit(1)
