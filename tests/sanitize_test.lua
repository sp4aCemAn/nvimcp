-- Standalone unit tests for nvimcp.sanitize.
-- Run from the nvimcp repo root:
--   nvim --headless -l tests/sanitize_test.lua

local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local n_fail = 0
local function pass(name)
	print("PASS " .. name)
end
local function fail(name, msg)
	print("FAIL " .. name .. ": " .. tostring(msg))
	n_fail = n_fail + 1
end
local function ok(name, expr, msg)
	if expr then
		pass(name)
	else
		fail(name, msg or "assertion failed")
	end
end
local function eq(name, got, want)
	ok(name, got == want, ("got [%s] want [%s]"):format(tostring(got), tostring(want)))
end

local sanitize = require("nvimcp.sanitize")
local scrub = sanitize.scrub

-- JSON / YAML / quoted assignments: redact values, preserve surrounding text.
eq("json password", scrub('{"password": "hunter2"}'), '{"password": "[REDACTED]"}')
eq("json single-quoted key/value", scrub("'password': 'hunter2'"), "'password': '[REDACTED]'")
eq(
	"json nested preserved",
	scrub('{"user": {"token": "abc def"}, "ok": true}'),
	'{"user": {"token": "[REDACTED]"}, "ok": true}'
)
eq("json trailing comma preserved", scrub('"api_key": "abc123",'), '"api_key": "[REDACTED]",')
eq("json multiple secrets", scrub('{"password":"a","token":"b"}'), '{"password":"[REDACTED]","token":"[REDACTED]"}')
eq("quoted assignment double", scrub('local password = "hunter2"'), 'local password = "[REDACTED]"')
eq("quoted assignment single", scrub("password = 'hunter2'"), "password = '[REDACTED]'")
eq("quoted assignment upper", scrub('PASSWORD="hunter2"'), 'PASSWORD="[REDACTED]"')
eq("yaml quoted value", scrub('password: "hunter2"'), 'password: "[REDACTED]"')
eq("yaml unquoted value", scrub("password: hunter2"), "password: [REDACTED]")
eq("json authorization bearer", scrub('{"authorization": "Bearer abc123"}'), '{"authorization": "[REDACTED]"}')

-- Whitespace-separated quoted values (including flag-prefixed keys).
eq("whitespace quoted double", scrub('password "hunter2"'), 'password "[REDACTED]"')
eq("whitespace quoted single", scrub("password 'hunter2'"), "password '[REDACTED]'")
eq("flag whitespace quoted", scrub('--password "hunter2"'), '--password "[REDACTED]"')

-- => compound operator treated as a separator.
eq("arrow quoted no space", scrub('password=>"hunter2"'), 'password=>"[REDACTED]"')
eq("arrow quoted spaced", scrub('password => "hunter2"'), 'password => "[REDACTED]"')
eq("arrow secret spaced", scrub('secret => "abc"'), 'secret => "[REDACTED]"')
eq("arrow unquoted", scrub("password=>hunter2"), "password=>[REDACTED]")

-- Escaped quotes do not terminate quoted-value redaction early.
eq("json escaped quote value", scrub('{"password": "abc\\"def"}'), '{"password": "[REDACTED]"}')
eq("yaml escaped quote value", scrub('password: "abc\\"def"'), 'password: "[REDACTED]"')
eq("lua-ish escaped single quote value", scrub("password = 'abc\\'def'"), "password = '[REDACTED]'")
eq("yaml doubled single quote value", scrub("password: 'abc''def'"), "password: '[REDACTED]'")

-- Unquoted values stop before structural delimiters.
eq("json unquoted closing brace", scrub('{"token": 12345}'), '{"token": [REDACTED]}')
eq(
	"json unquoted comma",
	scrub('{"token": 12345, "ok": true}'),
	'{"token": [REDACTED], "ok": true}'
)
eq("unquoted semicolon", scrub("password=hunter2; next"), "password=[REDACTED]; next")
eq("unquoted comma", scrub("password=hunter2, next"), "password=[REDACTED], next")
eq("unquoted parens", scrub("(password=hunter2)"), "(password=[REDACTED])")
eq("unquoted bracket", scrub("[token=abc123]"), "[token=[REDACTED]]")

-- Basic auth credentials are redacted without matching ordinary prose.
eq("basic authorization", scrub("Authorization: Basic dXNlcjpwYXNz"), "Authorization: [REDACTED]")
eq("basic authorization lowercase", scrub("authorization: basic dXNlcjpwYXNz"), "authorization: [REDACTED]")
eq("basic authorization uppercase", scrub("AUTHORIZATION: BASIC dXNlcjpwYXNz"), "AUTHORIZATION: [REDACTED]")
eq("basic prose preserved", scrub("basic setup and basic auth docs"), "basic setup and basic auth docs")
eq("redacted header idempotent", scrub("Authorization: [REDACTED]"), "Authorization: [REDACTED]")

