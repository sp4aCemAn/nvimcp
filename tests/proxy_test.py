#!/usr/bin/env python3

import json
import os
import subprocess
import sys
import threading
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
PROXY = os.path.join(HERE, "..", "proxy", "nvimcp-proxy.py")
FIXTURE_ENV = "NVIMCP_E2E_FIXTURE_TOKEN"
FIXTURE_PREFIX = "nvimcp-e2e-fixture: "

n_fail = 0


def ok(name, cond, detail=""):
	global n_fail
	print(("PASS %s" if cond else "FAIL %s") % name + ("" if cond else ": " + str(detail)[:300]))
	if not cond:
		n_fail += 1


def kill_proc(proc):
	try:
		if proc.poll() is None:
			proc.kill()
	except OSError:
		pass


def close_stream(stream):
	if stream is not None:
		try:
			stream.close()
		except OSError:
			pass


def main():
	global n_fail
	token = os.environ.get(FIXTURE_ENV, "")
	if not token:
		ok("fixture guard environment present", False,
			"%s is not set; refusing to run against any unverified live session" % FIXTURE_ENV)
		print("proxy tests: aborted: missing %s fixture guard" % FIXTURE_ENV)
		return 1
	expected_marker = FIXTURE_PREFIX + token

	proc = None
	watchdog = None
	try:
		proc = subprocess.Popen(
			[sys.executable, PROXY] + sys.argv[1:],
			stdin=subprocess.PIPE,
			stdout=subprocess.PIPE,
		)

		def on_watchdog():
			kill_proc(proc)

		watchdog = threading.Timer(60, on_watchdog)
		watchdog.daemon = True
		watchdog.start()
		next_id = 0

		def req(method, params=None):
			nonlocal next_id
			next_id += 1
			msg = {"jsonrpc": "2.0", "id": next_id, "method": method, "params": params or {}}
			proc.stdin.write((json.dumps(msg) + "\n").encode())
			proc.stdin.flush()
			line = proc.stdout.readline()
			if not line:
				raise RuntimeError("proxy closed stdout while waiting for %s" % method)
			return json.loads(line)

		init = req("initialize", {
			"protocolVersion": "2024-11-05",
			"capabilities": {},
			"clientInfo": {"name": "nvimcp-test", "version": "0"},
		})
		ok("initialize", init.get("result", {}).get("serverInfo", {}).get("name") == "nvimcp"
			and isinstance(init.get("result", {}).get("capabilities", {}).get("tools"), dict), init)
		ok("initialize echoes protocol version", init.get("result", {}).get("protocolVersion") == "2024-11-05", init)
		instr = init.get("result", {}).get("instructions", "")
		ok("initialize instructions describe editor-session bridge",
			isinstance(instr, str)
			and "buffer_list" in instr
			and "tools.nvimcp" in instr
			and "list_files" in instr
			and "filesystem" in instr
			and "excluded" in instr, instr)

		proc.stdin.write((json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n").encode())
		proc.stdin.flush()

		ping = req("ping")
		ok("ping", ping.get("result") == {} and "error" not in ping, ping)

		tools = req("tools/list")
		names = [t.get("name") for t in tools.get("result", {}).get("tools", [])]
		for expected in ("buffer_read", "buffer_edit", "buffer_search", "lsp_diagnostics"):
			ok("tools/list has %s" % expected, expected in names, names)
		schemas = [t.get("inputSchema", {}).get("type") for t in tools.get("result", {}).get("tools", [])]
		ok("tools/list schemas are objects", schemas and all(s == "object" for s in schemas), schemas)

		# MCP clients (SDKs) zod-validate tool defs: `properties` must be a JSON
		# OBJECT, `required` a JSON ARRAY. Empty Lua tables marshal across msgpack
		# as arrays, silently breaking clients ("Failed to get tools"). Assert the
		# wire shapes for every tool.
		for t in tools.get("result", {}).get("tools", []):
			schema = t.get("inputSchema", {})
			props = schema.get("properties")
			reqd = schema.get("required")
			shp = t.get("name")
			ok("schema properties is object: %s" % shp, props is None or isinstance(props, dict), repr(props)[:120])
			ok("schema required is array: %s" % shp, reqd is None or isinstance(reqd, list), repr(reqd)[:120])
			desc = t.get("description")
			ok("tool description non-empty: %s" % shp,
				isinstance(desc, str) and bool(desc.strip()), repr(desc)[:120])

		read1 = req("tools/call", {"name": "buffer_read", "arguments": {}})
		text1 = read1.get("result", {}).get("content", [{}])[0].get("text", "")
		read1_ok = "original line one" in text1 and not read1.get("result", {}).get("isError")
		ok("tools/call buffer_read", read1_ok, text1)
		marker_ok = expected_marker in text1
		ok("connected buffer is the test fixture", marker_ok,
			"expected fixture marker %r in buffer; refusing to mutate an unverified session" % expected_marker)
		if not (read1_ok and marker_ok):
			print("proxy tests: aborted: session is not the verified test fixture; no edits issued")
			return 1

		edit = req("tools/call", {"name": "buffer_edit", "arguments": {"start_line": 2, "end_line": 2, "text": "edited via mcp", "force": True}})
		ok("tools/call buffer_edit", "result" in edit and not edit.get("result", {}).get("isError"), edit)

		read2 = req("tools/call", {"name": "buffer_read", "arguments": {}})
		text2 = read2.get("result", {}).get("content", [{}])[0].get("text", "")
		ok("edit visible over mcp", "edited via mcp" in text2, text2)

		bad = req("tools/call", {"name": "no_such_tool", "arguments": {}})
		bad_text = bad.get("result", {}).get("content", [{}])[0].get("text", "")
		ok("unknown tool isError lists available tools", bad.get("result", {}).get("isError") is True
			and "unknown tool" in bad_text
			and "available:" in bad_text
			and "buffer_list" in bad_text, bad)
		typo = req("tools/call", {"name": "list_files", "arguments": {}})
		typo_text = typo.get("result", {}).get("content", [{}])[0].get("text", "")
		ok("near-miss unknown tool suggests buffer_list", typo.get("result", {}).get("isError") is True
			and "unknown tool: list_files" in typo_text
			and "did you mean buffer_list?" in typo_text
			and "available:" in typo_text, typo)
		long_name = "x" * 300
		long = req("tools/call", {"name": long_name, "arguments": {}})
		long_text = long.get("result", {}).get("content", [{}])[0].get("text", "")
		ok("oversized unknown tool name is capped",
			long.get("result", {}).get("isError") is True
			and ("unknown tool: " + ("x" * 200)) in long_text
			and ("x" * 201) not in long_text
			and "available:" in long_text, long_text[:240])

		bogus = req("bogus/method")
		ok("unknown method -32601", bogus.get("error", {}).get("code") == -32601, bogus)

		proc.stdin.close()
		code = proc.wait(timeout=10)
		ok("proxy exits cleanly on stdin EOF", code == 0, code)
	finally:
		if watchdog is not None:
			watchdog.cancel()
		if proc is not None:
			if proc.stdin is not None and not proc.stdin.closed:
				try:
					proc.stdin.close()
				except OSError:
					pass
			if proc.poll() is None:
				try:
					proc.terminate()
				except OSError:
					pass
				try:
					proc.wait(timeout=5)
				except subprocess.TimeoutExpired:
					try:
						proc.kill()
					except OSError:
						pass
					try:
						proc.wait(timeout=5)
					except (OSError, subprocess.TimeoutExpired):
						pass
			close_stream(proc.stdout)

	if n_fail > 0:
		print("proxy tests: %d failures" % n_fail)
		return 1
	print("proxy tests: all passed")
	return 0


if __name__ == "__main__":
	try:
		sys.exit(main())
	except Exception as e:
		traceback.print_exc()
		print("proxy tests: aborted: %s" % e)
		sys.exit(1)
