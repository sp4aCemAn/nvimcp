#!/usr/bin/env python3

# Unit tests for proxy session discovery helpers (_session_alive, _related,
# _rank, _sessions_files) and SessionFinder.discover() selection policy:
# exact cwd, ancestor direction, descendant rejection, ambiguity refusal,
# late exact registration, explicit overrides, $NVIM, fallback/sole cases.
# Platform independent, no nvim required.

import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "proxy"))

from nvimcp_proxy import discovery as discovery_mod
from nvimcp_proxy.discovery import SessionFinder
from nvimcp_proxy.errors import NoSessionError

n_fail = 0


def ok(name, cond, detail=""):
	global n_fail
	print(("PASS %s" if cond else "FAIL %s") % name + ("" if cond else ": " + str(detail)[:200]))
	if not cond:
		n_fail += 1


def make_finder():
	return SessionFinder(None, None, None, False, lambda m: None, lambda m: None)


def main():
	p = make_finder()

	ok("alive: own pid", p._session_alive({"pid": os.getpid()}) is True)
	dead = subprocess.Popen(["true"])
	dead_pid = dead.pid
	dead.wait()
	ok("alive: reaped pid", p._session_alive({"pid": dead_pid}) is False)
	ok("alive: non-int pid trusted", p._session_alive({"pid": "123"}) is True)
	ok("alive: missing pid trusted", p._session_alive({}) is True)
	ok("alive: pid 0 never signalled", p._session_alive({"pid": 0}) is True)
	ok("alive: negative pid trusted", p._session_alive({"pid": -1}) is True)

	with tempfile.TemporaryDirectory() as root:
		sub = os.path.join(root, "sub")
		deep = os.path.join(sub, "deep")
		os.mkdir(sub)
		os.mkdir(deep)
		other = os.path.join(root, "other")
		os.mkdir(other)

		ok("related: exact", p._related(root, root) is True)
		ok("related: session is ancestor", p._related(root, sub) is True)
		ok("related: session is descendant is rejected", p._related(sub, root) is False)
		ok("related: session is deep descendant is rejected", p._related(deep, sub) is False)
		ok("related: sibling dirs", p._related(sub, other) is False)
		ok("related: no session cwd", p._related(None, sub) is False)
		ok("related: no client cwd", p._related(root, None) is False)
		ok("related: empty session cwd", p._related("", sub) is False)

		cli = sub
		deeper = os.path.join(deep, "deeper")
		os.mkdir(deeper)
		ok("rank: exact cwd", p._rank({"cwd": sub}, cli) == 0)
		ok("rank: one ancestor up", p._rank({"cwd": root}, cli) == 1)
		ok("rank: one level down (descendant) is unrelated",
			p._rank({"cwd": deep}, cli) == 99)
		ok("rank: two levels down (descendant) is unrelated",
			p._rank({"cwd": deeper}, cli) == 99)
		ok("rank: ancestor beats descendant", p._rank({"cwd": root}, cli) < p._rank({"cwd": deep}, cli))
		ok("rank: ancestor beats two-level descendant",
			p._rank({"cwd": root}, cli) < p._rank({"cwd": deeper}, cli))
		ok("rank: unrelated", p._rank({"cwd": other}, cli) == 99)
		ok("rank: missing cwd", p._rank({}, cli) == 99)
		ok("rank: empty cwd is not client cwd", p._rank({"cwd": ""}, cli) == 99)

		files = p._sessions_files()
		ok("sessions_files always returns a list", isinstance(files, list), files)

		chain = p._ancestor_pid_chain()
		ok("ancestor chain starts at own parent", len(chain) > 0 and chain[0] == os.getppid(),
			"chain[0]=%r ppid=%r" % (chain[0] if chain else None, os.getppid()))
		ok("ancestor chain is bounded ints", all(isinstance(x, int) and x > 1 for x in chain), chain)
		ok("ancestor chain has no duplicates... bounded growth", len(chain) <= 32, chain)

		# ancestry is cached: discovery retries must not re-walk ps(1) per pass
		calls = [0]
		def counting_walk():
			calls[0] += 1
			return chain
		p2 = make_finder()
		p2._ancestor_pid_chain = counting_walk
		a1 = p2._ancestor_pids()
		a2 = p2._ancestor_pids()
		a3 = p2._ancestor_pids()
		ok("ancestor pids cached across discovery retries",
			calls[0] == 1 and a1 is a2 is a3 and a1 == chain, "walks=%d" % calls[0])

		# Phase 4: on Linux the chain must come from /proc with zero
		# subprocess spawns; same invariants as the ps path.
		if sys.platform.startswith("linux"):
			ok("proc ppid of self equals getppid",
				p._ppid_via_proc(os.getpid()) == os.getppid(), p._ppid_via_proc(os.getpid()))
			ok("proc ppid of a never-existing pid is None",
				p._ppid_via_proc(2 ** 30) is None, p._ppid_via_proc(2 ** 30))
			spawns = []
			orig_run = discovery_mod.subprocess.run
			def counting(*a, **k):
				spawns.append(1)
				return orig_run(*a, **k)
			discovery_mod.subprocess.run = counting
			try:
				proc_chain = make_finder()._ancestor_pid_chain()
			finally:
				discovery_mod.subprocess.run = orig_run
			ok("linux chain walks /proc without spawning ps(1)",
				not spawns and proc_chain and proc_chain[0] == os.getppid()
				and all(x > 1 for x in proc_chain), spawns)

	# discover() selection policy against real registry files.
	with tempfile.TemporaryDirectory() as tbase:
		base = os.path.realpath(tbase)
		repo = os.path.join(base, "repo")
		sub = os.path.join(repo, "sub")
		deep = os.path.join(sub, "deep")
		proj = os.path.join(base, "proj")
		other = os.path.join(base, "other")
		for d in (repo, sub, deep, proj, other):
			os.makedirs(d)
		sess_path = os.path.join(base, "sessions.json")
		old_cwd = os.getcwd()
		old_nvim = os.environ.pop("NVIM", None)
		sleeper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
		my_pid = os.getpid()
		other_pid = sleeper.pid

		def write_sessions(entries):
			data = {}
			for i, e in enumerate(entries):
				data[str(i)] = e
			with open(sess_path, "w", encoding="utf-8") as f:
				json.dump(data, f)

		def entry(pid, cwd, socket, **extra):
			e = {"pid": pid, "socket": socket, "cwd": cwd}
			e.update(extra)
			return e

		def finder(socket_arg=None, pid_arg=None, skip_ancestry=False):
			return SessionFinder(
				socket_arg, pid_arg, sess_path, skip_ancestry,
				lambda m: None, lambda m: None)

		def run_discover(cwd, entries, **kw):
			write_sessions(entries)
			os.chdir(cwd)
			return finder(**kw).discover()

		def expect_refusal(name, cwd, entries, needles=(), **kw):
			write_sessions(entries)
			os.chdir(cwd)
			try:
				got = finder(**kw).discover()
			except NoSessionError as e:
				ok(name, all(n in str(e) for n in needles), "message=%r" % str(e))
			except Exception as e:
				ok(name, False, "wrong exception %r" % (e,))
			else:
				ok(name, False, "returned %r" % (got,))

		try:
			# exact cwd wins over an ancestor even when registry order puts
			# the ancestor first.
			got = run_discover(sub, [
				entry(my_pid, repo, "/repo.sock"),
				entry(my_pid, sub, "/sub.sock"),
			])
			ok("discover: exact cwd wins over ancestor",
				got.get("socket") == "/sub.sock" and got.get("_match") == "exact", got)

			# nvim cwd is an ancestor of client cwd (intended direction).
			got = run_discover(sub, [entry(my_pid, repo, "/repo.sock")])
			ok("discover: ancestor session matches subdir client",
				got.get("socket") == "/repo.sock" and got.get("_match") == "related", got)

			# child directories of the client cwd are never related.
			expect_refusal(
				"discover: descendant sessions are refused (no related match)",
				base,
				[entry(my_pid, sub, "/sub.sock"), entry(my_pid, proj, "/proj.sock")],
				("no nvimcp session related", "fallback_recent=true"))
			expect_refusal(
				"discover: descendant does not become a related candidate",
				repo,
				[entry(my_pid, sub, "/sub.sock"), entry(my_pid, other, "/other.sock")],
				("no nvimcp session related",))

			# ambiguous top-ranked related sessions refuse instead of picking
			# registry order.
			expect_refusal(
				"discover: tied related sessions refuse instead of picking first",
				deep,
				[entry(my_pid, sub, "/sub-a.sock"), entry(my_pid, sub, "/sub-b.sock")],
				("several nvimcp sessions equally related", "pin"))
			expect_refusal(
				"discover: multiple exact cwd sessions refuse instead of picking first",
				sub,
				[entry(my_pid, sub, "/sub-a.sock"), entry(my_pid, sub, "/sub-b.sock")],
				("multiple nvimcp sessions in", "pin"))
			got = run_discover(sub, [
				entry(my_pid, sub, "/sub-a.sock", registered_at=10),
				entry(my_pid, sub, "/sub-b.sock", registered_at=20),
			])
			ok("discover: newest registered exact cwd session wins",
				got.get("socket") == "/sub-b.sock" and got.get("_match") == "exact", got)
			write_sessions([
				entry(other_pid, sub, "/exact-newer.sock", registered_at=99),
				entry(my_pid, other, "/ancestry.sock", registered_at=1),
			])
			os.chdir(sub)
			anc_finder = finder()
			anc_finder._ancestor_pids = lambda: [my_pid]
			got = anc_finder.discover()
			ok("discover: pid ancestry beats exact cwd",
				got.get("socket") == "/ancestry.sock" and got.get("_match") == "ancestry", got)
			expect_refusal(
				"discover: equal-recency exact cwd sessions still refuse",
				sub,
				[entry(my_pid, sub, "/sub-a.sock", registered_at=20),
				 entry(my_pid, sub, "/sub-b.sock", registered_at=20)],
				("equal registration time", "pin"))

			# late exact registration: refused while only descendants exist,
			# then exact returns once its shard/entry is registered.
			late_entries = [entry(my_pid, sub, "/sub.sock"), entry(my_pid, proj, "/proj.sock")]
			expect_refusal(
				"discover: late exact case refuses before exact registers",
				repo, late_entries, ("no nvimcp session related",))
			late_entries.append(entry(my_pid, repo, "/repo.sock"))
			got = run_discover(repo, late_entries)
			ok("discover: late exact registration is selected",
				got.get("socket") == "/repo.sock" and got.get("_match") == "exact", got)

			# explicit overrides win over cwd heuristics.
			os.chdir(base)
			direct = SessionFinder(
				"/direct.sock", None, sess_path, False, lambda m: None, lambda m: None
			).discover()
			ok("discover: --socket override wins",
				direct == {"socket": "/direct.sock", "pid": None, "_match": "socket"},
				direct)
			write_sessions([
				entry(my_pid, sub, "/sub.sock"),
				entry(other_pid, other, "/other.sock"),
			])
			os.chdir(sub)
			got = finder(pid_arg=other_pid).discover()
			ok("discover: --pid override wins over exact cwd",
				got.get("socket") == "/other.sock" and got.get("_match") == "pid", got)

			# $NVIM names the hosting nvim's RPC address; parse its pid and
			# honor it as an explicit owner hint, unless ownership matching is
			# disabled by the testing hook.
			os.environ["NVIM"] = "/run/user/1000/nvim.%d/0" % other_pid
			ok("nvim env pid parses linux address", p._nvim_env_pid() == other_pid)
			os.environ["NVIM"] = "/tmp/nvim.user/xyz/nvim.%d.0" % other_pid
			ok("nvim env pid parses macos address", p._nvim_env_pid() == other_pid)
			os.environ["NVIM"] = "127.0.0.1:1234"
			ok("nvim env pid ignores non-path address", p._nvim_env_pid() is None)
			write_sessions([
				entry(other_pid, other, "/other.sock"),
				entry(my_pid, sub, "/sub.sock"),
			])
			os.chdir(sub)
			os.environ["NVIM"] = "/run/user/1000/nvim.%d/0" % other_pid
			got = finder().discover()
			ok("discover: $NVIM owner match beats cwd match",
				got.get("socket") == "/other.sock" and got.get("_match") == "nvim", got)
			got = finder(skip_ancestry=True).discover()
			ok("discover: --skip-ancestry ignores $NVIM",
				got.get("socket") == "/sub.sock" and got.get("_match") == "exact", got)
			os.environ["NVIM"] = "/run/user/1000/nvim.2147483647/0"
			got = finder().discover()
			ok("discover: unmatched $NVIM falls back to cwd",
				got.get("socket") == "/sub.sock" and got.get("_match") == "exact", got)
			os.environ.pop("NVIM", None)

			# fallback/sole-session behavior remains, but is marked heuristic
			# so a later exact-cwd session can supersede it.
			got = run_discover(repo, [entry(my_pid, other, "/other.sock")])
			ok("discover: sole live session fallback remains",
				got.get("socket") == "/other.sock" and got.get("_match") == "sole", got)
			got = run_discover(repo, [entry(my_pid, sub, "/sub.sock")])
			ok("discover: sole descendant session uses sole fallback",
				got.get("socket") == "/sub.sock" and got.get("_match") == "sole", got)
			got = run_discover(repo, [
				entry(my_pid, other, "/other.sock", registered_at=10),
				entry(my_pid, proj, "/proj.sock", registered_at=20, fallback_recent=True),
			])
			ok("discover: fallback_recent opt-in selected",
				got.get("socket") == "/proj.sock" and got.get("_match") == "fallback", got)
			expect_refusal(
				"discover: multiple fallback_recent opt-ins refuse",
				repo,
				[entry(my_pid, other, "/other.sock", fallback_recent=True),
				 entry(my_pid, proj, "/proj.sock", fallback_recent=True)],
				("several opted in to fallback_recent",))
		finally:
			os.chdir(old_cwd)
			if old_nvim is None:
				os.environ.pop("NVIM", None)
			else:
				os.environ["NVIM"] = old_nvim
			try:
				sleeper.terminate()
				sleeper.wait(timeout=5)
			except Exception:
				sleeper.kill()
				sleeper.wait()

	if n_fail > 0:
		print("discovery tests: %d failures" % n_fail)
		sys.exit(1)
	print("discovery tests: all passed")


try:
	main()
except Exception as e:
	print("discovery tests: aborted: %s" % e)
	sys.exit(1)