-- Modern token families: full span including internal _ and -.
eq("openai project token", scrub("sk-proj-abc_DEF-123xyz"), "[REDACTED]")
eq("anthropic token", scrub("sk-ant-api03-abc_DEF-123xyz"), "[REDACTED]")
eq("slack bot token", scrub("xoxb-1234-5678-abcdef_XYZ"), "[REDACTED]")
eq("slack user token", scrub("xoxp-1234-5678-abcdef"), "[REDACTED]")
eq("slack refresh token", scrub("xoxe-1234-5678-abcdef_XYZ"), "[REDACTED]")
eq("slack app token", scrub("xapp-1-A123-456-abcdef_XYZ"), "[REDACTED]")
eq("slack refresh token embedded", scrub("prefix xoxe-1-2 suffix"), "prefix [REDACTED] suffix")
eq("slack app token embedded", scrub("prefix xapp-1-A123-456-abcdef suffix"), "prefix [REDACTED] suffix")
eq("github fine-grained token", scrub("github_pat_11ABCDEF_abcdef123456"), "[REDACTED]")
eq("github classic token", scrub("ghp_abcdefghij1234567890abcdefghij1234"), "[REDACTED]")
eq("token embedded preserved", scrub("token=sk-proj-abc_def-123 done"), "token=[REDACTED] done")
eq("slack embedded preserved", scrub("prefix xoxb-1-2 suffix"), "prefix [REDACTED] suffix")

-- No-boundary false positives must be preserved.
eq("hyphenated words preserved", scrub("task-list risk-free disk-space"), "task-list risk-free disk-space")
eq("other hyphenated words preserved", scrub("ask-me desk-lamp flask-app"), "ask-me desk-lamp flask-app")
eq("plain prose preserved", scrub("hello world, nothing sensitive here"), "hello world, nothing sensitive here")
eq("bearer word alone preserved", scrub("bearer"), "bearer")

-- Bearer matching is case-insensitive.
eq("bearer uppercase", scrub("Bearer abc123"), "[REDACTED]")
eq("bearer lowercase", scrub("bearer abc123"), "[REDACTED]")
eq("bearer all caps", scrub("BEARER abc123"), "[REDACTED]")
eq("bearer mixed case", scrub("bEaReR abc_123.xyz~+/="), "[REDACTED]")
eq("bearer header", scrub("Authorization: Bearer tok123"), "Authorization: [REDACTED]")

-- Existing common pattern families keep working.
eq("aws key", scrub("value AKIAABCDEFGHIJKLMNOP here"), "value [REDACTED] here")
eq("gcp key", scrub("AIzaSyD1234567890abcdefghijklmnopqrstuv"), "[REDACTED]")
eq("github gho token", scrub("gho_abcdefghij1234567890abcdefghij1234"), "[REDACTED]")
eq("openai generic key", scrub("sk-abc123"), "[REDACTED]")
eq("key=value password", scrub("password=hunter2"), "password=[REDACTED]")
eq("key=value api_key", scrub("api_key = abc123"), "api_key = [REDACTED]")
eq("key:value secret", scrub("secret: topsecret"), "secret: [REDACTED]")
eq("key=value upper token", scrub("TOKEN=abc123"), "TOKEN=[REDACTED]")
eq("key=value capitalized passwd", scrub("Passwd: abc123"), "Passwd: [REDACTED]")
eq("key value whitespace", scrub("password hunter2"), "password [REDACTED]")
eq("long hex run", scrub("x " .. string.rep("deadbeef", 8) .. " y"), "x [REDACTED] y")
eq("short hex preserved", scrub(string.rep("deadbeef", 4)), string.rep("deadbeef", 4))
eq("base64 blob", scrub("data " .. string.rep("QUJD", 10) .. " end"), "data [REDACTED] end")
eq("base64 padded", scrub("data " .. string.rep("A", 40) .. "== end"), "data [REDACTED] end")

-- Non-string passthrough and scrub_lines contract.
ok("scrub nil passthrough", scrub(nil) == nil)
ok("scrub number passthrough", scrub(123) == 123)
local input_lines = {
	"password=hunter2",
	'{"token": "abc"}',
	"safe task-list",
	"Bearer abc",
}
local scrubbed = sanitize.scrub_lines(input_lines)
ok("scrub_lines returns new table", scrubbed ~= input_lines)
ok(
	"scrub_lines does not mutate input",
	input_lines[1] == "password=hunter2" and input_lines[2] == '{"token": "abc"}'
)
eq("scrub_lines length", #scrubbed, 4)
eq("scrub_lines line 1", scrubbed[1], "password=[REDACTED]")
eq("scrub_lines line 2", scrubbed[2], '{"token": "[REDACTED]"}')
eq("scrub_lines line 3", scrubbed[3], "safe task-list")
eq("scrub_lines line 4", scrubbed[4], "[REDACTED]")
eq("scrub_lines empty", #sanitize.scrub_lines({}), 0)

-- truncate_table boundaries and contract.
local function check_truncate(name, items, max, want_items, want_total, want_truncated)
	local out, total, truncated = sanitize.truncate_table(items, max)
	ok(name .. " items", vim.deep_equal(out, want_items), vim.inspect(out))
	ok(name .. " total", total == want_total, tostring(total))
	ok(name .. " truncated", truncated == want_truncated, tostring(truncated))
end
local source = { "a", "b", "c" }
check_truncate("truncate below max", source, 2, { "a", "b" }, 3, true)
ok("truncate_table does not mutate source", #source == 3 and source[1] == "a" and source[3] == "c")
check_truncate("truncate at max", source, 3, { "a", "b", "c" }, 3, false)
check_truncate("truncate above max", source, 5, { "a", "b", "c" }, 3, false)
check_truncate("truncate max zero", source, 0, {}, 3, true)
check_truncate("truncate max negative", source, -1, {}, 3, true)
check_truncate("truncate empty zero", {}, 0, {}, 0, false)

print(("%d failures"):format(n_fail))
if n_fail > 0 then
	os.exit(1)
end
