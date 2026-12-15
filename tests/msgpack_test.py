#!/usr/bin/env python3

import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "proxy"))

from nvimcp_proxy.mp import Incomplete, MAX_DEPTH, MAX_INT, MIN_INT, mp_decode_one, mp_encode
from nvimcp_proxy.bridge import RPC_REQUEST

n_fail = 0


def ok(name, cond, detail=""):
	global n_fail
	print(("PASS %s" if cond else "FAIL %s") % name + ("" if cond else ": " + str(detail)[:200]))
	if not cond:
		n_fail += 1


def roundtrip(name, v, expected_bytes=None):
	buf = mp_encode(v)
	if expected_bytes is not None:
		ok(name + " bytes", buf == expected_bytes, buf.hex())
	value, off = mp_decode_one(buf)
	ok(name + " roundtrip", value == v and off == len(buf), repr(value))
	return buf


ok("bool is not int", mp_encode(True) == b"\xc3" and mp_encode(False) == b"\xc2")
roundtrip("nil", None, b"\xc0")
roundtrip("true", True, b"\xc3")
roundtrip("false", False, b"\xc2")
roundtrip("pos fixint", 5, b"\x05")
roundtrip("pos uint8", 200, b"\xcc\xc8")
roundtrip("pos uint16", 256, b"\xcd\x01\x00")
roundtrip("pos uint32", 0xFFFFFFFF, b"\xce\xff\xff\xff\xff")
roundtrip("pos uint64", 2**53 + 1)
roundtrip("pos uint64 max", MAX_INT, b"\xcf\xff\xff\xff\xff\xff\xff\xff\xff")
roundtrip("neg fixint", -1, b"\xff")
roundtrip("neg int8", -100, b"\xd0\x9c")
roundtrip("neg int16", -300, b"\xd1\xfe\xd4")
roundtrip("neg int32", -2**31)
roundtrip("neg int64", -2**53 - 1)
roundtrip("neg int64 min", MIN_INT, b"\xd3\x80\x00\x00\x00\x00\x00\x00\x00")
roundtrip("float64", 0.5, b"\xcb" + struct.pack(">d", 0.5))
roundtrip("empty str", "", b"\xa0")
roundtrip("fixstr", "AB", b"\xa2AB")
roundtrip("str8", "x" * 255)
roundtrip("str16", "x" * 256)
roundtrip("utf8 str", "héllo 世界 🎉")
roundtrip("empty array", [], b"\x90")
roundtrip("fixarray", [1], b"\x91\x01")
roundtrip("array16", list(range(20)))
roundtrip("empty map", {}, b"\x80")
roundtrip("fixmap", {"a": 1}, b"\x81\xa1a\x01")
roundtrip("map16", {("k%03d" % i): i for i in range(20)})
roundtrip("nested", [1, "two", None, [3, {"four": False, "five": [0.25, -7]}]])

value, _ = mp_decode_one(b"\xd0\xfb")
ok("decode int8 -5", value == -5, value)
value, _ = mp_decode_one(b"\xcd\x01\x00")
ok("decode uint16 256", value == 256, value)
value, _ = mp_decode_one(b"\xcb" + struct.pack(">d", 2.5))
ok("decode float64 2.5", value == 2.5, value)
value, _ = mp_decode_one(b"\xa2AB")
ok("decode fixstr", value == "AB", value)

rpc_msg = [
	RPC_REQUEST,
	42,
	"nvim_exec_lua",
	[
		"return require('nvimcp.server').rpc(...)",
		["call_tool", {"name": "buffer_read", "arguments": {"start_line": 1, "end_line": 4}}],
	],
]
buf = mp_encode(rpc_msg)
value, off = mp_decode_one(buf)
ok("rpc message roundtrip", value == rpc_msg and off == len(buf), repr(value))

try:
	mp_decode_one(buf[:-1])
	ok("truncated raises Incomplete", False, "no exception")
except Incomplete:
	ok("truncated raises Incomplete", True)
except Exception as e:
	ok("truncated raises Incomplete", False, repr(e))

two = mp_encode([1, 2]) + mp_encode("x") + mp_encode({"y": 3})
v1, off1 = mp_decode_one(two)
v2, off2 = mp_decode_one(two, off1)
v3, off3 = mp_decode_one(two, off2)
ok("concatenated messages decode in sequence", v1 == [1, 2] and v2 == "x" and v3 == {"y": 3} and off3 == len(two))


def raises_value_error(name, fn):
	try:
		fn()
		ok(name, False, "no exception")
	except ValueError:
		ok(name, True)
	except Exception as e:
		ok(name, False, repr(e))


raises_value_error("encode uint64 overflow raises ValueError", lambda: mp_encode(MAX_INT + 1))
raises_value_error("encode int64 underflow raises ValueError", lambda: mp_encode(MIN_INT - 1))
raises_value_error("encode huge JSON int raises ValueError", lambda: mp_encode(10**100))
raises_value_error("encode lone high surrogate raises ValueError", lambda: mp_encode("\ud800"))
raises_value_error("encode lone low surrogate in nested value raises ValueError",
	lambda: mp_encode({"a": ["\udfff"]}))
raises_value_error("decode negative offset raises ValueError", lambda: mp_decode_one(b"\x01", -1))


def deep_list(n):
	v = None
	for _ in range(n):
		v = [v]
	return v


enc_at_limit = mp_encode(deep_list(MAX_DEPTH))
dec_at_limit, off_at_limit = mp_decode_one(enc_at_limit)
ok("encode/decode at depth limit roundtrips",
	off_at_limit == len(enc_at_limit) and isinstance(dec_at_limit, list))
raises_value_error("encode over depth limit raises ValueError",
	lambda: mp_encode(deep_list(MAX_DEPTH + 1)))
raises_value_error("decode over depth limit raises ValueError",
	lambda: mp_decode_one(b"\x91" * (MAX_DEPTH + 1) + b"\xc0"))
at_limit_raw = b"\x91" * MAX_DEPTH + b"\xc0"
v, off = mp_decode_one(at_limit_raw)
ok("decode raw bytes at depth limit succeeds with full offset", off == len(at_limit_raw))
truncated_at_limit = b"\x91" * MAX_DEPTH
try:
	mp_decode_one(truncated_at_limit)
	ok("truncated depth-limit payload still raises Incomplete", False, "no exception")
except Incomplete:
	ok("truncated depth-limit payload still raises Incomplete", True)
except Exception as e:
	ok("truncated depth-limit payload still raises Incomplete", False, repr(e))
try:
	mp_decode_one(b"\x01", 2)
	ok("offset past end still raises Incomplete", False, "no exception")
except Incomplete:
	ok("offset past end still raises Incomplete", True)
except Exception as e:
	ok("offset past end still raises Incomplete", False, repr(e))

if n_fail > 0:
	print("msgpack tests: %d failures" % n_fail)
	sys.exit(1)
print("msgpack tests: all passed")
